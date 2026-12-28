//! Signals, and child processes that are processes of their own
//! (`src/sim/signal.zig`, revision 218, plan5.md item 15).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const Process = tardis.Process;
const Signal = tardis.Signal;
const Io = std.Io;
const spawn = std.process.spawn;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .iterations = 40, .report = false, .faults = .{ .io_error_ppm = 0 } };

fn ms(n: i64) Io.Duration {
    return .fromMilliseconds(n);
}

fn sleeps(p: *Process) anyerror!u8 {
    try p.io.sleep(.fromSeconds(1000), .awake);
    return 0;
}

// ----------------------------------------------------------------------
// A termination request

/// Keeps what it counts in memory, and writes it down when asked to end.
fn counter(comptime careful: bool) fn (*Process) anyerror!u8 {
    return struct {
        fn count(io: Io, n: *u32) void {
            while (true) {
                io.sleep(ms(1), .awake) catch return;
                n.* += 1;
            }
        }
        fn run(p: *Process) anyerror!u8 {
            if (careful) p.catchSignal(.TERM);
            var n: u32 = 0;
            var work = try p.io.concurrent(count, .{ p.io, &n });
            try testing.expectEqual(.TERM, try p.waitSignal());
            work.cancel(p.io);
            var buf: [16]u8 = undefined;
            try p.cwd.writeFile(p.io, .{ .sub_path = "count", .data = try std.fmt.bufPrint(&buf, "{d}", .{n}) });
            return 3;
        }
    }.run;
}

fn asksToEnd(comptime careful: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            try env.registerProgram("counter", counter(careful));
            var child = try spawn(env.io, .{ .argv = &.{"counter"} });
            try env.io.sleep(ms(20), .awake);
            child.kill(env.io);
            env.dir.access(env.io, "count", .{}) catch return error.CountLost;
        }
    }.run;
}

test "signal: a program that handles a termination request is told apart from one that does not" {
    try tardis.check(gpa, asksToEnd(true), quiet);
    try testing.expectError(error.CountLost, tardis.check(gpa, asksToEnd(false), quiet));
}

test "signal: a program that catches TERM and goes on is waited for, and never ends" {
    try testing.expectError(error.Deadlock, tardis.check(gpa, struct {
        fn deaf(p: *Process) anyerror!u8 {
            p.ignoreSignal(.TERM);
            var never: Io.Event = .unset;
            try never.wait(p.io);
            return 0;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("deaf", deaf);
            var child = try spawn(env.io, .{ .argv = &.{"deaf"} });
            try env.io.sleep(ms(1), .awake);
            child.kill(env.io);
        }
    }.run, quiet));
}

test "signal: how a program ended says which signal it was" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            try env.registerProgram("sleeps", sleeps);
            for ([_]Signal{ .TERM, .KILL, .USR1, .HUP }) |sig| {
                var child = try spawn(env.io, .{ .argv = &.{"sleeps"}, .stdout = .pipe });
                const id = env.processOf(&child).?;
                try env.io.sleep(ms(1), .awake);
                try testing.expect(env.processAlive(id));
                try testing.expect(env.signalProcess(id, .WINCH));
                try testing.expect(env.signalProcess(id, sig));
                try testing.expect(!env.signalProcess(id, sig));
                try testing.expectEqual(sig.term(), try child.wait(env.io));
                try testing.expect(!env.processAlive(id));
                try testing.expectEqual(null, env.processOf(&child));
            }
        }
    }.run, quiet);
}

test "signal: caught ones are given once each, the lowest number first; KILL is not caught" {
    try tardis.check(gpa, struct {
        fn told(p: *Process) anyerror!u8 {
            p.catchSignal(.USR1);
            p.catchSignal(.HUP);
            p.catchSignal(.TERM);
            p.ignoreSignal(.USR2);
            try p.stdout.writeStreamingAll(p.io, "x");
            try p.io.sleep(ms(10), .awake);
            var got: u8 = 0;
            while (p.takeSignal()) |s| got = got * 3 + @as(u8, switch (s) {
                .HUP => 1,
                .USR1 => 2,
                else => 0,
            });
            return got;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("told", told);
            var child = try spawn(env.io, .{ .argv = &.{"told"}, .stdout = .pipe });
            const id = env.processOf(&child).?;
            var b: [1]u8 = undefined;
            var r = child.stdout.?.readerStreaming(env.io, &b);
            _ = try r.interface.takeByte();
            for ([_]Signal{ .USR1, .USR2, .HUP, .USR1 }) |s| _ = env.signalProcess(id, s);
            try testing.expectEqual(std.process.Child.Term{ .exited = 1 * 3 + 2 }, try child.wait(env.io));
        }
    }.run, quiet);
}

test "signal: a program ends itself, from its first task or another" {
    try tardis.check(gpa, struct {
        fn end(env: *Env) void {
            _ = env.signalProcess(.{ .node = 0, .number = env.sim.currentProc() }, .ABRT);
            unreachable;
        }
        var the_env: *Env = undefined;
        fn itself(p: *Process) anyerror!u8 {
            if (p.argv.len == 1) end(the_env);
            var f = try p.io.concurrent(end, .{the_env});
            f.await(p.io);
            return 0;
        }
        fn run(env: *Env) !void {
            the_env = env;
            try env.registerProgram("itself", itself);
            for ([_][]const []const u8{ &.{"itself"}, &.{ "itself", "x" } }) |argv| {
                var child = try spawn(env.io, .{ .argv = argv });
                try testing.expectEqual(Signal.ABRT.term(), try child.wait(env.io));
            }
        }
    }.run, quiet);
}

// ----------------------------------------------------------------------
// Stopped and going on

fn ticks(p: *Process) anyerror!u8 {
    while (true) {
        try p.io.sleep(ms(1), .awake);
        try p.stdout.writeStreamingAll(p.io, ".");
    }
}

test "signal: a stopped process does nothing until it goes on; only KILL and CONT reach it" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            try env.registerProgram("ticks", ticks);
            var out = try env.dir.createFile(env.io, "out", .{});
            defer out.close(env.io);
            var child = try spawn(env.io, .{ .argv = &.{"ticks"}, .stdout = .{ .file = out } });
            const id = env.processOf(&child).?;
            try env.io.sleep(ms(20), .awake);
            _ = env.signalProcess(id, .STOP);
            const before = try out.length(env.io);
            try testing.expect(before > 0);
            try env.io.sleep(ms(50), .awake);
            try testing.expectEqual(before, try out.length(env.io));
            _ = env.signalProcess(id, .CONT);
            try env.io.sleep(ms(50), .awake);
            try testing.expect(try out.length(env.io) > before);
            _ = env.signalProcess(id, .STOP);
            _ = env.signalProcess(id, .TERM);
            try env.io.sleep(ms(5), .awake);
            try testing.expect(env.processAlive(id));
            if (env.iteration % 2 == 0) {
                _ = env.signalProcess(id, .CONT);
                try testing.expectEqual(Signal.TERM.term(), try child.wait(env.io));
            } else {
                _ = env.signalProcess(id, .KILL);
                try testing.expectEqual(Signal.KILL.term(), try child.wait(env.io));
            }
        }
    }.run, quiet);
}

/// Holds a lease of 10 ms, renewed every 2, and writes while it believes
/// it has it: `careful` looks at the clock right before the write.
fn holder(env: *Env, careful: bool, lease_until: *i64, writes: *u32) !void {
    while (true) {
        const until = nowMs(env.io) + 10;
        lease_until.* = until;
        try env.io.sleep(ms(2), .awake);
        // Stopped here for a long time, the lease is another's.
        if (careful and nowMs(env.io) >= until) return;
        if (nowMs(env.io) >= lease_until.*) return error.WroteWithoutLease;
        writes.* += 1;
    }
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn paused(comptime careful: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var lease: i64 = 0;
            var writes: u32 = 0;
            const p = try env.spawnProcess(1, holder, .{ env, careful, &lease, &writes });
            try env.io.sleep(ms(15), .awake);
            _ = env.signalProcess(p, .STOP);
            try env.io.sleep(ms(30), .awake);
            _ = env.signalProcess(p, .CONT);
            try env.io.sleep(ms(30), .awake);
            try testing.expect(writes > 0);
            env.killProcess(p);
        }
    }.run;
}

test "signal: a process stopped past its lease writes on, unless it looks at the clock" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(gpa, paused(true), o);
    try testing.expectError(error.WroteWithoutLease, tardis.check(gpa, paused(false), o));
}

test "signal: a program started suspended begins when it is told to go on" {
    try tardis.check(gpa, struct {
        fn quick(p: *Process) anyerror!u8 {
            try p.cwd.writeFile(p.io, .{ .sub_path = "ran", .data = "" });
            return 0;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("quick", quick);
            var child = try spawn(env.io, .{ .argv = &.{"quick"}, .start_suspended = true });
            try env.io.sleep(ms(10), .awake);
            try testing.expectError(error.FileNotFound, env.dir.access(env.io, "ran", .{}));
            _ = env.signalProcess(env.processOf(&child).?, .CONT);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(env.io));
            try env.dir.access(env.io, "ran", .{});
        }
    }.run, quiet);
}

// ----------------------------------------------------------------------
// Services

fn service(env: *Env, graceful: bool, clean: *bool) !void {
    if (graceful) env.catchSignal(.TERM);
    var server = try env.address(1, 80).listen(env.io, .{});
    defer server.deinit(env.io);
    _ = try env.waitSignal();
    clean.* = true;
}

test "signal: a service on a node of its own is asked to end; one that does not listen is a crash" {
    var o = quiet;
    o.nodes = 2;
    inline for (.{ true, false }) |graceful| {
        try tardis.check(gpa, struct {
            fn run(env: *Env) !void {
                var clean = false;
                try env.spawnOn(1, service, .{ env, graceful, &clean });
                try env.io.sleep(ms(5), .awake);
                try testing.expect(env.signalProcess(.{ .node = 1, .number = 0 }, .TERM));
                try env.io.sleep(ms(5), .awake);
                try testing.expectEqual(graceful, clean);
                try testing.expectEqual(@intFromBool(!graceful), env.nodeCrashCount(1));
                try testing.expect(!env.signalProcess(.{ .node = 1, .number = 0 }, .TERM));
            }
        }.run, o);
    }
}

test "signal: a wait for one can be canceled" {
    try tardis.check(gpa, struct {
        fn waits(env: *Env) Io.Cancelable!Signal {
            return env.waitSignal();
        }
        fn run(env: *Env) !void {
            env.catchSignal(.INT);
            var f = try env.io.concurrent(waits, .{env});
            try env.io.sleep(ms(1), .awake);
            try testing.expectError(error.Canceled, f.cancel(env.io));
            var g = try env.io.concurrent(waits, .{env});
            _ = env.signalProcess(.{ .node = 0, .number = 0 }, .INT);
            try testing.expectEqual(.INT, try g.await(env.io));
        }
    }.run, quiet);
}

test "signal: what one program said of a signal is not said for the next" {
    try tardis.check(gpa, struct {
        fn says(p: *Process) anyerror!u8 {
            p.catchSignal(.USR1);
            p.ignoreSignal(.USR2);
            return 0;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("says", says);
            try env.registerProgram("sleeps", sleeps);
            // More of them than there are numbers.
            for (0..20) |i| {
                var first = try spawn(env.io, .{ .argv = &.{"says"} });
                try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try first.wait(env.io));
                var child = try spawn(env.io, .{ .argv = &.{"sleeps"} });
                const sig: Signal = if (i % 2 == 0) .USR1 else .USR2;
                try testing.expect(env.signalProcess(env.processOf(&child).?, sig));
                try testing.expectEqual(sig.term(), try child.wait(env.io));
            }
        }
    }.run, quiet);
}

// ----------------------------------------------------------------------
// What a program leaves, and what it is given

test "a program's end closes what it left open, and ends the tasks it left" {
    var o = quiet;
    o.nodes = 1;
    try tardis.check(gpa, struct {
        fn late(io: Io, dir: Io.Dir) void {
            io.sleep(ms(5), .awake) catch return;
            dir.writeFile(io, .{ .sub_path = "late", .data = "" }) catch {};
        }
        fn untidy(p: *Process) anyerror!u8 {
            _ = try p.cwd.createFile(p.io, "held", .{ .lock = .exclusive });
            _ = try (try Io.net.IpAddress.parse("127.0.0.1", 90)).listen(p.io, .{});
            _ = try p.io.concurrent(late, .{ p.io, p.cwd });
            return 0;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("untidy", untidy);
            // More of them than there are numbers.
            for (0..20) |_| {
                var child = try spawn(env.io, .{ .argv = &.{"untidy"} });
                try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(env.io));
                const f = try env.dir.openFile(env.io, "held", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true });
                f.close(env.io);
                var s = try (try Io.net.IpAddress.parse("127.0.0.1", 90)).listen(env.io, .{});
                s.deinit(env.io);
            }
            try env.io.sleep(ms(20), .awake);
            try testing.expectError(error.FileNotFound, env.dir.access(env.io, "late", .{}));
        }
    }.run, o);
}

test "a program a signal ended has closed what it had open once its parent sees its end" {
    var o = quiet;
    o.nodes = 1;
    try tardis.check(gpa, struct {
        fn holds(p: *Process) anyerror!u8 {
            _ = try p.cwd.createFile(p.io, "held", .{ .lock = .exclusive });
            _ = try (try Io.net.IpAddress.parse("127.0.0.1", 90)).listen(p.io, .{});
            return sleeps(p);
        }
        fn run(env: *Env) !void {
            try env.registerProgram("holds", holds);
            for (0..5) |_| {
                var child = try spawn(env.io, .{ .argv = &.{"holds"} });
                try env.io.sleep(ms(50), .awake);
                _ = env.signalProcess(env.processOf(&child).?, .KILL);
                _ = try child.wait(env.io);
                const f = try env.dir.openFile(env.io, "held", .{ .mode = .read_write, .lock = .exclusive, .lock_nonblocking = true });
                f.close(env.io);
                var s = try (try Io.net.IpAddress.parse("127.0.0.1", 90)).listen(env.io, .{});
                s.deinit(env.io);
            }
        }
    }.run, o);
}

test "a program is given its parent's open files, with one position, and lets go of them" {
    try tardis.check(gpa, struct {
        fn reads(p: *Process) anyerror!u8 {
            try testing.expectEqual(2, p.inherited_files.len);
            try testing.expectEqual(1, p.inherited_dirs.len);
            var b: [3]u8 = undefined;
            var r = p.inherited_files[0].readerStreaming(p.io, &.{});
            try r.interface.readSliceAll(&b);
            try testing.expectEqualStrings("def", &b);
            try p.inherited_dirs[0].writeFile(p.io, .{ .sub_path = "in", .data = "" });
            // Its own close, of one it was given.
            p.inherited_files[0].close(p.io);
            try p.inherited_files[1].writeStreamingAll(p.io, "through");
            return 0;
        }
        fn run(env: *Env) !void {
            const io = env.io;
            try env.registerProgram("reads", reads);
            try env.dir.writeFile(io, .{ .sub_path = "a", .data = "abcdefghi" });
            const f = try env.dir.openFile(io, "a", .{});
            defer f.close(io);
            var b: [3]u8 = undefined;
            var r = f.readerStreaming(io, &.{});
            try r.interface.readSliceAll(&b);
            const d = try env.dir.createDirPathOpen(io, "d", .{});
            const out = try env.dir.createFile(io, "out", .{});
            var child = try spawn(io, .{ .argv = &.{"reads"}, .inherit_files = &.{ f, out }, .inherit_dirs = &.{d} });
            // The parent's own close leaves the child's.
            d.close(io);
            out.close(io);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
            try r.interface.readSliceAll(&b);
            try testing.expectEqualStrings("ghi", &b);
            try env.dir.access(io, "d/in", .{});
            try testing.expectEqual(7, (try env.dir.statFile(io, "out", .{})).size);
        }
    }.run, quiet);
}

test "a program's child writes to the program's output, and keeps the pipe open" {
    try tardis.check(gpa, struct {
        fn inner(p: *Process) anyerror!u8 {
            try p.io.sleep(ms(10), .awake);
            try p.stdout.writeStreamingAll(p.io, "inner");
            return 0;
        }
        fn outer(p: *Process) anyerror!u8 {
            // Nobody waits for it: this one ends first.
            _ = try spawn(p.io, .{ .argv = &.{"inner"} });
            try p.stdout.writeStreamingAll(p.io, "outer ");
            return 0;
        }
        fn run(env: *Env) !void {
            try env.registerProgram("inner", inner);
            try env.registerProgram("outer", outer);
            const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{"outer"} });
            defer env.allocator.free(r.stdout);
            defer env.allocator.free(r.stderr);
            try testing.expectEqualStrings("outer inner", r.stdout);
        }
    }.run, quiet);
}

// ----------------------------------------------------------------------
// Stopped, crashed and started again (found by review)

var ended_as: std.process.Child.Term = undefined;
var own_env: *Env = undefined;

fn isTold(p: *Process) anyerror!u8 {
    p.catchSignal(.TERM);
    _ = try p.waitSignal();
    return 7;
}

fn lostWake(env: *Env) !void {
    try env.registerProgram("isTold", isTold);
    var child = try spawn(env.io, .{ .argv = &.{"isTold"} });
    const id = env.processOf(&child).?;
    try env.io.sleep(ms(5), .awake);
    _ = env.signalProcess(id, .STOP);
    _ = env.signalProcess(id, .TERM);
    try env.io.sleep(ms(5), .awake);
    _ = env.signalProcess(id, .CONT);
    const t = try child.wait(env.io);
    if (t != .exited or t.exited != 7) return error.WrongEnd;
}

fn twoPending(env: *Env) !void {
    try env.registerProgram("sleeps", sleeps);
    var child = try spawn(env.io, .{ .argv = &.{"sleeps"} });
    const id = env.processOf(&child).?;
    try env.io.sleep(ms(5), .awake);
    _ = env.signalProcess(id, .STOP);
    _ = env.signalProcess(id, .TERM);
    _ = env.signalProcess(id, .HUP);
    _ = env.signalProcess(id, .CONT);
    ended_as = try child.wait(env.io);
    if (!std.meta.eql(ended_as, Signal.HUP.term())) return error.NotTheLowestSignal;
}

fn keepsOpen(p: *Process) anyerror!u8 {
    for (0..6) |i| {
        var b: [8]u8 = undefined;
        _ = try p.cwd.createFile(p.io, try std.fmt.bufPrint(&b, "f{d}", .{i}), .{});
    }
    try p.io.sleep(.fromSeconds(1000), .awake);
    return 0;
}

fn writesOut(p: *Process) anyerror!u8 {
    const f = try p.cwd.createFile(p.io, "out", .{});
    for (0..5) |_| f.writeStreamingAll(p.io, "x") catch return error.OwnFileClosed;
    f.close(p.io);
    return 9;
}

fn twoPendingReuse(env: *Env) !void {
    try env.registerProgram("keepsOpen", keepsOpen);
    try env.registerProgram("writesOut", writesOut);
    var child = try spawn(env.io, .{ .argv = &.{"keepsOpen"} });
    const id = env.processOf(&child).?;
    try env.io.sleep(ms(50), .awake);
    _ = env.signalProcess(id, .STOP);
    _ = env.signalProcess(id, .TERM);
    _ = env.signalProcess(id, .HUP);
    _ = env.signalProcess(id, .CONT);
    _ = try child.wait(env.io);
    var c2 = try spawn(env.io, .{ .argv = &.{"writesOut"} });
    ended_as = try c2.wait(env.io);
    if (ended_as != .exited or ended_as.exited != 9) return error.NextProgramHurt;
}

fn endsFive(p: *Process) anyerror!u8 {
    try p.io.sleep(ms(10), .awake);
    return 5;
}

fn tstpCont(env: *Env) !void {
    try env.registerProgram("endsFive", endsFive);
    var child = try spawn(env.io, .{ .argv = &.{"endsFive"} });
    const id = env.processOf(&child).?;
    _ = env.signalProcess(id, .STOP);
    _ = env.signalProcess(id, .TSTP);
    _ = env.signalProcess(id, .CONT);
    ended_as = try child.wait(env.io);
    if (ended_as != .exited or ended_as.exited != 5) return error.WrongEnd;
}

fn beats(env: *Env, n: *u32) !void {
    while (true) {
        try env.io.sleep(ms(1), .awake);
        n.* += 1;
    }
}

fn rebootStopped(env: *Env) !void {
    var n: u32 = 0;
    try env.spawnOn(1, beats, .{ env, &n });
    try env.io.sleep(ms(5), .awake);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .STOP);
    try env.crashAndReboot(.power_loss);
    n = 0;
    try env.spawnOn(1, beats, .{ env, &n });
    try env.io.sleep(ms(50), .awake);
    if (n == 0) return error.NodeStillStoppedAfterReboot;
}

fn rebootDisposition(env: *Env) !void {
    const T = struct {
        fn ign(e: *Env) !void {
            e.ignoreSignal(.TERM);
            try e.io.sleep(.fromSeconds(1000), .awake);
        }
        fn plain(e: *Env) !void {
            try e.io.sleep(.fromSeconds(1000), .awake);
        }
    };
    try env.spawnOn(1, T.ign, .{env});
    try env.io.sleep(ms(5), .awake);
    try env.crashAndReboot(.process_crash);
    try env.spawnOn(1, T.plain, .{env});
    try env.io.sleep(ms(5), .awake);
    const before = env.nodeCrashCount(1);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .TERM);
    if (env.nodeCrashCount(1) == before) return error.OldIgnoreKeptAcrossReboot;
}

fn doubleCrash(env: *Env) !void {
    var n: u32 = 0;
    try env.spawnOn(1, beats, .{ env, &n });
    try env.io.sleep(ms(5), .awake);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .STOP);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .TERM);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .HUP);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .CONT);
    if (env.nodeCrashCount(1) != 1) return error.CrashedTwice;
}

fn ignParent(p: *Process) anyerror!u8 {
    p.ignoreSignal(.HUP);
    var c = try spawn(p.io, .{ .argv = &.{"endsFive"} });
    try p.io.sleep(ms(2), .awake);
    _ = own_env.signalProcess(own_env.processOf(&c).?, .HUP);
    ended_as = try c.wait(p.io);
    return 0;
}

fn nohup(env: *Env) !void {
    own_env = env;
    try env.registerProgram("endsFive", endsFive);
    try env.registerProgram("ign", ignParent);
    var child = try spawn(env.io, .{ .argv = &.{"ign"} });
    _ = try child.wait(env.io);
    if (ended_as != .exited) return error.IgnoreNotInherited;
}

fn selfTermNode(env: *Env) !void {
    const T = struct {
        fn go(e: *Env) !void {
            _ = e.signalProcess(.{ .node = 1, .number = 0 }, .TERM);
        }
    };
    try env.spawnOn(1, T.go, .{env});
    try env.io.sleep(ms(5), .awake);
    try testing.expectEqual(1, env.nodeCrashCount(1));
}

fn bodyCatches(env: *Env) !void {
    env.catchSignal(.INT);
    env.crashNode(0, .process_crash);
    _ = env.signalProcess(.{ .node = 0, .number = 0 }, .INT);
    if (env.takeSignal() != .INT) return error.NotCaught;
}

fn waitsForChild(p: *Process) anyerror!u8 {
    p.catchSignal(.CHLD);
    var c = try spawn(p.io, .{ .argv = &.{"endsFive"} });
    try testing.expectEqual(.CHLD, try p.waitSignal());
    try testing.expectEqual(5, (try c.wait(p.io)).exited);
    // Also of one a signal ended.
    c = try spawn(p.io, .{ .argv = &.{"endsFive"} });
    _ = own_env.signalProcess(own_env.processOf(&c).?, .KILL);
    try testing.expectEqual(.CHLD, try p.waitSignal());
    try testing.expectEqual(Signal.KILL.term(), try c.wait(p.io));
    return 0;
}

fn childSignal(env: *Env) !void {
    own_env = env;
    try env.registerProgram("endsFive", endsFive);
    try env.registerProgram("parent", waitsForChild);
    var child = try spawn(env.io, .{ .argv = &.{"parent"} });
    try testing.expectEqual(0, (try child.wait(env.io)).exited);
}

fn startedStopped(env: *Env) !void {
    var n: u32 = 0;
    const T = struct {
        fn counts(at: *u32) void {
            at.* += 1;
        }
    };
    try env.spawnOn(1, beats, .{ env, &n });
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .STOP);
    var m: u32 = 0;
    try env.spawnOn(1, T.counts, .{&m});
    try env.io.sleep(ms(5), .awake);
    try testing.expectEqual(0, m);
    _ = env.signalProcess(.{ .node = 1, .number = 0 }, .CONT);
    try env.io.sleep(ms(5), .awake);
    try testing.expectEqual(1, m);
}

test "signal: one caught while the process is stopped wakes the task that waits for it" {
    try tardis.check(gpa, lostWake, quiet);
}

test "signal: of two that wait and end it, one does, and the next program keeps its files" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(gpa, twoPending, quiet);
    try tardis.check(gpa, twoPendingReuse, quiet);
    try tardis.check(gpa, doubleCrash, o);
}

test "signal: CONT undoes a TSTP that waits" {
    try tardis.check(gpa, tstpCont, quiet);
}

test "signal: a reboot forgets what the programs before it said, a crash not what the body did" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(gpa, rebootStopped, o);
    try tardis.check(gpa, rebootDisposition, o);
    try tardis.check(gpa, bodyCatches, o);
}

test "signal: a service ends its own node's programs; one started while it is stopped waits" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(gpa, selfTermNode, o);
    try tardis.check(gpa, startedStopped, o);
}

test "signal: a program ignores what its parent does, and a parent hears of its child's end" {
    try tardis.check(gpa, nohup, quiet);
    try tardis.check(gpa, childSignal, quiet);
}

fn undoesCont(env: *Env) !void {
    env.catchSignal(.CONT);
    env.catchSignal(.TSTP);
    _ = env.signalProcess(.{ .node = 0, .number = 0 }, .CONT);
    _ = env.signalProcess(.{ .node = 0, .number = 0 }, .TSTP);
    try testing.expectEqual(.TSTP, env.takeSignal());
    try testing.expectEqual(null, env.takeSignal());
}

/// A crash armed on another node still comes.
fn armedElsewhere(env: *Env) !void {
    const T = struct {
        fn endsItself(e: *Env) !void {
            _ = e.signalProcess(.{ .node = 1, .number = 0 }, .TERM);
        }
        fn writesLater(e: *Env) !void {
            try e.io.sleep(ms(5), .awake);
            try e.dir.writeFile(e.io, .{ .sub_path = "x", .data = "y" });
        }
    };
    env.crashAt(.{ .node = 2, .after_file_ops = 0, .mode = .process_crash });
    try env.spawnOn(1, T.endsItself, .{env});
    try env.spawnOn(2, T.writesLater, .{env});
    try env.io.sleep(ms(50), .awake);
    try testing.expectEqual(1, env.nodeCrashCount(1));
    try testing.expectEqual(1, env.nodeCrashCount(2));
}

test "signal: a stop undoes a CONT that waits, and a node's end by signal no crash armed elsewhere" {
    try tardis.check(gpa, undoesCont, quiet);
    var o = quiet;
    o.nodes = 3;
    try tardis.check(gpa, armedElsewhere, o);
}
