//! The end of a process of its own (`Env.spawnProcess`), killed or
//! returned: what it had open through `std.Io` closes with it, whatever
//! the mode (revision 203).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;

const quiet: tardis.Options = .{ .iterations = 40, .report = false, .faults = .{ .io_error_ppm = 0 } };

/// `run` in the default mode, and in system-call mode where there is one:
/// a process may use `env.io` there too.
fn passes(comptime run: anytype) !void {
    try tardis.check(testing.allocator, run, quiet);
    if (!tardis.syscall_mode_supported) return;
    var o = quiet;
    o.mode = .syscalls;
    try tardis.check(testing.allocator, run, o);
}

fn leaks(comptime run: anytype) !void {
    try testing.expectError(error.ResourceLeak, tardis.check(testing.allocator, run, quiet));
}

fn ms(env: *tardis.Env, n: i64) !void {
    try env.io.sleep(.fromMilliseconds(n), .awake);
}

fn forever(env: *tardis.Env) !void {
    try env.io.sleep(.fromSeconds(1000), .awake);
}

/// Starts `f` as a process, kills it, and waits for its exit.
fn killed(env: *tardis.Env, comptime f: anytype) !void {
    const p = try env.spawnProcess(0, f, .{env});
    try ms(env, 100);
    env.killProcess(p);
    try ms(env, 100);
    try testing.expect(!env.processAlive(p));
}

/// Reads its standard input to the end.
fn reader(p: *tardis.Process) anyerror!u8 {
    var buf: [8]u8 = undefined;
    var r = p.stdin.readerStreaming(p.io, &buf);
    var n: u8 = 0;
    while (r.interface.takeByte()) |_| n += 1 else |err| if (err != error.EndOfStream) return err;
    return n;
}

fn opensFiles(env: *tardis.Env) !void {
    const cwd = Io.Dir.cwd();
    _ = try cwd.createFile(env.io, "a", .{});
    _ = try cwd.openFile(env.io, "a", .{});
    _ = try cwd.createDirPathOpen(env.io, "d", .{});
    _ = try cwd.openDir(env.io, "d", .{});
    _ = try cwd.createFileAtomic(env.io, "d/b", .{});
}

fn opensSockets(env: *tardis.Env) !void {
    const any: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    var server = try any.listen(env.io, .{});
    _ = try any.connect(env.io, .{ .mode = .stream });
    _ = try server.accept(env.io);
    _ = try any.connect(env.io, .{ .mode = .stream }); // never accepted
    const udp: Io.net.IpAddress = .{ .ip4 = .loopback(81) };
    _ = try udp.bind(env.io, .{ .mode = .dgram });
}

fn thenSleeps(comptime f: anytype) fn (*tardis.Env) anyerror!void {
    return struct {
        fn run(env: *tardis.Env) anyerror!void {
            try f(env);
            try forever(env);
        }
    }.run;
}

test "a killed process's files, directories and sockets are closed; so are those of one that returns" {
    inline for (.{ opensFiles, opensSockets }) |opens| {
        try passes(struct {
            fn run(env: *tardis.Env) !void {
                try killed(env, thenSleeps(opens));
                // The ports are free again.
                try killed(env, thenSleeps(opens));
            }
        }.run);
        try passes(struct {
            fn run(env: *tardis.Env) !void {
                const p = try env.spawnProcess(0, opens, .{env});
                try ms(env, 100);
                try testing.expect(!env.processAlive(p));
            }
        }.run);
    }
}

fn locks(env: *tardis.Env) !void {
    const f = try Io.Dir.cwd().createFile(env.io, "lock", .{});
    try f.lock(env.io, .exclusive);
    try forever(env);
}

test "a killed process's file lock goes to whoever waits for it" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            const p = try env.spawnProcess(0, locks, .{env});
            try ms(env, 100);
            const f = try Io.Dir.cwd().openFile(env.io, "lock", .{});
            defer f.close(env.io);
            try testing.expect(!try f.tryLock(env.io, .exclusive));
            env.killProcess(p);
            try f.lock(env.io, .exclusive);
            f.unlock(env.io);
        }
    }.run);
}

fn connects(env: *tardis.Env) !void {
    const to: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    _ = try to.connect(env.io, .{ .mode = .stream });
    try forever(env);
}

test "a killed process's peer sees its socket close" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            const at: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
            var server = try at.listen(env.io, .{});
            defer server.deinit(env.io);
            const p = try env.spawnProcess(0, connects, .{env});
            const conn = try server.accept(env.io);
            defer conn.close(env.io);
            env.killProcess(p);
            var buf: [8]u8 = undefined;
            var r = conn.reader(env.io, &buf);
            try testing.expectError(error.EndOfStream, r.interface.takeByte());
        }
    }.run);
}

fn spawnsTwo(env: *tardis.Env) !void {
    for (0..2) |_| _ = try std.process.spawn(env.io, .{ .argv = &.{"reader"}, .stdin = .pipe, .stdout = .pipe });
    try forever(env);
}

/// Children that have ended before their parent does.
fn spawnsQuick(env: *tardis.Env) !void {
    for (0..4) |_| _ = try std.process.spawn(env.io, .{ .argv = &.{"reader"}, .stdin = .ignore });
    try forever(env);
}

fn waitsForChild(env: *tardis.Env) !void {
    var child = try std.process.spawn(env.io, .{ .argv = &.{"slow"} });
    _ = try child.wait(env.io);
}

fn slow(p: *tardis.Process) anyerror!u8 {
    try p.io.sleep(.fromMilliseconds(300), .awake);
    return 0;
}

test "a killed process's children see its pipes end, and nobody has to wait for them" {
    // More processes, children and pipes than there is room for at once.
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("reader", reader);
            for (0..12) |_| try killed(env, spawnsTwo);
        }
    }.run);
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("reader", reader);
            for (0..6) |_| try killed(env, spawnsQuick);
        }
    }.run);
    // They do not stop the node's own leaks from being found.
    try leaks(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("reader", reader);
            try killed(env, spawnsTwo);
            _ = try Io.Dir.cwd().createFile(env.io, "mine", .{});
        }
    }.run);
}

test "a process killed while it waits for a child: the child's end wakes nobody else" {
    try passes(struct {
        fn sleeps(env: *tardis.Env) !void {
            const from = Io.Timestamp.now(env.io, .awake).nanoseconds;
            try ms(env, 1000);
            const passed = Io.Timestamp.now(env.io, .awake).nanoseconds - from;
            try testing.expect(passed >= 1000 * std.time.ns_per_ms);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            try killed(env, waitsForChild);
            // Tasks in the slots the process left.
            var a = env.io.async(sleeps, .{env});
            var b = env.io.async(sleeps, .{env});
            try a.await(env.io);
            try b.await(env.io);
        }
    }.run);
}

/// Two children, the first's output the second's input. `closes`: the
/// process lets go of its own copy, as a shell does.
fn Pipeline(comptime closes: bool) type {
    return struct {
        fn start(env: *tardis.Env) !void {
            const first = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .pipe });
            _ = try std.process.spawn(env.io, .{ .argv = &.{"counter"}, .stdin = .{ .file = first.stdout.? } });
            if (closes) first.stdout.?.close(env.io);
            try forever(env);
        }
    };
}

fn writer(p: *tardis.Process) anyerror!u8 {
    for (0..5) |_| {
        try p.io.sleep(.fromMilliseconds(100), .awake);
        try p.stdout.writeStreamingAll(p.io, "x");
    }
    return 0;
}

/// Counts its input's bytes into a file.
fn counter(p: *tardis.Process) anyerror!u8 {
    const n = try reader(p);
    const f = try Io.Dir.cwd().createFile(p.io, "count", .{});
    defer f.close(p.io);
    try f.writeStreamingAll(p.io, &.{'0' + n});
    return 0;
}

test "a pipe a killed process passed from one child to another stays the child's" {
    inline for (.{ true, false }) |closes| {
        try passes(struct {
            fn run(env: *tardis.Env) !void {
                try env.registerProgram("writer", writer);
                try env.registerProgram("counter", counter);
                try killed(env, Pipeline(closes).start);
                try ms(env, 1000);
                var buf: [8]u8 = undefined;
                try testing.expectEqualStrings("5", try Io.Dir.cwd().readFile(env.io, "count", &buf));
            }
        }.run);
    }
}

fn writesTo(env: *tardis.Env, f: Io.File) !void {
    try f.writeStreamingAll(env.io, "ab");
    try forever(env);
}

test "a file the test opened stays open when a process it gave it to is killed" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "a", .{ .read = true });
            defer f.close(env.io);
            const p = try env.spawnProcess(0, writesTo, .{ env, f });
            try ms(env, 100);
            env.killProcess(p);
            try ms(env, 100);
            try f.writeStreamingAll(env.io, "c");
            try testing.expectEqual(3, try f.length(env.io));
        }
    }.run);
}

fn allocates(env: *tardis.Env) !void {
    _ = try env.allocator.alloc(u8, 10);
    try forever(env);
}

fn allocatesAndReturns(env: *tardis.Env) !void {
    _ = try env.allocator.alloc(u8, 10);
}

test "a killed process's memory is no leak; one that returns without freeing leaks, and so does the test" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try killed(env, allocates);
        }
    }.run);
    try leaks(struct {
        fn run(env: *tardis.Env) !void {
            _ = try env.spawnProcess(0, allocatesAndReturns, .{env});
            try ms(env, 100);
        }
    }.run);
    // A killed process that allocated nothing hides nothing.
    try leaks(struct {
        fn run(env: *tardis.Env) !void {
            try killed(env, thenSleeps(opensFiles));
            _ = try env.allocator.alloc(u8, 10);
        }
    }.run);
}

/// File, socket and child work, to be cut off anywhere.
fn works(env: *tardis.Env) !void {
    const cwd = Io.Dir.cwd();
    const at: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
    for (0..4) |_| {
        const f = try cwd.createFile(env.io, "w", .{});
        defer f.close(env.io);
        try f.lock(env.io, .exclusive);
        try f.writeStreamingAll(env.io, "data");
        var server = try at.listen(env.io, .{});
        defer server.deinit(env.io);
        const out = try at.connect(env.io, .{ .mode = .stream });
        defer out.close(env.io);
        const in = try server.accept(env.io);
        defer in.close(env.io);
        const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{"writer"} });
        defer env.allocator.free(r.stdout);
        defer env.allocator.free(r.stderr);
        try f.sync(env.io);
    }
}

test "a process cut off anywhere in its work leaves nothing open, and another can do the same work" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("writer", writer);
            const p = try env.spawnProcess(0, works, .{env});
            if (try env.fuzz(bool)) {
                env.crashAt(.{ .process = p, .within = 24 });
            } else {
                try ms(env, try env.fuzz(u10));
                env.killProcess(p);
            }
            try ms(env, 10_000);
            try testing.expect(!env.processAlive(p));
            const q = try env.spawnProcess(0, works, .{env});
            try ms(env, 10_000);
            try testing.expect(!env.processAlive(q));
        }
    }.run);
}

// --- found by review ----------------------------------------------------------

/// No program's slot and no pipe is taken.
fn nothingLeft(env: *tardis.Env) !void {
    for (&env.sim.procs) |*p| try testing.expect(!p.used);
    try testing.expect(env.sim.pipes.pristine());
}

fn logsToFile(env: *tardis.Env) !void {
    const f = try Io.Dir.cwd().createFile(env.io, "log", .{});
    _ = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .{ .file = f } });
}

fn logsAndCloses(env: *tardis.Env) !void {
    const f = try Io.Dir.cwd().createFile(env.io, "log", .{});
    _ = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .{ .file = f } });
    f.close(env.io);
}

test "a file given to a child as its output is the child's too: it outlives the parent's end and the parent's close" {
    inline for (.{ thenSleeps(logsToFile), logsToFile, thenSleeps(logsAndCloses) }) |start| {
        try passes(struct {
            fn run(env: *tardis.Env) !void {
                try env.registerProgram("writer", writer);
                const p = try env.spawnProcess(0, start, .{env});
                try ms(env, 250);
                env.killProcess(p);
                try ms(env, 10);
                // Not in the slot the child still writes to.
                const other = try Io.Dir.cwd().createFile(env.io, "other", .{});
                defer other.close(env.io);
                try ms(env, 1000);
                try testing.expectEqual(0, try other.length(env.io));
                var buf: [8]u8 = undefined;
                try testing.expectEqualStrings("xxxxx", try Io.Dir.cwd().readFile(env.io, "log", &buf));
                try nothingLeft(env);
            }
        }.run);
    }
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("writer", writer);
            const f = try Io.Dir.cwd().createFile(env.io, "log", .{});
            var child = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .{ .file = f } });
            f.close(env.io);
            _ = try child.wait(env.io);
            var buf: [8]u8 = undefined;
            try testing.expectEqualStrings("xxxxx", try Io.Dir.cwd().readFile(env.io, "log", &buf));
        }
    }.run);
}

/// Closes its input itself.
fn closer(p: *tardis.Process) anyerror!u8 {
    p.stdin.close(p.io);
    return 0;
}

test "a program that closes a shared stream itself lets go of it once" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("writer", writer);
            try env.registerProgram("closer", closer);
            var first = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .pipe });
            var second = try std.process.spawn(env.io, .{ .argv = &.{"closer"}, .stdin = .{ .file = first.stdout.? } });
            _ = try second.wait(env.io);
            var buf: [8]u8 = undefined;
            var r = first.stdout.?.readerStreaming(env.io, &buf);
            for (0..5) |_| try testing.expectEqual('x', try r.interface.takeByte());
            try testing.expectError(error.EndOfStream, r.interface.takeByte());
            _ = try first.wait(env.io);
        }
    }.run);
    // The killed parent still has its own hold, and its exit ends it.
    try passes(struct {
        fn start(env: *tardis.Env) !void {
            const first = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .pipe });
            _ = try std.process.spawn(env.io, .{ .argv = &.{"closer"}, .stdin = .{ .file = first.stdout.? } });
            try forever(env);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("writer", writer);
            try env.registerProgram("closer", closer);
            try killed(env, start);
            try ms(env, 1000);
            try nothingLeft(env);
        }
    }.run);
}

/// Writes at once.
fn hello(p: *tardis.Process) anyerror!u8 {
    try p.stdout.writeStreamingAll(p.io, "hello");
    return 7;
}

/// Leaves its input alone for a while.
fn lateCounter(p: *tardis.Process) anyerror!u8 {
    try p.io.sleep(.fromMilliseconds(300), .awake);
    return counter(p);
}

test "a pipe end a process let go of by waiting for its child is not closed again when it is killed" {
    try passes(struct {
        fn start(env: *tardis.Env) !void {
            var first = try std.process.spawn(env.io, .{ .argv = &.{"hello"}, .stdout = .pipe });
            _ = try std.process.spawn(env.io, .{ .argv = &.{"counter"}, .stdin = .{ .file = first.stdout.? } });
            _ = try first.wait(env.io);
            try forever(env);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("hello", hello);
            try env.registerProgram("counter", lateCounter);
            try killed(env, start);
            try ms(env, 1000);
            var buf: [8]u8 = undefined;
            try testing.expectEqualStrings("5", try Io.Dir.cwd().readFile(env.io, "count", &buf));
            try nothingLeft(env);
        }
    }.run);
}

/// A child whose `Child` the test holds, shared as memory is here.
const Shared = struct {
    child: ?std.process.Child = null,

    fn start(shared: *Shared, env: *tardis.Env) !void {
        shared.child = try std.process.spawn(env.io, .{ .argv = &.{"slow"} });
        try forever(env);
    }

    fn waits(shared: *Shared, env: *tardis.Env) !void {
        _ = shared.child.?.wait(env.io) catch {};
        try forever(env);
    }
};

test "a child the test waits for or kills as its parent dies" {
    var o = quiet;
    o.iterations = 400;
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            var shared: Shared = .{};
            const p = try env.spawnProcess(0, Shared.start, .{ &shared, env });
            try ms(env, 1);
            const waits = try env.fuzz(bool);
            var killer = env.io.async(struct {
                fn f(e: *tardis.Env, process: tardis.ProcessId) void {
                    ms(e, 299 + @as(i64, e.fuzz(u2) catch 0)) catch {};
                    e.killProcess(process);
                }
            }.f, .{ env, p });
            if (waits) {
                _ = try shared.child.?.wait(env.io);
            } else {
                try ms(env, 299);
                shared.child.?.kill(env.io);
            }
            killer.await(env.io);
            try ms(env, 100);
            try nothingLeft(env);
        }
    }.run, o);
}

test "an orphan somebody else waited for, killed as the orphan ended, is collected" {
    var o = quiet;
    o.iterations = 400;
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            var shared: Shared = .{};
            const p = try env.spawnProcess(0, Shared.start, .{ &shared, env });
            try ms(env, 1);
            const q = try env.spawnProcess(0, Shared.waits, .{ &shared, env });
            try ms(env, 1);
            env.killProcess(p);
            // The child ends 300 ms after it began, about here.
            try ms(env, 297 + @as(i64, try env.fuzz(u2)));
            env.killProcess(q);
            try ms(env, 500);
            try nothingLeft(env);
        }
    }.run, o);
}

/// Spawns a program and does not wait for it.
fn nests(p: *tardis.Process) anyerror!u8 {
    _ = try std.process.spawn(p.io, .{ .argv = &.{if (p.argv.len > 1) "nests" else "slow"} });
    return 0;
}

test "what a killed process's children spawned is collected too" {
    try passes(struct {
        fn start(env: *tardis.Env) !void {
            _ = try std.process.spawn(env.io, .{ .argv = &.{ "nests", "twice" } });
            try forever(env);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("nests", nests);
            try env.registerProgram("slow", slow);
            // Killed before the last of them ends, and after.
            for ([_]i64{ 0, 100, 1000 }) |wait| {
                const p = try env.spawnProcess(0, start, .{env});
                try ms(env, wait);
                env.killProcess(p);
                try ms(env, 1000);
                try nothingLeft(env);
            }
        }
    }.run);
}

/// Waits for its own child late, and says how that went.
fn patient(p: *tardis.Process) anyerror!u8 {
    var child = try std.process.spawn(p.io, .{ .argv = &.{"hello"} });
    try p.io.sleep(.fromMilliseconds(500), .awake);
    const f = try Io.Dir.cwd().createFile(p.io, "count", .{});
    defer f.close(p.io);
    try f.writeStreamingAll(p.io, &.{'0' + (try child.wait(p.io)).exited});
    return 0;
}

test "a program whose parent was killed can still wait for its own child" {
    try passes(struct {
        fn start(env: *tardis.Env) !void {
            _ = try std.process.spawn(env.io, .{ .argv = &.{"patient"} });
            try forever(env);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("patient", patient);
            try env.registerProgram("hello", hello);
            try killed(env, start);
            try ms(env, 1000);
            var buf: [8]u8 = undefined;
            try testing.expectEqualStrings("7", try Io.Dir.cwd().readFile(env.io, "count", &buf));
            try nothingLeft(env);
        }
    }.run);
}

fn waitsLate(env: *tardis.Env, code: *u8) !void {
    var child = try std.process.spawn(env.io, .{ .argv = &.{"hello"} });
    try ms(env, 500);
    code.* = (try child.wait(env.io)).exited;
}

test "a killed process takes nobody else's children, and nothing of its namesake on another node" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(testing.allocator, struct {
        fn holds(env: *tardis.Env, done: *bool) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "f", .{});
            defer f.close(env.io);
            const at: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
            var server = try at.listen(env.io, .{});
            defer server.deinit(env.io);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"writer"}, .stdout = .pipe });
            try ms(env, 300);
            try f.writeStreamingAll(env.io, "x");
            const c = try at.connect(env.io, .{ .mode = .stream });
            c.close(env.io);
            const s = try server.accept(env.io);
            s.close(env.io);
            var buf: [8]u8 = undefined;
            var r = child.stdout.?.readerStreaming(env.io, &buf);
            for (0..5) |_| try testing.expectEqual('x', try r.interface.takeByte());
            try testing.expectEqual(0, (try child.wait(env.io)).exited);
            done.* = true;
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("hello", hello);
            try env.registerProgram("writer", writer);
            var done: [2]bool = @splat(false);
            const p = try env.spawnProcess(0, holds, .{ env, &done[0] });
            const q = try env.spawnProcess(1, holds, .{ env, &done[1] });
            try testing.expectEqual(p.number, q.number);
            var code: u8 = 0;
            const sibling = try env.spawnProcess(0, waitsLate, .{ env, &code });
            var mine = try std.process.spawn(env.io, .{ .argv = &.{"hello"} });
            try ms(env, 100);
            env.killProcess(p);
            try ms(env, 2000);
            try testing.expect(!done[0] and done[1]);
            try testing.expect(!env.processAlive(sibling));
            try testing.expectEqual(7, code);
            try testing.expectEqual(7, (try mine.wait(env.io)).exited);
            try nothingLeft(env);
        }
    }.run, o);
}

fn allocatesAndFrees(env: *tardis.Env) !void {
    const b = try env.allocator.alloc(u8, 10);
    env.allocator.free(b);
}

fn leavesFuture(env: *tardis.Env) !void {
    _ = try env.io.concurrent(struct {
        fn f() void {}
    }.f, .{});
}

test "the leak check is given up for a killed process's memory alone, whichever node it ran on" {
    var two = quiet;
    two.nodes = 2;
    // `env.allocator` is node 0's heap, wherever the process runs.
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const p = try env.spawnProcess(1, allocates, .{env});
            try ms(env, 100);
            env.killProcess(p);
            try ms(env, 100);
        }
    }.run, two);
    // Another node's task allocates after a process here ran.
    try testing.expectError(error.ResourceLeak, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const p = try env.spawnProcess(0, forever, .{env});
            try ms(env, 10);
            try env.spawnOn(1, allocatesAndFrees, .{env});
            try ms(env, 100);
            env.killProcess(p);
            _ = try env.allocator.alloc(u8, 10);
        }
    }.run, two));
    // Killed when it had gone already.
    try leaks(struct {
        fn run(env: *tardis.Env) !void {
            const p = try env.spawnProcess(0, allocatesAndFrees, .{env});
            try ms(env, 100);
            env.killProcess(p);
            _ = try env.allocator.alloc(u8, 10);
        }
    }.run);
    // A future a process that returned never awaited hides nothing.
    try leaks(struct {
        fn run(env: *tardis.Env) !void {
            _ = try env.spawnProcess(0, leavesFuture, .{env});
            try ms(env, 100);
            _ = try env.allocator.alloc(u8, 10);
        }
    }.run);
    // Nor does a process killed in an earlier run.
    var once = quiet;
    once.determinism_check_every = 0;
    first_run = true;
    try testing.expectError(error.ResourceLeak, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            defer first_run = false;
            const p = if (first_run) try env.spawnProcess(0, allocates, .{env}) else try env.spawnProcess(0, forever, .{env});
            try ms(env, 100);
            env.killProcess(p);
            try ms(env, 100);
            if (!first_run) _ = try env.allocator.alloc(u8, 10);
        }
    }.run, once));
}

var first_run = true;

test "a file closed before it is given to a child: the child's end closes nobody else's" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            const f = try Io.Dir.cwd().createFile(env.io, "a", .{});
            f.close(env.io);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"slow"}, .stdout = .{ .file = f } });
            const other = try Io.Dir.cwd().createFile(env.io, "b", .{});
            defer other.close(env.io);
            _ = try child.wait(env.io);
            try other.writeStreamingAll(env.io, "b");
        }
    }.run);
}

test "a locked file given to a child stays locked until the child ends, and then goes to whoever waits" {
    try passes(struct {
        fn start(env: *tardis.Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "lock", .{});
            try f.lock(env.io, .exclusive);
            _ = try std.process.spawn(env.io, .{ .argv = &.{"slow"}, .stdout = .{ .file = f } });
            try forever(env);
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            try killed(env, start);
            const f = try Io.Dir.cwd().openFile(env.io, "lock", .{});
            defer f.close(env.io);
            try testing.expect(!try f.tryLock(env.io, .exclusive));
            try f.lock(env.io, .exclusive); // no deadlock
            f.unlock(env.io);
        }
    }.run);
}

test "a spawn that fails half way gives back the file it was given" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("reader", reader);
            // Every pipe there is room for: five children with three, one more.
            var children: [6]std.process.Child = undefined;
            for (&children, 0..) |*c, i| c.* = try std.process.spawn(env.io, .{
                .argv = &.{"reader"},
                .stdin = .pipe,
                .stdout = if (i < 5) .pipe else .ignore,
                .stderr = if (i < 5) .pipe else .ignore,
            });
            const f = try Io.Dir.cwd().createFile(env.io, "a", .{});
            try testing.expectError(error.SystemResources, std.process.spawn(env.io, .{ .argv = &.{"reader"}, .stdout = .{ .file = f }, .stderr = .pipe }));
            f.close(env.io);
            for (&children) |*c| {
                c.stdin.?.close(env.io);
                c.stdin = null;
                _ = try c.wait(env.io);
            }
        }
    }.run);
}

test "a wait for an orphan, canceled as the orphan ends, leaves nothing" {
    var o = quiet;
    o.iterations = 400;
    try tardis.check(testing.allocator, struct {
        fn waits(shared: *Shared, env: *tardis.Env) void {
            _ = shared.child.?.wait(env.io) catch {};
        }
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            var shared: Shared = .{};
            const p = try env.spawnProcess(0, Shared.start, .{ &shared, env });
            try ms(env, 1);
            var waiter = env.io.async(waits, .{ &shared, env });
            try ms(env, 1);
            env.killProcess(p);
            try ms(env, 297 + @as(i64, try env.fuzz(u2)));
            waiter.cancel(env.io);
            try ms(env, 100);
            try nothingLeft(env);
        }
    }.run, o);
}

test "an orphan somebody on another node waited for is collected when that node crashes" {
    var o = quiet;
    o.nodes = 2;
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("slow", slow);
            var shared: Shared = .{};
            const p = try env.spawnProcess(0, Shared.start, .{ &shared, env });
            try ms(env, 1);
            try env.spawnOn(1, Shared.waits, .{ &shared, env });
            try ms(env, 1);
            env.killProcess(p);
            env.crashNode(1, .process_crash);
            try ms(env, 500);
            try nothingLeft(env);
        }
    }.run, o);
}

test "a killed process's memory is not taken for that of its namesake on another node" {
    var o = quiet;
    o.nodes = 2;
    try testing.expectError(error.ResourceLeak, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            _ = try env.spawnProcess(0, allocatesAndFrees, .{env});
            const p = try env.spawnProcess(1, forever, .{env});
            try ms(env, 100);
            env.killProcess(p);
            _ = try env.allocator.alloc(u8, 10);
        }
    }.run, o));
}

/// A program that reaches the test's `env`, and starts a process with it.
var outer: ?*tardis.Env = null;
var started: ?tardis.ProcessId = null;

fn startsProcess(p: *tardis.Process) anyerror!u8 {
    started = try outer.?.spawnProcess(0, thenSleeps(spawnsQuick), .{outer.?});
    try p.io.sleep(.fromMilliseconds(500), .awake);
    return 0;
}

test "a process a program started has its own children" {
    try passes(struct {
        fn run(env: *tardis.Env) !void {
            outer = env;
            try env.registerProgram("starts", startsProcess);
            try env.registerProgram("reader", reader);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"starts"} });
            try ms(env, 100);
            env.killProcess(started.?);
            _ = try child.wait(env.io);
            try nothingLeft(env);
        }
    }.run);
}
