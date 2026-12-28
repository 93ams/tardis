//! Processes in system-call mode (`src/sim/sysproc.zig`, revision 220):
//! `fork`, `vfork`, `execve`, `wait4` and what a child has of its parent.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;

const supported = tardis.syscall_mode_supported;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, d));
}

fn errOf(e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

fn ok(rc: isize) !usize {
    if (rc < 0) {
        std.debug.print("a call failed: {t}\n", .{@as(linux.E, @fromBackingInt(@intCast(-rc)))});
        return error.CallFailed;
    }
    return @intCast(rc);
}

const mode: tardis.Options = .{ .iterations = 60, .mode = .syscalls };

fn fork() !usize {
    return ok(sys(.fork, 0, 0, 0, 0));
}

fn exitNow(code: u8) noreturn {
    _ = sys(.exit_group, code, 0, 0, 0);
    unreachable;
}

fn pipes(flags: usize) ![2]usize {
    var ends: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&ends), flags, 0, 0));
    return .{ @intCast(ends[0]), @intCast(ends[1]) };
}

const cloexec = 0o2000000;

/// Waits for `pid`: its status.
fn waitFor(pid: isize) !u32 {
    var status: u32 = 0;
    const got = try ok(sys(.wait4, @bitCast(pid), @intFromPtr(&status), 0, 0));
    if (pid > 0) try testing.expectEqual(@as(usize, @intCast(pid)), got);
    return status;
}

fn readAll(fd: usize, buf: []u8) ![]u8 {
    var n: usize = 0;
    while (true) {
        const got = try ok(sys(.read, fd, @intFromPtr(buf.ptr) + n, buf.len - n, 0));
        if (got == 0) return buf[0..n];
        n += got;
    }
}

var shared: u32 = 0;

fn childEnds(_: *Env) !void {
    shared = 0;
    var mine: [64]u32 = @splat(7);
    const p = try pipes(0);
    const parent: usize = @intCast(sys(.getpid, 0, 0, 0, 0));
    const pid = try fork();
    if (pid == 0) {
        for (&mine) |*x| x.* = 9;
        shared = 1;
        const said = [2]isize{ sys(.getpid, 0, 0, 0, 0), sys(.getppid, 0, 0, 0, 0) };
        _ = sys(.write, p[1], @intFromPtr(&said), 16, 0);
        exitNow(3);
    }
    // Its own copy of the stack was the child's, and the globals are not.
    for (mine) |x| try testing.expectEqual(7, x);
    try testing.expectEqual(1, shared);
    _ = try ok(sys(.close, p[1], 0, 0, 0));
    var said: [2]isize = undefined;
    // Its end of the pipe is closed: the read ends.
    try testing.expectEqual(16, (try readAll(p[0], std.mem.asBytes(&said))).len);
    try testing.expectEqual(@as(isize, @intCast(pid)), said[0]);
    try testing.expectEqual(@as(isize, @intCast(parent)), said[1]);
    try testing.expectEqual(3 << 8, try waitFor(@intCast(pid)));
    try testing.expectEqual(errOf(.CHILD), sys(.wait4, @bitCast(@as(isize, -1)), 0, 0, 0));
    _ = try ok(sys(.close, p[0], 0, 0, 0));
}

test "system-call mode: a forked child has its own stack and descriptors, and its parent waits for its end" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, childEnds, mode);
}

fn shouts(p: *tardis.Process) !u8 {
    // By `std.Io` and by a system call.
    var buf: [64]u8 = undefined;
    var w = p.stdout.writerStreaming(p.io, &buf);
    for (p.argv[1..]) |a| try w.interface.print("{s} ", .{a});
    try w.interface.print("{s};", .{p.getEnv("WHO") orelse "nobody"});
    try w.interface.flush();
    _ = sys(.write, 1, @intFromPtr("raw"), 3, 0);
    // What was close-on-exec is closed.
    return if (sys(.fcntl, 9, 1, 0, 0) == errOf(.BADF) and sys(.fcntl, 8, 1, 0, 0) == 0) 0 else 1;
}

fn runs(comptime call: linux.SYS) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            try env.registerProgram("shout", shouts);
            const p = try pipes(cloexec);
            _ = try ok(sys(.dup3, p[0], 9, cloexec, 0));
            _ = try ok(sys(.dup3, p[0], 8, 0, 0));
            const argv = [_:null]?[*:0]const u8{ "shout", "hello", "there" };
            const envp = [_:null]?[*:0]const u8{"WHO=me"};
            const pid = try start(call);
            if (pid == 0) {
                _ = sys(.dup2, p[1], 1, 0, 0);
                _ = sys(.execve, @intFromPtr("/bin/nothing"), @intFromPtr(&argv), @intFromPtr(&envp), 0);
                _ = sys(.execve, @intFromPtr("/bin/shout"), @intFromPtr(&argv), @intFromPtr(&envp), 0);
                exitNow(127);
            }
            _ = try ok(sys(.close, p[1], 0, 0, 0));
            var buf: [100]u8 = undefined;
            try testing.expectEqualStrings("hello there me;raw", try readAll(p[0], &buf));
            try testing.expectEqual(0, try waitFor(-1));
            for ([_]usize{ p[0], 8, 9 }) |fd| _ = try ok(sys(.close, fd, 0, 0, 0));
        }
        inline fn start(comptime which: linux.SYS) !usize {
            return ok(sys(which, 0, 0, 0, 0));
        }
    }.run;
}

test "system-call mode: a child calls execve, and its parent reads what the program writes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, runs(.fork), mode);
}

var handled: std.atomic.Value(u32) = .init(0);
var info_said: [3]i32 = @splat(0);

const Action = extern struct { handler: usize = 0, flags: u64 = 0, restorer: usize = 0, mask: u64 = 0 };

fn restore() callconv(.naked) noreturn {
    asm volatile (
        \\ movl $15, %%eax
        \\ syscall
    );
}

fn handle(sig: usize, handler: usize, flags: u64) !void {
    const a: Action = .{ .handler = handler, .flags = flags | 0x04000000, .restorer = @intFromPtr(&restore) };
    _ = try ok(sys(.rt_sigaction, sig, @intFromPtr(&a), 0, 8));
}

fn counts(_: i32, info: *const [32]i32, _: *anyopaque) callconv(.c) void {
    info_said = .{ info[2], info[4], info[6] }; // si_code, si_pid, si_status
    _ = handled.fetchAdd(1, .seq_cst);
}

fn sleepMs(n: i64) isize {
    const ts = [2]i64{ @divTrunc(n, 1000), @rem(n, 1000) * std.time.ns_per_ms };
    return sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
}

fn saysSignals(_: *tardis.Process) !u8 {
    // TERM was ignored, USR1 had a handler, USR2 is masked.
    var a: Action = .{ .handler = 5 };
    _ = sys(.rt_sigaction, 15, 0, @intFromPtr(&a), 8);
    if (a.handler != 1) return 1;
    _ = sys(.rt_sigaction, 10, 0, @intFromPtr(&a), 8);
    if (a.handler != 0) return 2;
    var mask: u64 = 0;
    _ = sys(.rt_sigprocmask, 0, 0, @intFromPtr(&mask), 8);
    if (mask != 1 << 11) return 3;
    // Not its parent's: the default action, which is to end.
    _ = sys(.kill, @bitCast(sys(.getpid, 0, 0, 0, 0)), 10, 0, 0);
    return 4;
}

fn signals(env: *Env) !void {
    handled.store(0, .seq_cst);
    try env.registerProgram("signals", saysSignals);
    try handle(17, @intFromPtr(&counts), 4);
    try handle(10, @intFromPtr(&counts), 4);
    try handle(15, 1, 0);
    const usr2: u64 = 1 << 11;
    var old: u64 = 0;
    _ = try ok(sys(.rt_sigprocmask, 0, @intFromPtr(&usr2), @intFromPtr(&old), 8));
    const pid = try fork();
    const argv = [_:null]?[*:0]const u8{"signals"};
    if (pid == 0) {
        // Its parent's handler is its own.
        _ = sys(.kill, @bitCast(sys(.getpid, 0, 0, 0, 0)), 10, 0, 0);
        if (handled.load(.seq_cst) != 1) exitNow(9);
        _ = sys(.execve, @intFromPtr("signals"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(10, try waitFor(@intCast(pid)));
    _ = sleepMs(1);
    try testing.expectEqual(2, handled.load(.seq_cst));
    try testing.expectEqual([3]i32{ 2, @intCast(pid), 10 }, info_said); // CLD_KILLED
    // Whoever ignores CHLD has nobody to wait for.
    try handle(17, 1, 0);
    const other = try fork();
    if (other == 0) exitNow(0);
    try testing.expectEqual(errOf(.CHILD), sys(.wait4, other, 0, 0, 0));
    try handle(17, 0, 0);
    // A wait is interrupted.
    try handle(10, @intFromPtr(&counts), 4);
    try env.registerProgram("sleeps", sleeps);
    const third = try fork();
    if (third == 0) {
        _ = sys(.execve, @intFromPtr("sleeps"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(@as(isize, 0), sys(.wait4, third, 0, 1, 0)); // WNOHANG
    const every = [4]i64{ 0, 0, 0, 20_000 };
    try handle(14, @intFromPtr(&counts), 4);
    _ = try ok(sys(.setitimer, 0, @intFromPtr(&every), 0, 0));
    try testing.expectEqual(errOf(.INTR), sys(.wait4, third, 0, 0, 0));
    // `waitid` says how, leaves it if asked, and takes it.
    var info: [32]i32 = @splat(0);
    _ = try ok(@bitCast(linux.syscall5(.waitid, 1, third, @intFromPtr(&info), 4 | 0x1000000, 0)));
    try testing.expectEqual([4]i32{ 17, 1, @intCast(third), 5 }, .{ info[0], info[2], info[4], info[6] });
    _ = try ok(@bitCast(linux.syscall5(.waitid, 0, 0, @intFromPtr(&info), 4, 0)));
    try testing.expectEqual(errOf(.CHILD), @as(isize, @bitCast(linux.syscall5(.waitid, 0, 0, 0, 4, 0))));
    _ = sys(.rt_sigprocmask, 2, @intFromPtr(&old), 0, 8);
}

fn sleeps(_: *tardis.Process) !u8 {
    _ = sleepMs(100);
    return 5;
}

test "system-call mode: a child's signals, and what its parent hears of its end" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, signals, mode);
}

fn busy(stop: *std.atomic.Value(u32), n: *u32) void {
    while (stop.load(.seq_cst) == 0) {
        n.* += 1;
        _ = sleepMs(1);
    }
}

/// What other tasks write to the parent's stack while the child is there
/// is not lost, and the child does not see it.
fn sharesStack(env: *Env) !void {
    var stop: std.atomic.Value(u32) = .init(0);
    var n: u32 = 0;
    var other = try env.io.concurrent(busy, .{ &stop, &n });
    _ = sleepMs(5);
    const before = n;
    const pid = try fork();
    if (pid == 0) {
        n = 1_000_000;
        for (0..20) |_| {
            _ = sleepMs(1);
            if (n != 1_000_000) exitNow(1);
        }
        // Its own child, on the same stack again.
        const inner = sys(.fork, 0, 0, 0, 0);
        if (inner == 0) {
            n += 1;
            _ = sleepMs(5);
            exitNow(if (n == 1_000_001) 0 else 2);
        }
        var status: u32 = 1;
        _ = sys(.wait4, @bitCast(inner), @intFromPtr(&status), 0, 0);
        exitNow(if (n == 1_000_000 and status == 0) 0 else 3);
    }
    try testing.expect(n >= before + 20 and n < 1000);
    stop.store(1, .seq_cst);
    other.await(env.io);
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
}

test "system-call mode: what others write to the parent's stack meanwhile is not lost" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, sharesStack, mode);
}

fn forksAndSleeps(_: *Env, child_pid: *std.atomic.Value(usize)) !void {
    const pid = try fork();
    if (pid == 0) {
        child_pid.store(@bitCast(sys(.getpid, 0, 0, 0, 0)), .seq_cst);
        while (true) _ = sleepMs(10);
    }
    child_pid.store(1, .seq_cst);
    try testing.expectEqual(9, try waitFor(@intCast(pid)));
    child_pid.store(2, .seq_cst);
}

fn killsParent(_: *Env, deep: usize) !void {
    const top = sys(.getpid, 0, 0, 0, 0);
    if (try fork() == 0) {
        if (deep == 1 and sys(.fork, 0, 0, 0, 0) != 0) while (true) {
            _ = sleepMs(10);
        };
        _ = sys(.kill, @bitCast(top), 9, 0, 0);
        while (true) _ = sleepMs(10);
    }
    return error.OutlivedItsKiller;
}

fn killed(env: *Env) !void {
    // The child is killed: its parent goes on.
    var pid: std.atomic.Value(usize) = .init(0);
    var p = try env.spawnProcess(0, forksAndSleeps, .{ env, &pid });
    while (pid.load(.seq_cst) == 0) _ = sleepMs(1);
    try testing.expectEqual(@as(isize, 0), sys(.kill, pid.load(.seq_cst), 9, 0, 0));
    while (env.processAlive(p)) _ = sleepMs(1);
    try testing.expectEqual(2, pid.load(.seq_cst));
    // The parent is: the child goes with it.
    pid.store(0, .seq_cst);
    p = try env.spawnProcess(0, forksAndSleeps, .{ env, &pid });
    while (pid.load(.seq_cst) == 0) _ = sleepMs(1);
    const child = pid.load(.seq_cst);
    env.killProcess(p);
    while (env.processAlive(p)) _ = sleepMs(1);
    _ = sleepMs(5);
    try testing.expectEqual(errOf(.SRCH), sys(.kill, child, 0, 0, 0));
    // The parent is, by its child, or its child's child.
    for (0..2) |deep| {
        const by = try env.spawnProcess(0, killsParent, .{ env, deep });
        while (env.processAlive(by)) _ = sleepMs(1);
    }
    // The node: both.
    pid.store(0, .seq_cst);
    try env.spawnOn(1, forksAndSleeps, .{ env, &pid });
    while (pid.load(.seq_cst) == 0) _ = sleepMs(1);
    env.crashNode(1, .process_crash);
    _ = sleepMs(20);
}

test "system-call mode: a child or its parent is killed, or their node crashes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 2;
    try tardis.check(gpa, killed, o);
}

test "system-call mode: vfork" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, vforks, mode);
}

/// Not in a function that returns: the child would use the stack its
/// parent has yet to return on.
inline fn vforkHere() isize {
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> isize),
        : [number] "{rax}" (58),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

fn vforks(env: *Env) !void {
    try env.registerProgram("sleeps", sleeps);
    var written: u32 = 0;
    const argv = [_:null]?[*:0]const u8{"sleeps"};
    const pid = try ok(vforkHere());
    if (pid == 0) {
        written = 4;
        _ = sys(.execve, @intFromPtr("sleeps"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    // The memory is the parent's, its stack too.
    try testing.expectEqual(4, @as(*volatile u32, &written).*);
    try testing.expectEqual(5 << 8, try waitFor(0));
}

threadlocal var own: u32 = 0;

fn forksInThread(result: *std.atomic.Value(u32)) void {
    var mine: [64]u32 = @splat(3);
    own = 5;
    const pid = sys(.fork, 0, 0, 0, 0);
    if (pid == 0) {
        for (&mine) |*x| x.* += own;
        _ = sleepMs(5);
        exitNow(@intCast(mine[63]));
    }
    var status: u32 = 0;
    _ = sys(.wait4, @bitCast(pid), @intFromPtr(&status), 0, 0);
    const kept = for (mine) |x| {
        if (x != 3) break false;
    } else own == 5;
    result.store(if (kept) status >> 8 else 1, .seq_cst);
}

fn threadForks(_: *Env) !void {
    var results: [2]std.atomic.Value(u32) = @splat(.init(0));
    var threads: [2]std.Thread = undefined;
    for (&threads, &results) |*t, *r| t.* = try std.Thread.spawn(.{}, forksInThread, .{r});
    for (&threads) |t| t.join();
    for (&results) |*r| try testing.expectEqual(8, r.load(.seq_cst));
}

test "system-call mode: threads fork" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (@import("builtin").link_libc) return error.SkipZigTest; // refused there
    try tardis.check(gpa, threadForks, mode);
}

fn endsOddly(comptime how: enum { returns, aborts, dies }) fn (*Env) anyerror!void {
    return struct {
        fn run(_: *Env) !void {
            const pid = try fork();
            if (pid == 0) switch (how) {
                .returns => return,
                .aborts => {
                    try handle(6, 0, 0);
                    _ = sys(.kill, @bitCast(sys(.getpid, 0, 0, 0, 0)), 6, 0, 0);
                },
                .dies => _ = sys(.exit, 9, 0, 0, 0),
            };
            const status = try waitFor(@intCast(pid));
            try testing.expectEqual(@as(u32, switch (how) {
                .returns => 1 << 8,
                .aborts => 6,
                .dies => 9 << 8,
            }), status);
        }
    }.run;
}

test "system-call mode: a child that returns, aborts or ends as a thread does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, endsOddly(.aborts), mode);
    try tardis.check(gpa, endsOddly(.dies), mode);
    var o = mode;
    o.report = false;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, endsOddly(.returns), o));
}

fn seesDirectory(p: *tardis.Process) !u8 {
    var text: [64]u8 = undefined;
    const n = try ok(sys(.getcwd, @intFromPtr(&text), 64, 0, 0));
    if (!std.mem.eql(u8, text[0 .. n - 1], "/some/where")) return 1;
    const fd = try ok(sys(.openat, @bitCast(@as(isize, -100)), @intFromPtr("file"), 0, 0));
    var byte: u8 = 0;
    _ = try ok(sys(.read, fd, @intFromPtr(&byte), 1, 0));
    // `std.Io` has the root, whatever the program has.
    try std.Io.Dir.cwd().access(p.io, "some/where/file", .{});
    return byte;
}

fn directories(env: *Env) !void {
    try env.registerProgram("sees", seesDirectory);
    try std.Io.Dir.cwd().createDirPath(env.io, "some/where");
    try std.Io.Dir.cwd().writeFile(env.io, .{ .sub_path = "some/where/file", .data = "A" });
    const argv = [_:null]?[*:0]const u8{"sees"};
    const pid = try fork();
    if (pid == 0) {
        if (sys(.chdir, @intFromPtr("some/where/file"), 0, 0, 0) != errOf(.NOTDIR)) exitNow(2);
        if (sys(.chdir, @intFromPtr("none"), 0, 0, 0) != errOf(.NOENT)) exitNow(3);
        if (sys(.chdir, @intFromPtr("some"), 0, 0, 0) != 0) exitNow(4);
        const fd = sys(.open, @intFromPtr("where"), 0o200000, 0, 0);
        if (sys(.fchdir, @bitCast(fd), 0, 0, 0) != 0) exitNow(5);
        _ = sys(.execve, @intFromPtr("sees"), @intFromPtr(&argv), 0, 0);
        exitNow(6);
    }
    try testing.expectEqual('A' << 8, try waitFor(@intCast(pid)));
}

test "system-call mode: a program's working directory" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, directories, mode);
}

// ----------------------------------------------------------------------
// Against the kernel

const Kind = enum { fork, fork2, wait4, waitid, setpgid, getpgid, setsid, getsid, getpgrp, getppid, kill, pipe, dup, dup3, dupfd, close, getfd, setfd, read, write, children, close_range };
const Op = struct { kind: Kind, a: u8, b: u8, c: u8 };
const ops_max = 60;
const Result = extern struct { rc: i64 = -1000, a: i64 = 0, b: i64 = 0, who: i64 = 0 };
const Record = extern struct {
    seed: u64,
    ran: u32,
    made: u32,
    pids: [ops_max + 1]i32,
    results: [ops_max]Result,
};

/// When the kernel's `init` does so for an ended parent is its own affair.
fn reapAll() void {
    while (sys(.wait4, @bitCast(@as(isize, -1)), 0, 1, 0) > 0) {}
}

/// One sequence, which the processes it makes go through together: a child
/// goes on with the next operation, and its parent with what the child
/// left, once it has ended.
const Runner = struct {
    ops: *const [ops_max]Op,
    record: *Record,
    at: *u32,

    /// A process by the order it was made in, which is the same on both
    /// sides; 0: none.
    fn who(r: Runner, pid: i64) i64 {
        for (r.record.pids[0..r.record.made], 0..) |p, i| if (p == pid) return @intCast(i + 1);
        return if (pid <= 0) pid else 1000;
    }

    fn pidOf(r: Runner, n: u8) isize {
        // One that never was, too.
        const i = n % (r.record.made + 1);
        return if (i == r.record.made) 0x3ffffff else r.record.pids[i];
    }

    fn run(r: Runner, depth: u32) void {
        while (r.at.* < ops_max) {
            const i = r.at.*;
            r.at.* += 1;
            const op = r.ops[i];
            const res = &r.record.results[i];
            res.who = r.who(sys(.getpid, 0, 0, 0, 0));
            // A child ends sooner or later, one way or another.
            if (depth > 0 and op.c < 60) {
                res.rc = 0;
                reapAll();
                if (op.c < 10) {
                    _ = sys(.kill, @bitCast(sys(.getpid, 0, 0, 0, 0)), 9, 0, 0);
                } else if (op.c < 20) {
                    _ = sys(.kill, @bitCast(sys(.getpid, 0, 0, 0, 0)), 15, 0, 0);
                }
                _ = sys(.exit_group, op.a, 0, 0, 0);
            }
            const fd: usize = 3 + op.a % 8;
            const pid = r.pidOf(op.a);
            const signed: isize = switch (op.b % 4) {
                0 => -1,
                1 => 0,
                2 => pid,
                else => -pid,
            };
            const wait_flags: usize = if (op.c & 1 != 0) 1 else 0;
            switch (op.kind) {
                .fork, .fork2 => {
                    if (depth >= 4) continue;
                    const child = sys(.fork, 0, 0, 0, 0);
                    if (child == 0) {
                        r.record.pids[r.record.made] = @intCast(sys(.getpid, 0, 0, 0, 0));
                        r.record.made += 1;
                        r.run(depth + 1);
                        reapAll();
                        _ = sys(.exit_group, 77, 0, 0, 0);
                    }
                    // The kernel's parent does not wait by itself.
                    const rc: isize = @bitCast(linux.syscall5(.waitid, 1, @bitCast(child), 0, 4 | 0x1000000, 0));
                    // One that nobody waits for is gone a little later.
                    if (rc == errOf(.CHILD)) while (sys(.kill, @bitCast(child), 0, 0, 0) == 0) {};
                    res.rc = r.who(child);
                },
                .wait4 => {
                    var status: u32 = 0xabcd;
                    res.rc = r.who(sys(.wait4, @bitCast(signed), @intFromPtr(&status), wait_flags | if (op.c % 17 == 0) @as(usize, 0x100) else 0, 0));
                    res.a = status;
                },
                .waitid => {
                    var info: [32]i32 = @splat(0x55);
                    var flags = wait_flags;
                    if (op.c % 13 != 0) flags |= 4;
                    if (op.c & 2 != 0) flags |= 0x1000000;
                    const id: isize = if (op.b % 4 == 3) pid else if (op.b & 16 != 0) 0 else pid;
                    res.rc = @bitCast(linux.syscall5(.waitid, if (op.b % 9 == 8) 7 else op.b % 3, @bitCast(id), @intFromPtr(&info), flags, 0));
                    res.a = r.who(info[4]);
                    res.b = @as(i64, info[0]) << 40 | @as(i64, info[2]) << 32 | @as(u32, @bitCast(info[6]));
                },
                .setpgid => res.rc = sys(.setpgid, if (op.b & 4 != 0) 0 else @bitCast(pid), switch (op.b % 4) {
                    0 => 0,
                    1 => @bitCast(@as(isize, -5)),
                    else => @bitCast(r.pidOf(op.c)),
                }, 0, 0),
                .getpgid => res.rc = r.who(sys(.getpgid, if (op.b & 1 != 0) 0 else @bitCast(pid), 0, 0, 0)),
                .getsid => res.rc = r.who(sys(.getsid, if (op.b & 1 != 0) 0 else @bitCast(pid), 0, 0, 0)),
                .getpgrp => res.rc = r.who(sys(.getpgrp, 0, 0, 0, 0)),
                .setsid => res.rc = r.who(sys(.setsid, 0, 0, 0, 0)),
                .getppid => if (depth > 0) {
                    res.rc = r.who(sys(.getppid, 0, 0, 0, 0));
                },
                // Nothing but whether it is there: all of them share a log.
                .kill => res.rc = sys(.kill, @bitCast(if (signed == -1) pid else signed), if (op.c % 11 == 0) 65 else 0, 0, 0),
                .children => {
                    const a: Action = .{ .handler = op.b % 2, .flags = 0x04000000 | if (op.b % 3 == 0) @as(u64, 2) else 0, .restorer = @intFromPtr(&restore) };
                    var old: Action = .{};
                    res.rc = sys(.rt_sigaction, 17, if (op.b & 8 != 0) @intFromPtr(&a) else 0, @intFromPtr(&old), 8);
                    res.a = @bitCast(old.handler);
                    res.b = @intCast(old.flags & 2);
                },
                .pipe => {
                    var ends: [2]i32 = .{ -1, -1 };
                    if (sys(.fcntl, 12, 1, 0, 0) >= 0) continue;
                    res.rc = sys(.pipe2, @intFromPtr(&ends), 0o4000 | if (op.b & 1 != 0) @as(usize, cloexec) else 0, 0, 0);
                    res.a = ends[0];
                    res.b = ends[1];
                },
                .dup => res.rc = if (sys(.fcntl, 12, 1, 0, 0) >= 0) -1 else sys(.dup, fd, 0, 0, 0),
                .dup3 => res.rc = sys(.dup3, fd, 3 + op.b % 8, if (op.c & 1 != 0) cloexec else 0, 0),
                .dupfd => res.rc = if (sys(.fcntl, 12, 1, 0, 0) >= 0) -1 else sys(.fcntl, fd, if (op.c & 1 != 0) 1030 else 0, 3 + op.b % 8, 0),
                .close => res.rc = sys(.close, fd, 0, 0, 0),
                .close_range => res.rc = sys(.close_range, fd, fd + op.b % 3, if (op.c & 1 != 0) 4 else 0, 0),
                .getfd => res.rc = sys(.fcntl, fd, 1, 0, 0),
                .setfd => res.rc = sys(.fcntl, fd, 2, op.b & 1, 0),
                // The other end is closed once every process has.
                .read => {
                    var byte: u8 = 0;
                    res.rc = sys(.read, fd, @intFromPtr(&byte), 1, 0);
                    res.a = byte;
                },
                .write => res.rc = sys(.write, fd, @intFromPtr(&op.c), 1, 0),
            }
        }
    }
};

fn sequence(seed: u64, record: *Record) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    var ops: [ops_max]Op = undefined;
    for (&ops) |*op| op.* = .{ .kind = random.enumValue(Kind), .a = random.int(u8), .b = random.int(u8), .c = random.int(u8) };
    record.* = .{ .seed = seed, .ran = 0, .made = 1, .pids = @splat(0), .results = @splat(.{}) };
    record.pids[0] = @intCast(sys(.getpid, 0, 0, 0, 0));
    // What earlier ones left open, waited for or ignored.
    _ = sys(.close_range, 3, 63, 0, 0);
    const a: Action = .{};
    _ = sys(.rt_sigaction, 17, @intFromPtr(&a), 0, 8);
    while (sys(.wait4, @bitCast(@as(isize, -1)), 0, 0, 0) >= 0) {}
    // In the record's own memory, which the kernel's processes share.
    const r: Runner = .{ .ops = &ops, .record = record, .at = &record.ran };
    r.run(0);
}

const sequences = 1000;
var records: []Record = &.{};

fn compared(env: *Env) !void {
    if (env.iteration < records.len) sequence(env.seed, &records[env.iteration]);
}

test "system-call mode: random sequences of process calls answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const bytes = 2 * sequences * @sizeOf(Record);
    const map: isize = @bitCast(linux.syscall6(.mmap, 0, bytes, 3, 0x21, @bitCast(@as(isize, -1)), 0));
    try testing.expect(map > 0);
    defer _ = sys(.munmap, @intCast(map), bytes, 0, 0);
    const all = @as([*]Record, @ptrFromInt(@as(usize, @intCast(map))))[0 .. 2 * sequences];
    records = all[0..sequences];
    const real = all[sequences..];
    try tardis.check(gpa, compared, .{ .iterations = sequences, .mode = .syscalls, .swarm = false, .shrink = false, .determinism_check_every = 0 });
    const pid: isize = @bitCast(linux.fork());
    if (pid == 0) {
        // A session of its own, as a node's process is, and SIGPIPE as
        // Zig's start code leaves it.
        _ = sys(.setsid, 0, 0, 0, 0);
        const a: Action = .{ .handler = 1 };
        _ = sys(.rt_sigaction, 13, @intFromPtr(&a), 0, 8);
        for (records, real) |*sim, *r| sequence(sim.seed, r);
        linux.exit_group(0);
    }
    var status: u32 = 0;
    _ = sys(.wait4, @intCast(pid), @intFromPtr(&status), 0, 0);
    try testing.expectEqual(0, status);
    var different: usize = 0;
    var made: usize = 0;
    for (records, real) |*got, *want| {
        try testing.expectEqual(ops_max, want.ran);
        made += want.made - 1;
        const at = for (0..ops_max) |i| {
            if (!std.meta.eql(got.results[i], want.results[i])) break i;
        } else continue;
        different += 1;
        if (different > 3) continue;
        var prng: std.Random.DefaultPrng = .init(got.seed);
        const random = prng.random();
        std.debug.print("seed 0x{x}, call {d}: the kernel gave {any}\n  the simulator {any}\n", .{ got.seed, at, want.results[at], got.results[at] });
        for (0..at + 1) |k| {
            const op: Op = .{ .kind = random.enumValue(Kind), .a = random.int(u8), .b = random.int(u8), .c = random.int(u8) };
            const w = want.results[k];
            std.debug.print("    {d}: process {d}: {t} {d} {d} {d} -> {d} {d} {d}\n", .{ k, w.who, op.kind, op.a, op.b, op.c, w.rc, w.a, w.b });
        }
    }
    try testing.expect(made > 2 * sequences);
    if (different > 0) {
        std.debug.print("{d} of {d} sequences differ\n", .{ different, sequences });
        return error.SimulatorDisagreesWithKernel;
    }
}

// ----------------------------------------------------------------------
// Through libraries

/// Says what it reads, louder, and how it was called.
fn loud(p: *tardis.Process) !u8 {
    var in_buf: [64]u8 = undefined;
    var out_buf: [64]u8 = undefined;
    var r = p.stdin.readerStreaming(p.io, &in_buf);
    var w = p.stdout.writerStreaming(p.io, &out_buf);
    for (p.argv[1..]) |a| try w.interface.print("[{s}]", .{a});
    while (r.interface.takeByte()) |c| try w.interface.writeByte(std.ascii.toUpper(c)) else |err| if (err != error.EndOfStream) return err;
    try w.interface.flush();
    return @intCast(p.argv.len);
}

fn standardSpawn(env: *Env) !void {
    try env.registerProgram("loud", loud);
    var threaded: std.Io.Threaded = .init(env.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var child = try std.process.spawn(io, .{ .argv = &.{ "/bin/loud", "one" }, .stdin = .pipe, .stdout = .pipe });
    try child.stdin.?.writeStreamingAll(io, "hello");
    child.stdin.?.close(io);
    child.stdin = null;
    var buf: [64]u8 = undefined;
    var r = child.stdout.?.readerStreaming(io, &buf);
    const text = try r.interface.allocRemaining(env.allocator, .limited(100));
    defer env.allocator.free(text);
    try testing.expectEqualStrings("[one]HELLO", text);
    try testing.expectEqual(2, (try child.wait(io)).exited);
    try testing.expectError(error.FileNotFound, std.process.spawn(io, .{ .argv = &.{"/bin/none"} }));
}

test "system-call mode: the standard library's own spawn" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, standardSpawn, mode);
}

const libc = struct {
    const File = opaque {};
    extern "c" fn fork() i32;
    extern "c" fn _exit(i32) noreturn;
    extern "c" fn waitpid(i32, ?*i32, i32) i32;
    extern "c" fn getpid() i32;
    extern "c" fn system([*:0]const u8) i32;
    extern "c" fn popen([*:0]const u8, [*:0]const u8) ?*File;
    extern "c" fn pclose(*File) i32;
    extern "c" fn fgets([*]u8, i32, *File) ?[*:0]u8;
    extern "c" fn execvp([*:0]const u8, [*:null]const ?[*:0]const u8) i32;
    extern "c" fn posix_spawnp(*i32, [*:0]const u8, ?*const anyopaque, ?*const anyopaque, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8) i32;
    extern "c" fn pthread_self() *anyopaque;
    extern "c" fn raise(i32) i32;
};

/// `sh -c TEXT`, or `sh -c -- TEXT` as glibc's `popen` calls it: says the
/// text.
fn shell(p: *tardis.Process) !u8 {
    const text = p.argv[p.argv.len - 1];
    if (text.len != 0) _ = sys(.write, 1, @intFromPtr(text.ptr), text.len, 0);
    return 3;
}

fn throughC(env: *Env) !void {
    try env.registerProgram("sh", shell);
    try env.registerProgram("loud", loud);
    var status: i32 = 0;
    var pid = libc.fork();
    if (pid == 0) libc._exit(if (libc.getpid() == sys(.getpid, 0, 0, 0, 0)) 5 else 6);
    try testing.expectEqual(pid, libc.waitpid(pid, &status, 0));
    try testing.expectEqual(5 << 8, status);
    // Its parent's own number is as it was, which `raise` goes by.
    try handle(10, 1, 0);
    try testing.expectEqual(0, libc.raise(10));
    const argv = [_:null]?[*:0]const u8{ "loud", "x", "y" };
    pid = libc.fork();
    if (pid == 0) {
        _ = sys(.close, 0, 0, 0, 0);
        _ = libc.execvp("loud", &argv);
        libc._exit(127);
    }
    try testing.expectEqual(pid, libc.waitpid(pid, &status, 0));
    try testing.expectEqual(1 << 8, @min(status, 1 << 8)); // no input: an error
    try testing.expectEqual(3 << 8, libc.system(""));
    const f = libc.popen("some words", "r").?;
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("some words", std.mem.span(libc.fgets(&buf, 32, f).?));
    try testing.expectEqual(3 << 8, libc.pclose(f));
    const envp = [_:null]?[*:0]const u8{};
    const p = try pipes(cloexec);
    _ = sys(.close, p[1], 0, 0, 0);
    _ = sys(.close, p[0], 0, 0, 0);
    try testing.expectEqual(0, libc.posix_spawnp(&pid, "sh", null, null, &[_:null]?[*:0]const u8{ "sh", "-c", "" }, &envp));
    try testing.expectEqual(pid, libc.waitpid(-1, &status, 0));
    try testing.expectEqual(3 << 8, status);
    try testing.expectEqual(@backingInt(linux.E.NOENT), @as(u16, @intCast(libc.posix_spawnp(&pid, "nothing", null, null, &argv, &envp))));
}

test "system-call mode: a C library's fork, system, popen and posix_spawn" {
    if (!supported or !@import("builtin").link_libc or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, throughC, mode);
}

fn argIsMine(p: *tardis.Process) !u8 {
    return p.argv[1][0];
}

fn forkExec(name: u8, out: *std.atomic.Value(u32)) void {
    const text = [_:0]u8{name};
    const argv = [_:null]?[*:0]const u8{ "arg", &text };
    const pid = sys(.fork, 0, 0, 0, 0);
    if (pid == 0) {
        _ = sys(.execve, @intFromPtr("arg"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    var status: u32 = 0;
    _ = sys(.wait4, @bitCast(pid), @intFromPtr(&status), 0, 0);
    out.store(status >> 8, .seq_cst);
}

fn argumentsApart(env: *Env) !void {
    try env.registerProgram("arg", argIsMine);
    var r: [2]std.atomic.Value(u32) = @splat(.init(0));
    var a = try env.io.concurrent(forkExec, .{ 'a', &r[0] });
    var b = try env.io.concurrent(forkExec, .{ 'b', &r[1] });
    a.await(env.io);
    b.await(env.io);
    try testing.expectEqual([2]u32{ 'a', 'b' }, .{ r[0].load(.seq_cst), r[1].load(.seq_cst) });
}

test "system-call mode: two children call execve at once, each with its own arguments" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, argumentsApart, mode);
}

var ticks: std.atomic.Value(u32) = .init(0);

var spoiled: std.atomic.Value(u32) = .init(0);

fn forksTicker() void {
    var mine: [256]u32 = @splat(3);
    const pid = sys(.fork, 0, 0, 0, 0);
    if (pid == 0) {
        for (0..50) |_| {
            _ = sleepMs(1);
            _ = ticks.fetchAdd(1, .seq_cst);
            for (&mine) |*x| if (@as(*volatile u32, x).* != 3) {
                spoiled.store(1, .seq_cst);
            };
        }
        exitNow(0);
    }
}

fn leavesTicker(p: *tardis.Process) !u8 {
    _ = try p.io.concurrent(forksTicker, .{});
    _ = sleepMs(10);
    return 0;
}

fn usesStack() u32 {
    var x: [2048]u32 = @splat(77);
    for (0..60) |i| {
        x[i * 7] +%= 1;
        _ = sleepMs(1);
    }
    var sum: u32 = 0;
    for (&x) |*v| sum +%= @as(*volatile u32, v).*;
    return sum;
}

fn endsWithIt(env: *Env) !void {
    ticks.store(0, .seq_cst);
    spoiled.store(0, .seq_cst);
    try env.registerProgram("ret", leavesTicker);
    var c = try std.process.spawn(env.io, .{ .argv = &.{"ret"} });
    _ = try c.wait(env.io);
    const then = ticks.load(.seq_cst);
    var f: [6]std.Io.Future(u32) = undefined;
    for (&f) |*x| x.* = try env.io.concurrent(usesStack, .{});
    for (&f) |*x| try testing.expectEqual(77 * 2048 + 60, x.await(env.io));
    const now = ticks.load(.seq_cst);
    try testing.expectEqual(then, now);
}

test "system-call mode: a program's child ends with it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, endsWithIt, .{ .iterations = 5, .mode = .syscalls, .shrink = false });
}

fn addsOne(x: *u32) void {
    x.* += 1;
}

fn threadOfChild(_: *Env) !void {
    var v: u32 = 1;
    const pid = try fork();
    if (pid == 0) {
        v = 10;
        const t = std.Thread.spawn(.{}, addsOne, .{&v}) catch exitNow(1);
        t.join();
        exitNow(if (@as(*volatile u32, &v).* == 11) 0 else @intCast(100 + v));
    }
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
    try testing.expectEqual(1, @as(*volatile u32, &v).*);
}

test "system-call mode: a thread of a child sees the child's stack" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (@import("builtin").link_libc) return error.SkipZigTest;
    try tardis.check(gpa, threadOfChild, .{ .iterations = 5, .mode = .syscalls, .shrink = false });
}

fn readsOne(io: std.Io, f: std.Io.File) anyerror!usize {
    var b: [4]u8 = undefined;
    return f.readStreaming(io, &.{&b});
}

fn cancelsRead(p: *tardis.Process) !u8 {
    var f = try p.io.concurrent(readsOne, .{ p.io, p.stdin });
    try p.io.sleep(.fromMilliseconds(5), .awake);
    if (f.cancel(p.io)) |_| return 1 else |err| return if (err == error.Canceled) 0 else 2;
}

fn canceledRead(env: *Env) !void {
    try env.registerProgram("canc", cancelsRead);
    const p = try pipes(cloexec);
    const argv = [_:null]?[*:0]const u8{"canc"};
    const pid = try fork();
    if (pid == 0) {
        _ = sys(.dup2, p[0], 0, 0, 0);
        _ = sys(.execve, @intFromPtr("canc"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
    for (p) |fd| _ = sys(.close, fd, 0, 0, 0);
}

test "system-call mode: a read of standard input that is canceled after execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, canceledRead, .{ .iterations = 5, .mode = .syscalls, .shrink = false });
}

fn saysInner(p: *tardis.Process) !u8 {
    try p.stdout.writeStreamingAll(p.io, "inner");
    return 0;
}

fn startsInner(p: *tardis.Process) !u8 {
    try p.stdout.writeStreamingAll(p.io, "outer ");
    var c = try std.process.spawn(p.io, .{ .argv = &.{"inner"} });
    const t = try c.wait(p.io);
    return t.exited;
}

fn passesOn(env: *Env) !void {
    try env.registerProgram("outer", startsInner);
    try env.registerProgram("inner", saysInner);
    const p = try pipes(cloexec);
    const argv = [_:null]?[*:0]const u8{"outer"};
    const pid = try fork();
    if (pid == 0) {
        _ = sys(.dup2, p[1], 1, 0, 0);
        _ = sys(.execve, @intFromPtr("outer"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    _ = sys(.close, p[1], 0, 0, 0);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("outer inner", try readAll(p[0], &buf));
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
    _ = sys(.close, p[0], 0, 0, 0);
}

test "system-call mode: std.process.spawn passes on what execve left at 1" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, passesOn, .{ .iterations = 5, .mode = .syscalls, .shrink = false });
}

fn sleepsAwhile(_: *tardis.Process) !u8 {
    _ = sleepMs(100);
    return 0;
}

fn alarmGoesOn(env: *Env) !void {
    try env.registerProgram("slow", sleepsAwhile);
    const argv = [_:null]?[*:0]const u8{"slow"};
    const pid = try fork();
    if (pid == 0) {
        const every = [4]i64{ 0, 0, 0, 20_000 };
        _ = sys(.setitimer, 0, @intFromPtr(&every), 0, 0);
        _ = sys(.execve, @intFromPtr("slow"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(14, try waitFor(@intCast(pid)));
}

test "system-call mode: an alarm goes on over execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, alarmGoesOn, .{ .iterations = 5, .mode = .syscalls, .shrink = false });
}

fn returnsZero(_: *tardis.Process) !u8 {
    return 0;
}

fn allocates(comptime execs: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            try env.registerProgram("p", returnsZero);
            const pid = try fork();
            if (pid == 0) {
                const path = std.fmt.allocPrintSentinel(env.allocator, "/bin/p", .{}, 0) catch exitNow(1);
                const argv = [_:null]?[*:0]const u8{path.ptr};
                if (execs) _ = sys(.execve, @intFromPtr(path.ptr), @intFromPtr(&argv), 0, 0);
                exitNow(0);
            }
            try testing.expectEqual(0, try waitFor(@intCast(pid)));
        }
    }.run;
}

test "system-call mode: what a child allocated is no leak once it calls execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, allocates(true), .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

test "system-call mode: what a child allocated is no leak once it ends" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, allocates(false), .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn leads(_: *Env, said: *std.atomic.Value(isize)) !void {
    said.store(sys(.setsid, 0, 0, 0, 0), .seq_cst);
    while (true) _ = sleepMs(10);
}

fn leadsAgain(env: *Env) !void {
    for (0..2) |_| {
        var said: std.atomic.Value(isize) = .init(0);
        _ = try env.spawnProcess(1, leads, .{ env, &said });
        while (said.load(.seq_cst) == 0) _ = sleepMs(1);
        try testing.expect(said.load(.seq_cst) > 0);
        env.crashNode(1, .process_crash);
    }
}

test "system-call mode: setsid after a crash" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, leadsAgain, .{ .iterations = 2, .nodes = 2, .mode = .syscalls, .shrink = false });
}

fn aboveAll(_: *Env) !void {
    const p = try pipes(0);
    try testing.expectEqual(@as(isize, 0), sys(.close_range, 5000, 0xffffffff, 4, 0));
    for (p) |fd| _ = sys(.close, fd, 0, 0, 0);
}

test "system-call mode: close_range above every open number" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, aboveAll, .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn childWaits(env: *Env) !void {
    const p = try pipes(0);
    const pid = try fork();
    if (pid == 0) {
        const inner = sys(.fork, 0, 0, 0, 0);
        _ = inner;
        exitNow(0);
    }
    _ = try waitFor(@intCast(pid));
    var writer = try env.io.concurrent(struct {
        fn w(fd: usize) void {
            _ = sleepMs(5);
            _ = sys(.write, fd, @intFromPtr("abcd"), 4, 0);
            _ = sleepMs(5);
            _ = sys(.write, fd, @intFromPtr("efgh"), 4, 0);
            _ = sleepMs(5);
            _ = sys(.write, fd, @intFromPtr("ijkl"), 4, 0);
        }
    }.w, .{p[1]});
    var buf: [4]u8 = "....".*;
    const c = try fork();
    if (c == 0) {
        if (sys(.read, p[0], @intFromPtr(&buf), 4, 0) != 4 or !std.mem.eql(u8, &buf, "abcd")) exitNow(1);
        var pf: [2]u32 = .{ @intCast(p[0]), 1 };
        if (sys(.poll, @intFromPtr(&pf), 1, @bitCast(@as(isize, -1)), 0) != 1 or pf[1] != 0x10001) exitNow(2);
        _ = sys(.read, p[0], @intFromPtr(&buf), 4, 0);
        const ep = sys(.epoll_create1, 0, 0, 0, 0);
        var ev: linux.epoll_event = .{ .events = 1, .data = .{ .u64 = 99 } };
        _ = sys(.epoll_ctl, @bitCast(ep), 1, p[0], @intFromPtr(&ev));
        var got: [2]linux.epoll_event = undefined;
        if (sys(.epoll_wait, @bitCast(ep), @intFromPtr(&got), 2, @bitCast(@as(isize, -1))) != 1 or got[0].data.u64 != 99) exitNow(3);
        _ = sys(.read, p[0], @intFromPtr(&buf), 4, 0);
        if (!std.mem.eql(u8, &buf, "ijkl")) exitNow(4);
        exitNow(0);
    }
    try testing.expectEqualStrings("....", &buf);
    try testing.expectEqual(0, try waitFor(@intCast(c)));
    writer.await(env.io);
    for (p) |fd| _ = sys(.close, fd, 0, 0, 0);
}

test "system-call mode: calls of a child that wait write to its own stack" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, childWaits, mode);
}

fn addsLater(x: *u32) std.Io.Cancelable!void {
    _ = sleepMs(1);
    x.* += 1;
}

fn groupInChild(env: *Env) !void {
    var n: u32 = 0;
    const c = try fork();
    if (c == 0) {
        var g: std.Io.Group = .init;
        for (0..3) |_| g.concurrent(env.io, addsLater, .{&n}) catch exitNow(1);
        g.await(env.io) catch exitNow(2);
        exitNow(if (@as(*volatile u32, &n).* == 3) 0 else 3);
    }
    try testing.expectEqual(0, @as(*volatile u32, &n).*);
    try testing.expectEqual(0, try waitFor(@intCast(c)));
}

test "system-call mode: a group in a child" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, groupInChild, .{ .iterations = 3, .mode = .syscalls, .shrink = false });
}

var handler_child: i32 = 0;

fn forksInHandler(_: i32) callconv(.c) void {
    handler_child = @intCast(sys(.fork, 0, 0, 0, 0));
}

fn handlerForks(_: *Env) !void {
    var mine: [32]u32 = @splat(1);
    try handle(10, @intFromPtr(&forksInHandler), 0);
    const me = sys(.getpid, 0, 0, 0, 0);
    _ = sys(.kill, @bitCast(me), 10, 0, 0);
    if (sys(.getpid, 0, 0, 0, 0) != me) {
        for (&mine) |*x| x.* = 2;
        var mask: u64 = 0;
        _ = sys(.rt_sigprocmask, 0, 0, @intFromPtr(&mask), 8);
        exitNow(if (mask == 0) 7 else 8);
    }
    for (&mine) |*x| try testing.expectEqual(1, @as(*volatile u32, x).*);
    try testing.expectEqual(7 << 8, try waitFor(handler_child));
}

test "system-call mode: fork in a signal handler" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, handlerForks, mode);
}

fn writesFile(p: *tardis.Process) !u8 {
    var b: [8]u8 = undefined;
    var w = p.stdout.writer(p.io, &b);
    try w.interface.writeAll("one two three four five");
    try w.interface.flush();
    _ = sys(.write, 1, @intFromPtr("!"), 1, 0);
    const st = p.stdout.stat(p.io) catch return 3;
    if (st.size != 25) return @intCast(100 + st.size % 100);
    p.stdout.close(p.io);
    if (sys(.write, 1, @intFromPtr("x"), 1, 0) != errOf(.BADF)) return 4;
    if (p.stdin.stat(p.io)) |_| {} else |_| return 5;
    return 0;
}

fn outputIsFile(env: *Env) !void {
    try env.registerProgram("f", writesFile);
    const argv = [_:null]?[*:0]const u8{"f"};
    const c = try fork();
    if (c == 0) {
        const fd = sys(.open, @intFromPtr("/out"), 0o101 | 0o2000000, 0o644, 0);
        _ = sys(.write, @bitCast(fd), @intFromPtr("#"), 1, 0);
        _ = sys(.dup2, @bitCast(fd), 1, 0, 0);
        _ = sys(.execve, @intFromPtr("f"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    const st = try waitFor(@intCast(c));
    var buf: [64]u8 = undefined;
    const got = try std.Io.Dir.cwd().readFile(env.io, "out", &buf);
    try testing.expectEqualStrings("#one two three four five!", got);
    try testing.expectEqual(0, st);
}

test "system-call mode: standard output that is a file" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, outputIsFile, .{ .iterations = 3, .mode = .syscalls, .shrink = false });
}

fn saysA(p: *tardis.Process) !u8 {
    try p.stdout.writeStreamingAll(p.io, "a");
    const argv = [_:null]?[*:0]const u8{"saysB"};
    _ = sys(.execve, @intFromPtr("saysB"), @intFromPtr(&argv), 0, 0);
    return 9;
}

fn saysB(p: *tardis.Process) !u8 {
    try p.stdout.writeStreamingAll(p.io, "b");
    const argv = [_:null]?[*:0]const u8{"saysC"};
    if (sys(.fork, 0, 0, 0, 0) == 0) {
        _ = sys(.execve, @intFromPtr("saysC"), @intFromPtr(&argv), 0, 0);
        return 9;
    }
    var st: u32 = 0;
    _ = sys(.wait4, @bitCast(@as(isize, -1)), @intFromPtr(&st), 0, 0);
    return @intCast(st >> 8);
}

fn saysC(p: *tardis.Process) !u8 {
    try p.stdout.writeStreamingAll(p.io, "c");
    return 6;
}

fn chain(env: *Env) !void {
    try env.registerProgram("saysA", saysA);
    try env.registerProgram("saysB", saysB);
    try env.registerProgram("saysC", saysC);
    var c = try std.process.spawn(env.io, .{ .argv = &.{"saysA"}, .stdout = .pipe });
    var b: [16]u8 = undefined;
    var r = c.stdout.?.readerStreaming(env.io, &b);
    const text = try r.interface.allocRemaining(env.allocator, .limited(100));
    defer env.allocator.free(text);
    try testing.expectEqualStrings("abc", text);
    try testing.expectEqual(6, (try c.wait(env.io)).exited);
    // and waited for by number
    c = try std.process.spawn(env.io, .{ .argv = &.{"saysC"} });
    try testing.expectEqual(6 << 8, try waitFor(c.id.?));
}

test "system-call mode: a program that std started forks and calls execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, chain, mode);
}

fn hasNoInput(_: *tardis.Process) !u8 {
    return if (sys(.fcntl, 0, 1, 0, 0) == errOf(.BADF)) 0 else 1;
}

fn closesInput(env: *Env) !void {
    try env.registerProgram("g", hasNoInput);
    const argv = [_:null]?[*:0]const u8{"g"};
    const c = try fork();
    if (c == 0) {
        _ = sys(.fcntl, 0, 2, 1, 0);
        if (sys(.fcntl, 0, 1, 0, 0) != 1) exitNow(5);
        _ = sys(.execve, @intFromPtr("g"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(0, try waitFor(@intCast(c)));
}

test "system-call mode: standard input that is close-on-exec" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, closesInput, .{ .iterations = 3, .mode = .syscalls, .shrink = false });
}

fn answersOne(p: *tardis.Process) !u8 {
    const fd: usize = p.argv[1][0] - '0';
    const c = sys(.accept4, fd, 0, 0, 0);
    if (c < 0) return 1;
    _ = sys(.write, @bitCast(c), @intFromPtr("hey"), 3, 0);
    return 0;
}

fn listensAndExecs(env: *Env, up: *std.atomic.Value(u32)) !void {
    _ = env;
    const fd = try ok(sys(.socket, 2, 1, 0, 0));
    var addr: [16]u8 = @splat(0);
    addr[0] = 2;
    addr[2] = 0x1f;
    addr[3] = 0x90;
    _ = try ok(sys(.bind, fd, @intFromPtr(&addr), 16, 0));
    _ = try ok(sys(.listen, fd, 5, 0, 0));
    const text = [_:0]u8{@as(u8, @intCast(fd)) + '0'};
    const argv = [_:null]?[*:0]const u8{ "h", &text };
    if (try fork() == 0) {
        _ = sys(.execve, @intFromPtr("h"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    up.store(1, .seq_cst);
}

fn inheritedListener(env: *Env) !void {
    try env.registerProgram("h", answersOne);
    var up: std.atomic.Value(u32) = .init(0);
    const by = try env.spawnProcess(0, listensAndExecs, .{ env, &up });
    while (up.load(.seq_cst) == 0 or env.processAlive(by)) _ = sleepMs(1);
    const fd = try ok(sys(.socket, 2, 1, 0, 0));
    var addr: [16]u8 = @splat(0);
    addr[0] = 2;
    addr[2] = 0x1f;
    addr[3] = 0x90;
    addr[4] = 127;
    addr[7] = 1;
    _ = try ok(sys(.connect, fd, @intFromPtr(&addr), 16, 0));
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("hey", try readAll(fd, &buf));
    _ = sys(.close, fd, 0, 0, 0);
}

test "system-call mode: a listener outlives the process that opened it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, inheritedListener, mode);
}

fn hasNoTimer(_: *tardis.Process) !u8 {
    return if (sys(.timer_settime, 0, 0, @intFromPtr(&[4]u64{ 0, 0, 1, 0 }), 0) == errOf(.INVAL)) 0 else 1;
}

fn timerGoes(env: *Env) !void {
    try env.registerProgram("timerGoes", hasNoTimer);
    const argv = [_:null]?[*:0]const u8{"timerGoes"};
    const pid = try fork();
    if (pid == 0) {
        var id: i32 = 0;
        _ = sys(.timer_create, 1, 0, @intFromPtr(&id), 0);
        _ = sys(.execve, @intFromPtr("timerGoes"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
}

test "system-call mode: execve deletes the timers of timer_create" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timerGoes, .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn execsPastTicker(p: *tardis.Process) !u8 {
    _ = try p.io.concurrent(forksTicker, .{});
    _ = sleepMs(10);
    const argv = [_:null]?[*:0]const u8{"slow"};
    _ = sys(.execve, @intFromPtr("slow"), @intFromPtr(&argv), 0, 0);
    return 9;
}

fn endsAtExec(env: *Env) !void {
    ticks.store(0, .seq_cst);
    try env.registerProgram("outer", execsPastTicker);
    try env.registerProgram("slow", sleepsAwhile);
    var c = try std.process.spawn(env.io, .{ .argv = &.{"outer"} });
    _ = sleepMs(20);
    var f: [6]std.Io.Future(u32) = undefined;
    for (&f) |*x| x.* = try env.io.concurrent(usesStack, .{});
    for (&f) |*x| try testing.expectEqual(77 * 2048 + 60, x.await(env.io));
    _ = try c.wait(env.io);
}

test "system-call mode: a child of another thread ends as the program calls execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, endsAtExec, .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn noRoom(_: *Env) !void {
    // As a shell: more children than there is room for, then all are waited for.
    var n: u32 = 0;
    while (true) : (n += 1) {
        const pid = sys(.fork, 0, 0, 0, 0);
        if (pid == 0) exitNow(@intCast(n));
        if (pid < 0) {
            try testing.expectEqual(errOf(.AGAIN), pid);
            break;
        }
    }
    try testing.expectEqual(16, n);
    for (0..16) |i| try testing.expectEqual(@as(u32, @intCast(i)) << 8, try waitFor(-1));
    if (try fork() == 0) exitNow(0);
    _ = try waitFor(-1);
}

test "system-call mode: no room for another child" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, noRoom, mode);
}

fn parentUntouched(_: *Env) !void {
    var v: u32 = 1;
    const pid = try fork();
    if (pid == 0) {
        v = 10;
        const t = std.Thread.spawn(.{}, addsOne, .{&v}) catch exitNow(1);
        t.join();
        exitNow(0);
    }
    _ = try waitFor(@intCast(pid));
    try testing.expectEqual(1, @as(*volatile u32, &v).*);
}

test "system-call mode: the parent's stack is as it was after a child's thread ran" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (@import("builtin").link_libc) return error.SkipZigTest;
    try tardis.check(gpa, parentUntouched, .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn timesOut(p: *tardis.Process) !u8 {
    var b: [4]u8 = undefined;
    const r = p.io.operateTimeout(.{ .file_read_streaming = .{ .file = p.stdin, .data = &.{&b} } }, .{ .duration = .{ .raw = .fromMilliseconds(5), .clock = .awake } });
    if (r) |_| return 1 else |e| return if (e == error.Timeout) 0 else 2;
}

fn timedRead(env: *Env) !void {
    try env.registerProgram("timedRead", timesOut);
    const p = try pipes(cloexec);
    const argv = [_:null]?[*:0]const u8{"timedRead"};
    const pid = try fork();
    if (pid == 0) {
        _ = sys(.dup2, p[0], 0, 0, 0);
        _ = sys(.execve, @intFromPtr("timedRead"), @intFromPtr(&argv), 0, 0);
        exitNow(127);
    }
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
}

test "system-call mode: a read of standard input that times out after execve" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timedRead, .{ .iterations = 2, .mode = .syscalls, .shrink = false });
}

fn shellEcho(p: *tardis.Process) !u8 {
    const text = p.argv[p.argv.len - 1];
    _ = sys(.write, 1, @intFromPtr(text.ptr), text.len, 0);
    return text[0];
}

fn oneSystem(text: [*:0]const u8, out: *std.atomic.Value(i32)) void {
    const f = libc.popen(text, "r") orelse return;
    var b: [16]u8 = undefined;
    const got = libc.fgets(&b, 16, f);
    const same = got != null and got.?[0] == text[0];
    const st = libc.pclose(f);
    out.store(if (same) st >> 8 else -1, .seq_cst);
}

fn twoPopens(env: *Env) !void {
    try env.registerProgram("sh", shellEcho);
    var r: [2]std.atomic.Value(i32) = @splat(.init(0));
    var a = try env.io.concurrent(oneSystem, .{ "a", &r[0] });
    var b = try env.io.concurrent(oneSystem, .{ "b", &r[1] });
    a.await(env.io);
    b.await(env.io);
    try testing.expectEqual([2]i32{ 'a', 'b' }, .{ r[0].load(.seq_cst), r[1].load(.seq_cst) });
}

test "system-call mode: two popens at once" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    var o = mode;
    o.shrink = false;
    o.iterations = 3000;
    try tardis.check(gpa, twoPopens, o);
}

fn raisesNested(_: *Env) !void {
    // raise and getpid in child and parent after a nested fork
    try handle(10, 1, 0);
    const pid = libc.fork();
    if (pid == 0) {
        const in = libc.fork();
        if (in == 0) libc._exit(if (libc.raise(10) == 0) 0 else 1);
        var st: i32 = 0;
        if (libc.waitpid(in, &st, 0) != in or st != 0) libc._exit(2);
        try handle(10, 0, 0);
        _ = libc.raise(10);
        libc._exit(3);
    }
    var st: i32 = 0;
    try testing.expectEqual(pid, libc.waitpid(pid, &st, 0));
    try testing.expectEqual(10, st);
    try testing.expectEqual(0, libc.raise(10));
}

test "system-call mode: raise after nested forks" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    try tardis.check(gpa, raisesNested, mode);
}

fn closesMeanwhile(env: *Env) !void {
    const p = try pipes(0);
    var closer = try env.io.concurrent(struct {
        fn c(fd: usize) void {
            _ = sys(.close, fd, 0, 0, 0);
        }
    }.c, .{p[1]});
    const pid = try fork();
    if (pid == 0) {
        const had = sys(.fcntl, p[1], 1, 0, 0) == 0;
        for (0..3) |_| _ = sys(.sched_yield, 0, 0, 0, 0);
        if (had and sys(.write, p[1], @intFromPtr("y"), 1, 0) == errOf(.BADF)) exitNow(4);
        const q = pipes(0) catch exitNow(1);
        if (had) _ = sys(.close, p[1], 0, 0, 0);
        if (sys(.write, q[1], @intFromPtr("x"), 1, 0) != 1) exitNow(2);
        var b: [1]u8 = undefined;
        if (sys(.read, q[0], @intFromPtr(&b), 1, 0) != 1) exitNow(3);
        exitNow(0);
    }
    closer.await(env.io);
    try testing.expectEqual(0, try waitFor(@intCast(pid)));
    _ = sys(.close, p[0], 0, 0, 0);
}

test "system-call mode: fork while another task closes a number" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.iterations = 2000;
    o.shrink = false;
    try tardis.check(gpa, closesMeanwhile, o);
}

fn addsMuchLater(x: *u32) std.Io.Cancelable!void {
    _ = sleepMs(20);
    x.* += 1;
}

fn endsBeforeItsGroup(env: *Env) !void {
    var g: std.Io.Group = .init;
    var n: u32 = 0;
    try g.concurrent(env.io, addsMuchLater, .{&n});
    const c = try fork();
    if (c == 0) {
        for (0..3) |_| g.concurrent(env.io, addsLater, .{&n}) catch exitNow(1);
        exitNow(0);
    }
    try testing.expectEqual(0, try waitFor(@intCast(c)));
    // Still waits for its own.
    try g.await(env.io);
    try testing.expectEqual(1, @as(*volatile u32, &n).*);
}

test "system-call mode: a child that ends leaves its group's tasks no way to its parent's stack" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, endsBeforeItsGroup, .{ .iterations = 20, .mode = .syscalls, .shrink = false });
}
