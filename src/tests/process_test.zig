//! Child processes (plan3.md D4): programs a test registers, spawned
//! through `std.process`, with pipes that block as real ones do.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;

const quiet: tardis.Options = .{ .iterations = 40, .report = false, .faults = .{ .io_error_ppm = 0 } };

/// Writes its arguments after the first, space-separated, to stdout, and
/// "warn" to stderr; exits with the number of arguments.
fn echo(p: *tardis.Process) anyerror!u8 {
    var buf: [64]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    for (p.argv[1..], 0..) |a, i| {
        if (i > 0) try w.interface.writeByte(' ');
        try w.interface.writeAll(a);
    }
    try w.interface.flush();
    var ebuf: [16]u8 = undefined;
    var e = p.stderr.writerStreaming(p.io, &ebuf);
    try e.interface.writeAll("warn");
    try e.interface.flush();
    return @intCast(p.argv.len - 1);
}

/// Reads stdin to its end and writes it back upper-cased.
fn upper(p: *tardis.Process) anyerror!u8 {
    var rbuf: [16]u8 = undefined;
    var r = p.stdin.readerStreaming(p.io, &rbuf);
    var wbuf: [16]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &wbuf);
    while (true) {
        const c = r.interface.takeByte() catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        try w.interface.writeByte(std.ascii.toUpper(c));
    }
    try w.interface.flush();
    return 0;
}

fn failing(p: *tardis.Process) anyerror!u8 {
    _ = p;
    return error.Unreadable;
}

test "std.process.run collects a registered program's output and exit code" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("echo", echo);
            const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{ "/usr/bin/echo", "hello", "world" } });
            defer env.allocator.free(r.stdout);
            defer env.allocator.free(r.stderr);
            try testing.expectEqualStrings("hello world", r.stdout);
            try testing.expectEqualStrings("warn", r.stderr);
            try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, r.term);
        }
    }.run, quiet);
}

test "a pipe to the child's stdin: the child sees the end once the parent closes it" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("upper", upper);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"upper"}, .stdin = .pipe, .stdout = .pipe });
            defer child.kill(env.io);
            var wbuf: [8]u8 = undefined;
            var w = child.stdin.?.writerStreaming(env.io, &wbuf);
            try w.interface.writeAll("abc, def");
            try w.interface.flush();
            child.stdin.?.close(env.io);
            child.stdin = null;
            var out: [32]u8 = undefined;
            var rbuf: [8]u8 = undefined;
            var r = child.stdout.?.readerStreaming(env.io, &rbuf);
            const n = try r.interface.readSliceShort(&out);
            try testing.expectEqualStrings("ABC, DEF", out[0..n]);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(env.io));
        }
    }.run, quiet);
}

test "a name nobody registered is FileNotFound; a program's error exits with 1" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try testing.expectError(error.FileNotFound, std.process.spawn(env.io, .{ .argv = &.{"missing"} }));
            try env.registerProgram("failing", failing);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"failing"} });
            try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try child.wait(env.io));
        }
    }.run, quiet);
}

/// The planted bug: the parent waits for the child without closing the
/// child's stdin, and the child reads stdin to its end.
fn forgetsToClose(env: *tardis.Env) !void {
    try env.registerProgram("upper", upper);
    var child = try std.process.spawn(env.io, .{ .argv = &.{"upper"}, .stdin = .pipe });
    var wbuf: [8]u8 = undefined;
    var w = child.stdin.?.writerStreaming(env.io, &wbuf);
    try w.interface.writeAll("abc");
    try w.interface.flush();
    _ = try child.wait(env.io);
}

test "waiting for a child whose stdin was never closed is a deadlock" {
    try testing.expectError(error.Deadlock, tardis.check(testing.allocator, forgetsToClose, quiet));
}

/// Writes more than a pipe holds.
fn chatty(p: *tardis.Process) anyerror!u8 {
    var buf: [256]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    try w.interface.splatByteAll('x', 100 * 1024);
    try w.interface.flush();
    return 0;
}

/// The planted bug: the parent waits before it reads the child's output,
/// which is more than the pipe holds.
fn waitsFirst(env: *tardis.Env) !void {
    try env.registerProgram("chatty", chatty);
    var child = try std.process.spawn(env.io, .{ .argv = &.{"chatty"}, .stdout = .pipe });
    _ = try child.wait(env.io);
}

/// The fix: drain stdout, then wait.
fn drainsFirst(env: *tardis.Env) !void {
    try env.registerProgram("chatty", chatty);
    var child = try std.process.spawn(env.io, .{ .argv = &.{"chatty"}, .stdout = .pipe });
    var rbuf: [4096]u8 = undefined;
    var r = child.stdout.?.readerStreaming(env.io, &rbuf);
    // Not `discardRemaining`: on a streaming file it leaves uncounted the
    // bytes a read puts past its scratch buffer.
    var n: usize = 0;
    var chunk: [1000]u8 = undefined;
    while (true) {
        const k = try r.interface.readSliceShort(&chunk);
        if (k == 0) break;
        n += k;
    }
    try testing.expectEqual(@as(usize, 100 * 1024), n);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(env.io));
}

test "waiting before draining a full pipe is a deadlock; draining first is not" {
    try testing.expectError(error.Deadlock, tardis.check(testing.allocator, waitsFirst, quiet));
    try tardis.check(testing.allocator, drainsFirst, quiet);
}

fn sleeper(p: *tardis.Process) anyerror!u8 {
    try p.io.sleep(.fromSeconds(3600), .awake);
    return 0;
}

test "kill ends a child blocked in a sleep; a child never waited for is a leak" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("sleeper", sleeper);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"sleeper"}, .stdout = .pipe });
            child.kill(env.io);
            try testing.expect(child.id == null and child.stdout == null);
        }
    }.run, quiet);
    try testing.expectError(error.ResourceLeak, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("echo", echo);
            _ = try std.process.spawn(env.io, .{ .argv = &.{ "echo", "x" } });
        }
    }.run, quiet));
}

test "a crash drops the child; waiting for it then reports an unknown end" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("sleeper", sleeper);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"sleeper"}, .stdout = .pipe });
            try env.crashAndReboot(.process_crash);
            try testing.expectEqual(std.process.Child.Term{ .unknown = 0 }, try child.wait(env.io));
            try testing.expect(child.stdout == null);
        }
    }.run, quiet);
}

test "the same seed gives the same interleaving of parent and child" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("echo", echo);
            const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{ "echo", "a", "b", "c" } });
            env.allocator.free(r.stdout);
            env.allocator.free(r.stderr);
        }
    }.run, .{ .iterations = 20, .report = false, .determinism_check_every = 1 });
}

/// Writes its first argument with the default (positional) writer.
fn say(p: *tardis.Process) anyerror!u8 {
    var buf: [16]u8 = undefined;
    var w = p.stdout.writer(p.io, &buf);
    try w.interface.writeAll(p.argv[1]);
    try w.interface.flush();
    return 0;
}

/// Copies stdin to stdout with the default reader and writer.
fn cat(p: *tardis.Process) anyerror!u8 {
    var rbuf: [16]u8 = undefined;
    var r = p.stdin.reader(p.io, &rbuf);
    var wbuf: [16]u8 = undefined;
    var w = p.stdout.writer(p.io, &wbuf);
    _ = try r.interface.streamRemaining(&w.interface);
    try w.interface.flush();
    return 0;
}

test "a pipeline: the parent closes its copy of the pipe it passed on" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("say", say);
            try env.registerProgram("cat", cat);
            var a = try std.process.spawn(env.io, .{ .argv = &.{ "say", "hello" }, .stdout = .pipe });
            var b = try std.process.spawn(env.io, .{ .argv = &.{"cat"}, .stdin = .{ .file = a.stdout.? }, .stdout = .pipe });
            a.stdout.?.close(env.io);
            a.stdout = null;
            // The default reader, which starts positional and falls back.
            var rbuf: [16]u8 = undefined;
            var r = b.stdout.?.reader(env.io, &rbuf);
            var out: [16]u8 = undefined;
            const n = try r.interface.readSliceShort(&out);
            try testing.expectEqualStrings("hello", out[0..n]);
            try testing.expectEqual(Io.File.Kind.named_pipe, (try b.stdout.?.stat(env.io)).kind);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try a.wait(env.io));
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try b.wait(env.io));
        }
    }.run, quiet);
}

fn waitFor(io: Io, child: *std.process.Child) !std.process.Child.Term {
    return child.wait(io);
}

test "a wait blocked on a child can be canceled" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("upper", upper);
            var child = try std.process.spawn(env.io, .{ .argv = &.{"upper"}, .stdin = .pipe });
            var f = try env.io.concurrent(waitFor, .{ env.io, &child });
            try testing.expectError(error.Canceled, f.cancel(env.io));
            // The canceled wait closed the parent's end, so the child sees
            // the end of its input and returns.
            try testing.expect(child.id == null and child.stdin == null);
            try env.io.sleep(.fromMilliseconds(1), .awake);
        }
    }.run, .{ .iterations = 40, .report = false, .faults = .{ .io_error_ppm = 0 }, .leak_check = false });
}

// ---------------------------------------------------------------------------
// Revision 187: working directory, environment, spawn rules, a program
// for every command, and an end by signal.

/// Writes "<cwd's marker file contents>|<value of GREETING or ->".
fn whereAmI(p: *tardis.Process) anyerror!u8 {
    var name: [32]u8 = undefined;
    const marker = p.cwd.readFile(p.io, "marker", &name) catch "none";
    var buf: [64]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    try w.interface.print("{s}|{s}", .{ marker, p.getEnv("GREETING") orelse "-" });
    try w.interface.flush();
    return 0;
}

/// Spawns "where" with nothing said, and passes its output on.
fn relay(p: *tardis.Process) anyerror!u8 {
    const r = try std.process.run(p.allocator, p.io, .{ .argv = &.{"where"} });
    defer p.allocator.free(r.stdout);
    defer p.allocator.free(r.stderr);
    var buf: [64]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    try w.interface.writeAll(r.stdout);
    try w.interface.flush();
    return 0;
}

fn expectRun(env: *tardis.Env, options: std.process.RunOptions, want: []const u8) !void {
    const r = try std.process.run(env.allocator, env.io, options);
    defer env.allocator.free(r.stdout);
    defer env.allocator.free(r.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try testing.expectEqualStrings(want, r.stdout);
}

test "a program is given the working directory and the environment of its spawn, and passes them on" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.registerProgram("where", whereAmI);
            try env.registerProgram("relay", relay);
            try env.dir.createDirPath(io, "jobs/one");
            try env.dir.writeFile(io, .{ .sub_path = "marker", .data = "root" });
            try env.dir.writeFile(io, .{ .sub_path = "jobs/marker", .data = "jobs" });
            try env.dir.writeFile(io, .{ .sub_path = "jobs/one/marker", .data = "one" });
            var map: std.process.Environ.Map = .init(env.allocator);
            defer map.deinit();
            try map.put("GREETING", "hello");
            try map.put("OTHER", "x");

            // Nothing said: the root, and no environment.
            try expectRun(env, .{ .argv = &.{"where"} }, "root|-");
            // By path, by handle, and with a map.
            try expectRun(env, .{ .argv = &.{"where"}, .cwd = .{ .path = "jobs" } }, "jobs|-");
            var d = try env.dir.openDir(io, "jobs/one", .{});
            try expectRun(env, .{ .argv = &.{"where"}, .cwd = .{ .dir = d }, .environ_map = &map }, "one|hello");
            // The child's directory is its own handle: the parent closing
            // its handle, or changing its map, afterwards changes nothing
            // for a child already started.
            var child = try std.process.spawn(io, .{ .argv = &.{"relay"}, .cwd = .{ .dir = d }, .environ_map = &map, .stdout = .pipe });
            d.close(io);
            try map.put("GREETING", "changed");
            var buf: [32]u8 = undefined;
            var r = child.stdout.?.readerStreaming(io, &buf);
            var out: [32]u8 = undefined;
            const n = try r.interface.readSliceShort(&out);
            // The grandchild inherited both from the relay.
            try testing.expectEqualStrings("one|hello", out[0..n]);
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
            // A path is taken from the spawning program's directory.
            try testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"where"}, .cwd = .{ .path = "nowhere" } }));
            try testing.expectError(error.NotDir, std.process.spawn(io, .{ .argv = &.{"where"}, .cwd = .{ .path = "marker" } }));
            // No handle of a child outlives it.
            try testing.expectEqual(@as(u32, 0), env.sim.vfs.openHandleCount());
        }
    }.run, .{ .iterations = 20, .personas = &.{ .linux_ext4, .windows_ntfs }, .faults = .{ .io_error_ppm = 0 } });
}

test "an environment too large for a child is SystemResources" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("where", whereAmI);
            var map: std.process.Environ.Map = .init(env.allocator);
            defer map.deinit();
            var name: [8]u8 = undefined;
            for (0..tardis.Sim.proc_env_max + 1) |i| try map.put(try std.fmt.bufPrint(&name, "V{d}", .{i}), "1");
            try testing.expectError(error.SystemResources, std.process.spawn(env.io, .{ .argv = &.{"where"}, .environ_map = &map }));
        }
    }.run, .{ .iterations = 2, .faults = .{ .io_error_ppm = 0 } });
}

/// A program for every command: answers by its name.
fn anything(p: *tardis.Process) anyerror!u8 {
    var buf: [64]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    try w.interface.print("ran {s}", .{p.argv[0]});
    try w.interface.flush();
    if (std.mem.eql(u8, p.argv[0], "segv")) p.term = if (@TypeOf(std.posix.SIG) == type and std.posix.SIG != void) .{ .signal = .SEGV } else .{ .unknown = 11 };
    return 3;
}

test "a program registered for every command runs what nothing else names; a program can end by a signal" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.registerProgram("echo", echo);
            try env.registerProgram(tardis.any_program, anything);
            const a = try std.process.run(env.allocator, env.io, .{ .argv = &.{ "echo", "named" } });
            defer env.allocator.free(a.stdout);
            defer env.allocator.free(a.stderr);
            try testing.expectEqualStrings("named", a.stdout);
            const b = try std.process.run(env.allocator, env.io, .{ .argv = &.{"/opt/tool"} });
            defer env.allocator.free(b.stdout);
            defer env.allocator.free(b.stderr);
            try testing.expectEqualStrings("ran /opt/tool", b.stdout);
            try testing.expectEqual(std.process.Child.Term{ .exited = 3 }, b.term);
            const c = try std.process.run(env.allocator, env.io, .{ .argv = &.{"segv"} });
            defer env.allocator.free(c.stdout);
            defer env.allocator.free(c.stderr);
            try testing.expect(c.term != .exited);
            try testing.expect(!c.term.success());
        }
    }.run, .{ .iterations = 10, .faults = .{ .io_error_ppm = 0 } });
}

test "rules: a spawn fails, is delayed, and is counted, by its command" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.registerProgram("echo", echo);
            env.calls().fail(.spawn, .{ .path = "**/git" }, error.AccessDenied, .{ .times = 1 });
            env.calls().delay(.spawn, .{ .path = "echo" }, 5 * std.time.ns_per_s, .{ .times = 1 });
            env.calls().expect(.spawn, .{ .path = "echo" }, .{ .at_least = 2, .at_most = 2 });
            try testing.expectError(error.AccessDenied, std.process.spawn(io, .{ .argv = &.{ "/usr/bin/git", "status" } }));
            // The rule is spent: now it is only a command nobody registered.
            try testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"git"} }));
            const before = Io.Clock.awake.now(io);
            for (0..2) |_| {
                const r = try std.process.run(env.allocator, io, .{ .argv = &.{ "echo", "x" } });
                env.allocator.free(r.stdout);
                env.allocator.free(r.stderr);
            }
            const waited = before.durationTo(Io.Clock.awake.now(io));
            try testing.expect(waited.toNanoseconds() >= 5 * std.time.ns_per_s);
        }
    }.run, .{ .iterations = 10, .faults = .{ .io_error_ppm = 0 } });
}

// A campaign over a sandbox's `execute`: run a tool in a scratch directory
// with a scrubbed environment, collect what it wrote, and clean up, with
// the tool failing, crashing, hanging and refusing to start.

const Sandbox = struct {
    const Result = union(enum) { ok: u32, tool_failed, tool_crashed, timed_out, could_not_start };

    /// `careless`: the bug. A tool that failed leaves its scratch
    /// directory behind, and the parent's environment is passed on whole.
    fn execute(io: Io, gpa: std.mem.Allocator, root: Io.Dir, id: u32, parent_env: *const std.process.Environ.Map, careless: bool) !Result {
        var name_buf: [32]u8 = undefined;
        const scratch_name = try std.fmt.bufPrint(&name_buf, "scratch/{d}", .{id});
        try root.createDirPath(io, scratch_name);
        var scratch = try root.openDir(io, scratch_name, .{});
        defer scratch.close(io);
        var keep = false;
        defer if (!keep) root.deleteTree(io, scratch_name) catch {};

        var clean: std.process.Environ.Map = .init(gpa);
        defer clean.deinit();
        if (parent_env.get("PATH")) |v| try clean.put("PATH", v);
        var child = std.process.spawn(io, .{
            .argv = &.{ "tool", "--out", "result" },
            .cwd = .{ .dir = scratch },
            .environ_map = if (careless) parent_env else &clean,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => return .could_not_start,
        };
        // A wait cannot be given up and the child then killed (a canceled
        // wait lets go of the child), so the time limit is on the child's
        // output: its end is the child's exit.
        const Event = union(enum) { drained: void, late: Io.Cancelable!void };
        var events: [2]Event = undefined;
        var select: Io.Select(Event) = .init(io, &events);
        // (`concurrent`, not `async`: an `async` may run its function
        // there and then, and the limit would never be raced.)
        select.concurrent(.drained, drain, .{ io, child.stdout.? }) catch {
            child.kill(io);
            return .could_not_start;
        };
        select.concurrent(.late, Io.sleep, .{ io, .fromSeconds(30), .awake }) catch {
            select.cancelDiscard();
            child.kill(io);
            return .could_not_start;
        };
        const first = select.await() catch |err| {
            select.cancelDiscard();
            child.kill(io);
            return err;
        };
        select.cancelDiscard();
        switch (first) {
            .drained => {},
            .late => {
                child.kill(io);
                return .timed_out;
            },
        }
        const term = try child.wait(io);
        switch (term) {
            .exited => |code| if (code != 0) {
                if (careless) keep = true;
                return .tool_failed;
            },
            else => return .tool_crashed,
        }
        var buf: [16]u8 = undefined;
        const text = scratch.readFile(io, "result", &buf) catch return .tool_failed;
        return .{ .ok = std.fmt.parseInt(u32, text, 10) catch return .tool_failed };
    }
};

/// Reads `file` to its end.
fn drain(io: Io, file: Io.File) void {
    var buf: [64]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    _ = r.interface.discardRemaining() catch {};
}

/// The tool, with the trouble the run drew for it (its first argument is
/// rewritten by the test through a file it reads: the mode).
fn tool(p: *tardis.Process) anyerror!u8 {
    var mode_buf: [16]u8 = undefined;
    const mode = Io.Dir.cwd().readFile(p.io, "mode", &mode_buf) catch "ok";
    // A sandboxed tool must not see the parent's secrets.
    if (p.getEnv("API_TOKEN") != null) {
        try Io.Dir.cwd().writeFile(p.io, .{ .sub_path = "leaked", .data = "1" });
    }
    try p.cwd.writeFile(p.io, .{ .sub_path = "partial", .data = "work in progress" });
    if (std.mem.eql(u8, mode, "fail")) return 2;
    if (std.mem.eql(u8, mode, "crash")) {
        p.term = .{ .unknown = 0xC0000005 };
        return 0;
    }
    if (std.mem.eql(u8, mode, "hang")) try p.io.sleep(.fromSeconds(3600), .awake);
    try p.cwd.writeFile(p.io, .{ .sub_path = p.argv[2], .data = "42" });
    return 0;
}

fn sandboxCampaign(env: *tardis.Env, careless: bool) !void {
    const io = env.io;
    try env.registerProgram("tool", tool);
    var parent: std.process.Environ.Map = .init(env.allocator);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("API_TOKEN", "hunter2");

    const Mode = enum { ok, fail, crash, hang, refused };
    var id: u32 = 0;
    while (id < 4) : (id += 1) {
        const mode = try env.fuzz(Mode);
        try env.dir.writeFile(io, .{ .sub_path = "mode", .data = @tagName(mode) });
        if (mode == .refused) env.calls().fail(.spawn, .{ .path = "tool" }, error.SystemResources, .{ .times = 1 });
        const got = try Sandbox.execute(io, env.allocator, env.dir, id, &parent, careless);
        const want: std.meta.Tag(Sandbox.Result) = switch (mode) {
            .ok => .ok,
            .fail => .tool_failed,
            .crash => .tool_crashed,
            .hang => .timed_out,
            .refused => .could_not_start,
        };
        try env.always("execute reports what happened to the tool", std.meta.activeTag(got) == want);
        if (got == .ok) try env.always("the tool's result is returned", got.ok == 42);
        var name: [32]u8 = undefined;
        const scratch = try std.fmt.bufPrint(&name, "scratch/{d}", .{id});
        const left = if (env.dir.access(io, scratch, .{})) |_| true else |_| false;
        try env.always("no scratch directory is left behind", !left);
        const leaked = if (env.dir.access(io, "leaked", .{})) |_| true else |_| false;
        try env.always("the tool never sees the parent's token", !leaked);
        env.sometimes("a tool timed out and was killed", mode == .hang);
        env.sometimes("a tool could not be started", mode == .refused);
    }
    try env.always("no handle is left open", env.sim.vfs.openHandleCount() == 0);
}

test "a sandbox's execute under a campaign: the tool fails, crashes, hangs and is refused; a careless one is found" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            return sandboxCampaign(env, false);
        }
    }.run, .{ .iterations = 60, .personas = &.{ .linux_ext4, .windows_ntfs }, .faults = .{ .io_error_ppm = 0 } });
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            return sandboxCampaign(env, true);
        }
    }.run, .{ .iterations = 60, .report = false, .faults = .{ .io_error_ppm = 0 } }));
}
