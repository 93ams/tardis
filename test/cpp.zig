//! A C++ program under simulation (`plan3.md` D9, plan §9.2), and the
//! default suite's test of a program linked with libc.
//!
//! `test/cpp/probe.cpp` is C++ that knows nothing of TARDIS: the standard
//! library's threads, locks, condition variables, clocks, streams, random
//! device and exceptions, over libc++ and libc. Zig compiles it, so this
//! needs no other toolchain and is part of `zig build test` on Linux
//! x86_64 (and skipped elsewhere). System-call mode answers its system
//! calls from the simulation, and its threads are simulated tasks.
//!
//! The clock tests are the ones the rest of the default suite cannot
//! make: libc reads its clocks through the vDSO, with no system call, and
//! a test that links no libc never takes that path (revision 99 found it
//! broken for every program that does).

const std = @import("std");
const tardis = @import("tardis");
const Env = tardis.Env;
const testing = std.testing;

const supported = tardis.syscall_mode_supported;

extern fn cpp_threads() c_int;
extern fn cpp_time() i64;
extern fn cpp_wall_ms() i64;
extern fn cpp_exceptions() c_int;
extern fn cpp_files() c_int;
extern fn cpp_files_kept() c_int;
extern fn cpp_random() u32;

const options: tardis.Options = .{
    .iterations = 50,
    .mode = .syscalls,
    .limits = .{ .fiber_stack_bytes = 1024 * 1024 },
};

/// With `-Dsec` the security layer is in every check, and it keeps its
/// tallies in one process: there are no worker processes to test.
fn noWorkers() bool {
    if (skip()) return true;
    const S = struct {
        var secured: bool = undefined;
        fn body(env: *Env) !void {
            secured = env.sim.sec != null;
        }
    };
    var o = options;
    o.iterations = 1;
    tardis.check(testing.allocator, S.body, o) catch return false;
    return S.secured;
}

fn skip() bool {
    return !supported or !tardis.syscallModeAvailable();
}

fn skipThreads() bool {
    return skip() or !tardis.syscallThreadsAvailable();
}

/// libc's own clock call, before any C++: the virtual clock, to the
/// nanosecond, and a sleep moves it.
fn libcClock(env: *Env) !void {
    var ts: std.c.timespec = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.clock_gettime(.MONOTONIC, &ts));
    try testing.expectEqual(env.nowNs(), @as(u64, @intCast(ts.sec * std.time.ns_per_s + ts.nsec)));
    const req: std.c.timespec = .{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
    _ = std.c.nanosleep(&req, null);
    var later: std.c.timespec = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.clock_gettime(.MONOTONIC, &later));
    try testing.expectEqual(env.nowNs(), @as(u64, @intCast(later.sec * std.time.ns_per_s + later.nsec)));
    try testing.expect(later.sec * std.time.ns_per_s + later.nsec >= ts.sec * std.time.ns_per_s + ts.nsec + 250 * std.time.ns_per_ms);
}

test "libc: a clock read through the vDSO is in virtual time" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, libcClock, .{ .iterations = 20, .mode = .syscalls });
}

threadlocal var shared_lock: std.c.pthread_mutex_t = .{};
threadlocal var shared_count: u32 = 0;

fn countsUnderLock() void {
    for (0..5) |_| {
        _ = std.c.pthread_mutex_lock(&shared_lock);
        const before = shared_count;
        // A system call with the lock held: the other task runs, and
        // waits for the lock.
        const req: std.c.timespec = .{ .sec = 0, .nsec = 1000 };
        _ = std.c.nanosleep(&req, null);
        shared_count = before + 1;
        _ = std.c.pthread_mutex_unlock(&shared_lock);
    }
}

/// Two tasks, which are fibers on one real thread, and one libc mutex.
/// glibc's unlock wakes nobody while the process has only ever had one
/// thread, so the task that waited was never woken and the run was a
/// deadlock (found with SQLite on glibc, revision 110). A run in this
/// mode now starts one real thread first, and this test fails without it.
fn twoTasksOneLock(env: *Env) !void {
    // A run that failed may have left it held.
    shared_lock = .{};
    shared_count = 0;
    var other = try env.io.concurrent(countsUnderLock, .{});
    countsUnderLock();
    other.await(env.io);
    try testing.expectEqual(@as(u32, 10), shared_count);
}

test "libc: two tasks that meet at a pthread mutex both get it" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, twoTasksOneLock, options);
}

fn threads(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(c_int, 0), cpp_threads());
}

test "c++: four threads, a mutex and a condition variable" {
    if (skipThreads()) return error.SkipZigTest;
    try tardis.check(testing.allocator, threads, options);
}

fn time(env: *Env) !void {
    const before = env.nowNs();
    const wall_before = cpp_wall_ms();
    const ms = cpp_time();
    // An hour's sleep and a wait of 250 ms that times out, on the steady
    // clock, and the simulation's clock moved as far.
    try testing.expect(ms >= 3600 * 1000 + 250);
    try testing.expect(ms < 3601 * 1000);
    const passed_ms: i64 = @intCast((env.nowNs() - before) / std.time.ns_per_ms);
    try testing.expect(passed_ms >= ms and passed_ms <= ms + 1);
    // The wall clock moved with it (a node's clock may drift a little).
    const wall = cpp_wall_ms() - wall_before;
    try testing.expect(wall >= 3590 * 1000 and wall <= 3611 * 1000);
}

test "c++: sleep_for and wait_for pass in virtual time, on both clocks" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, time, options);
}

fn exceptions(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(c_int, 0), cpp_exceptions());
}

test "c++: exceptions unwind on a simulated thread's stack and on the body's" {
    if (skipThreads()) return error.SkipZigTest;
    try tardis.check(testing.allocator, exceptions, options);
}

fn files(env: *Env) !void {
    try testing.expectEqual(@as(c_int, 0), cpp_files());
    try env.crashAndReboot(.power_loss);
    // Written, synced, renamed, and the directory synced: it is kept.
    try testing.expectEqual(@as(c_int, 0), cpp_files_kept());
}

test "c++: streams land in the simulated filesystem, and a synced file meets a power loss" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.personas = &.{ .linux_ext4, .linux_xfs, .posix_strict };
    try tardis.check(testing.allocator, files, o);
}

threadlocal var drawn: u32 = 0;

fn random(env: *Env) !void {
    _ = env;
    drawn = cpp_random();
}

extern fn cpp_processors() c_int;

fn processors(env: *Env) !void {
    _ = env;
    // One processor, asked three ways.
    try testing.expectEqual(@as(c_int, 10101), cpp_processors());
}

test "c++: the processor count is one, on every machine" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, processors, options);
}

fn sixProcessors(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(c_int, 60606), cpp_processors());
}

test "c++: the processor count is the one the test asks for" {
    if (skip()) return error.SkipZigTest;
    var six = options;
    six.processors = 6;
    try tardis.check(testing.allocator, sixProcessors, six);
}

test "c++: std::random_device follows the seed" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, random, .{ .iterations = 1, .seed = 1, .mode = .syscalls });
    const first = drawn;
    try tardis.check(testing.allocator, random, .{ .iterations = 1, .seed = 1, .mode = .syscalls });
    try testing.expectEqual(first, drawn);
    try tardis.check(testing.allocator, random, .{ .iterations = 1, .seed = 2, .mode = .syscalls });
    try testing.expect(first != drawn);
}

// --- campaigns on several processes (revision 225) --------------------------

/// What a library that one process has one of keeps between runs, and a file
/// of the simulation: two threads at once would mix them up.
fn oneOfEach(env: *Env) !void {
    const path = "kept";
    const f = std.c.fopen(path, "w") orelse return error.NoFile;
    var p: [4]?*anyopaque = @splat(null);
    defer for (p) |x| std.c.free(x);
    for (&p, 0..) |*x, i| {
        x.* = std.c.malloc(64 + i) orelse return error.OutOfMemory;
        const text: [*]u8 = @ptrCast(x.*.?);
        @memset(text[0..64], 'a' + @as(u8, @intCast(i)));
        try testing.expectEqual(64, std.c.fwrite(text, 1, 64, f));
        const req: std.c.timespec = .{ .sec = 0, .nsec = 1000 };
        _ = std.c.nanosleep(&req, null);
    }
    try testing.expectEqual(0, std.c.fclose(f));
    const n = try env.fuzz(u32) % 97;
    env.sometimes("an odd draw", n % 2 == 1);
    env.sometimes("a rare draw", n == 13);
    try env.always("not five", n != 5);
}

test "processes: the same failure and the same shrunk run for any number of workers" {
    if (skip()) return error.SkipZigTest;
    var first: tardis.ShrinkReport = .{};
    for ([_]u32{ 1, 2, 3, 7 }, 0..) |workers, i| {
        var report: tardis.ShrinkReport = .{};
        var o = options;
        o.iterations = 1000;
        o.workers = workers;
        o.report = false;
        o.shrink_report = &report;
        try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, oneOfEach, o));
        if (i == 0) first = report else try testing.expectEqualStrings(first.token(), report.token());
    }
}

test "processes: every failure is logged, the same for any number of workers" {
    if (skip()) return error.SkipZigTest;
    var logs: [3]tardis.FailureLog = @splat(.{});
    for (&logs, [_]u32{ 1, 2, 5 }) |*log, workers| {
        var o = options;
        o.iterations = 1000;
        o.workers = workers;
        o.report = false;
        o.keep_going = log;
        o.personas = &.{ .linux_ext4, .linux_xfs };
        try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, oneOfEach, o));
    }
    try testing.expect(logs[0].len > 5);
    for (logs[1..]) |*log| {
        try testing.expectEqual(logs[0].len, log.len);
        try testing.expectEqual(logs[0].dropped, log.dropped);
        for (logs[0].entries[0..log.len], log.entries[0..log.len]) |*a, *b| {
            try testing.expectEqual(a.iteration, b.iteration);
            try testing.expectEqualStrings(a.token(), b.token());
        }
    }
}

/// True in one run only, so in one worker.
fn seldom(env: *Env) !void {
    env.sometimes("once", env.iteration == once);
    _ = std.c.getpid();
}
var once: u32 = 0;

test "processes: what is sometimes true is counted over all of them" {
    if (skip()) return error.SkipZigTest;
    for ([_]u32{ 1, 4 }) |workers| {
        var o = options;
        o.iterations = 400;
        o.workers = workers;
        o.report = false;
        for ([_]@TypeOf(options.explore){ .random, .guided }) |explore| {
            o.explore = explore;
            once = 400;
            try testing.expectError(error.SometimesNeverTrue, tardis.check(testing.allocator, seldom, o));
            // Whichever worker has it.
            for (0..12) |i| {
                once = @intCast(i * 33);
                try tardis.check(testing.allocator, seldom, o);
            }
        }
    }
}

/// Three steps, each reached by one draw in 16.
fn threeSteps(env: *Env) !void {
    for ([_]u8{ 3, 9, 14 }, 0..) |want, i| {
        if (try env.fuzz(u8) % 16 != want) return;
        env.cover("step", i);
        _ = std.c.getpid();
        const f = std.c.fopen("step", "a") orelse return error.NoFile;
        try testing.expectEqual(1, std.c.fwrite("x", 1, 1, f));
        _ = std.c.fclose(f);
    }
    return error.AllThree;
}

test "processes: a guided campaign finds the same failure with any number of workers" {
    if (skip()) return error.SkipZigTest;
    var first: tardis.ShrinkReport = .{};
    var guided: [3]tardis.ExploreReport = @splat(.{});
    for ([_]u32{ 2, 3, 6 }, &guided, 0..) |workers, *explored, i| {
        var report: tardis.ShrinkReport = .{};
        var o = options;
        o.explore = .guided;
        o.iterations = 20_000;
        o.workers = workers;
        o.report = false;
        o.shrink_report = &report;
        o.explore_report = explored;
        try testing.expectError(error.AllThree, tardis.check(testing.allocator, threeSteps, o));
        if (i == 0) first = report else try testing.expectEqualStrings(first.token(), report.token());
        try testing.expectEqual(guided[0], explored.*);
    }
}

/// The library's own fault, at one draw in 60.
fn breaks(env: *Env) !void {
    if (try env.fuzz(u32) % 60 != 7) return;
    if (tells) return error.WouldBreak;
    const p: *volatile u8 = @ptrFromInt(8);
    p.* = 1;
}
var tells = true;

test "processes: a run that takes its process down is the one a single worker dies of" {
    try dies(.random);
}

test "processes: a guided campaign ends when a run takes a process down" {
    told = @splat(0);
    // The same run each time, whichever worker dies first.
    for (0..6) |_| try dies(.guided);
}
var told: [32]u8 = @splat(0);

fn dies(explore: @TypeOf(options.explore)) !void {
    if (skip()) return error.SkipZigTest;
    // Which one it is.
    var log: tardis.FailureLog = .{};
    var o = options;
    o.iterations = 1000;
    o.report = false;
    o.keep_going = &log;
    tells = true;
    try testing.expectError(error.WouldBreak, tardis.check(testing.allocator, breaks, o));
    o.keep_going = null;
    o.report = true;
    o.workers = 4;
    o.explore = explore;
    var fds: [2]c_int = undefined;
    try testing.expectEqual(0, std.c.pipe(&fds));
    const pid = std.c.fork();
    if (pid == 0) {
        _ = std.c.dup2(fds[1], 2);
        tells = false;
        tardis.check(std.heap.c_allocator, breaks, o) catch {};
        std.c._exit(3);
    }
    _ = std.c.close(fds[1]);
    var buf: [32 * 1024]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const got = std.c.read(fds[0], buf[n..].ptr, buf.len - n);
        if (got <= 0) break;
        n += @intCast(got);
    }
    _ = std.c.close(fds[0]);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    // By the signal, not by returning.
    try testing.expect(status & 0x7f != 0);
    // The last word is this process's, on the run it ends with: the lowest.
    // Which run a guided campaign makes of an iteration is its own.
    const last = std.mem.lastIndexOf(u8, buf[0..n], "tardis: replay with") orelse return error.NoReport;
    var seed: [32]u8 = undefined;
    const want = try std.fmt.bufPrint(&seed, "0x{x:0>16}", .{log.entries[0].seed});
    if (explore == .guided) {
        const at = std.mem.indexOfPos(u8, buf[0..n], last, "0x") orelse return error.NoSeed;
        if (told[0] == 0) @memcpy(told[0..18], buf[at..][0..18]);
        return testing.expectEqualStrings(told[0..18], buf[at..][0..18]);
    }
    testing.expect(std.mem.indexOfPos(u8, buf[0..n], last, want) != null) catch |err| {
        std.debug.print("{s}\n", .{buf[0..n]});
        return err;
    };
}

/// Iteration 40 goes wrong after three milliseconds of the host's time, and
/// each later one after ten: those that began before it was known end after
/// it, and are not to be the ones told of.
fn laterOnesLast(env: *Env) !void {
    if (env.iteration < 40) return;
    ran_last = env.seed;
    const spins: u32 = if (env.iteration == 40) 3 else 10;
    // The run's own clock stands still while it computes.
    var x: u64 = 1;
    for (0..spins * 200_000) |i| x = std.hash.int(x +% i);
    std.mem.doNotOptimizeAway(x);
    if (!ends) return error.Later;
    const p: *volatile u8 = @ptrFromInt(8);
    p.* = 1;
}
var ends = false;
var goes_on = false;
var ran_last: u64 = 0;

fn seedOf40() [16]u8 {
    var buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{x:0>16}", .{tardis.runSeed(tardis.default_campaign_seed, 40, 0)}) catch unreachable;
    return buf;
}

test "processes: the least of the runs that fail at about the same time" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.workers = 8;
    o.iterations = 400;
    o.determinism_check_every = 0;
    ends = false;
    for (0..5) |_| {
        o.report = false;
        try testing.expectError(error.Later, tardis.check(testing.allocator, laterOnesLast, o));
        // The one run again in this process.
        try testing.expectEqual(tardis.runSeed(tardis.default_campaign_seed, 40, 0), ran_last);
    }
}

test "processes: the least of the runs that end their workers, also when every failure is logged" {
    if (skip()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |log| for (0..5) |_| {
        goes_on = log;
        var buf: [32 * 1024]u8 = undefined;
        var status: c_int = 0;
        const text = try printedBy(struct {
            fn campaign() void {
                ends = true;
                var all: tardis.FailureLog = .{};
                var o = options;
                o.workers = 8;
                o.iterations = 400;
                o.determinism_check_every = 0;
                if (goes_on) o.keep_going = &all;
                tardis.check(std.heap.c_allocator, laterOnesLast, o) catch {};
                std.c._exit(3);
            }
        }.campaign, 2, &buf, &status);
        // By the signal, on the run with the least number.
        try testing.expect(status & 0x7f != 0);
        const last = std.mem.lastIndexOf(u8, text, "tardis: replay with") orelse return error.NoReport;
        testing.expect(std.mem.indexOfPos(u8, text, last, &seedOf40()) != null) catch |err| {
            std.debug.print("{s}\n", .{text});
            return err;
        };
    };
}

/// The bytes that `campaign` makes a child of this process print, on `fd`.
fn printedBy(comptime campaign: fn () void, fd: c_int, buf: []u8, status: *c_int) ![]u8 {
    var fds: [2]c_int = undefined;
    try testing.expectEqual(0, std.c.pipe(&fds));
    const pid = std.c.fork();
    if (pid == 0) {
        _ = std.c.dup2(fds[1], fd);
        _ = std.c.close(fds[0]);
        campaign();
        exit(0);
    }
    _ = std.c.close(fds[1]);
    defer _ = std.c.close(fds[0]);
    var n: usize = 0;
    while (n < buf.len) {
        const got = std.c.read(fds[0], buf[n..].ptr, buf.len - n);
        if (got <= 0) break;
        n += @intCast(got);
    }
    _ = std.c.waitpid(pid, status, 0);
    return buf[0..n];
}

extern "c" fn exit(c_int) noreturn;
extern "c" fn printf([*:0]const u8, ...) c_int;

fn prints(env: *Env) !void {
    _ = env;
    _ = printf("line\n");
}

test "processes: what C code prints comes out once" {
    if (skip()) return error.SkipZigTest;
    for ([_]@TypeOf(options.explore){ .random, .guided }) |explore| {
        how = explore;
        var buf: [4096]u8 = undefined;
        var status: c_int = 0;
        const text = try printedBy(struct {
            fn campaign() void {
                // musl writes a program's first line at once.
                _ = printf("first\n");
                _ = printf("[before]\n");
                var o = options;
                o.iterations = 40;
                o.determinism_check_every = 0;
                o.workers = 4;
                o.explore = how;
                tardis.check(std.heap.c_allocator, prints, o) catch exit(9);
            }
        }.campaign, 1, &buf, &status);
        try testing.expectEqual(0, status);
        try testing.expectEqual(1, std.mem.count(u8, text, "[before]"));
        try testing.expectEqual(40, std.mem.count(u8, text, "line\n"));
    }
}
var how: @TypeOf(options.explore) = .random;

/// Ends the process the first time only: not the run's doing.
fn diesOnce(env: *Env) !void {
    if (env.iteration != 70 or shared_flag.swap(true, .acq_rel)) return;
    const p: *volatile u8 = @ptrFromInt(8);
    p.* = 1;
}
/// In memory that the workers share.
var shared_flag: *std.atomic.Value(bool) = undefined;

test "processes: a worker that ends for once is told of, and the others stop" {
    if (noWorkers()) return error.SkipZigTest;
    for ([_]bool{ false, true }) |ignored| for ([_]@TypeOf(options.explore){ .random, .guided }) |explore| {
        how = explore;
        ignore = ignored;
        var buf: [32 * 1024]u8 = undefined;
        var status: c_int = 0;
        const text = try printedBy(struct {
            fn campaign() void {
                if (ignore) _ = signal(17, 1);
                const page = std.posix.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0) catch exit(9);
                shared_flag = @ptrCast(page.ptr);
                var o = options;
                // Hours of it.
                o.iterations = std.math.maxInt(u32);
                o.workers = 4;
                o.explore = how;
                tardis.check(std.heap.c_allocator, diesOnce, o) catch |err| exit(if (err == error.NonDeterministic) 7 else 8);
            }
        }.campaign, 2, &buf, &status);
        errdefer std.debug.print("{s}\n", .{text});
        try testing.expectEqual(7 << 8, status);
        try testing.expect(std.mem.indexOf(u8, text, if (ignored) "tardis: a worker process exited" else "tardis: a worker process was ended by signal") != null);
        try testing.expect(std.mem.indexOf(u8, text, " in iteration 70, which now runs") != null);
    };
}
var ignore = false;
extern "c" fn signal(c_int, usize) usize;

test "processes: a process with another thread is not forked" {
    if (skip()) return error.SkipZigTest;
    var stop: std.atomic.Value(bool) = .init(false);
    const other = try std.Thread.spawn(.{}, struct {
        fn run(end: *std.atomic.Value(bool)) void {
            while (!end.load(.acquire)) std.Thread.yield() catch {};
        }
    }.run, .{&stop});
    defer other.join();
    defer stop.store(true, .release);
    ran = 0;
    var o = options;
    o.iterations = 50;
    o.determinism_check_every = 0;
    o.workers = 4;
    o.report = false;
    try tardis.check(testing.allocator, countsHere, o);
    try testing.expectEqual(50, ran);
}

test "processes: a resumed campaign keeps to this process" {
    if (noWorkers()) return error.SkipZigTest;
    ran = 0;
    var o = options;
    o.iterations = 50;
    o.determinism_check_every = 0;
    o.workers = 4;
    try tardis.check(testing.allocator, countsHere, o);
    try testing.expectEqual(0, ran);
    o.resume_campaign = true;
    try tardis.check(testing.allocator, countsHere, o);
    try testing.expectEqual(50, ran);
}

fn countsHere(env: *Env) !void {
    _ = env;
    ran += 1;
}
var ran: u32 = 0;

fn nothing(env: *Env) !void {
    _ = env;
}

test "processes: no worker outlives a campaign that is killed" {
    if (noWorkers()) return error.SkipZigTest;
    for ([_]@TypeOf(options.explore){ .random, .guided }) |explore| {
        var o = options;
        o.iterations = std.math.maxInt(u32);
        o.workers = 3;
        o.explore = explore;
        // Held open by the campaign and every worker of it.
        var alive: [2]c_int = undefined;
        try testing.expectEqual(0, std.c.pipe(&alive));
        const pid = std.c.fork();
        if (pid == 0) {
            _ = std.c.close(alive[0]);
            _ = std.c.write(alive[1], "x", 1);
            tardis.check(std.heap.c_allocator, nothing, o) catch {};
            std.c._exit(0);
        }
        _ = std.c.close(alive[1]);
        defer _ = std.c.close(alive[0]);
        var one: [1]u8 = undefined;
        try testing.expectEqual(1, std.c.read(alive[0], &one, 1));
        // Its workers are there.
        var path: [64]u8 = undefined;
        const children = try std.fmt.bufPrintSentinel(&path, "/proc/{d}/task/{d}/children", .{ pid, pid }, 0);
        const want: usize = 3;
        var seen: usize = 0;
        for (0..2000) |_| {
            const f = std.c.fopen(children.ptr, "r") orelse break;
            var text: [256]u8 = undefined;
            const n = std.c.fread(&text, 1, text.len, f);
            _ = std.c.fclose(f);
            seen = std.mem.countScalar(u8, text[0..n], ' ');
            if (seen == want) break;
            const ms: std.c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&ms, null);
        }
        _ = std.c.kill(pid, .KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        try testing.expectEqual(want, seen);
        var fds = [_]std.c.pollfd{.{ .fd = alive[0], .events = std.c.POLL.IN, .revents = 0 }};
        try testing.expectEqual(1, std.c.poll(&fds, 1, 10_000));
        try testing.expectEqual(0, std.c.read(alive[0], &one, 1));
    }
}
