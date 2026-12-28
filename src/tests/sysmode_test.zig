//! System-call mode (plan §9.2, `plan3.md` D9): `Options.mode = .syscalls`
//! answers the code's own system calls from the simulation.

const std = @import("std");
const builtin = @import("builtin");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const Io = std.Io;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;

const supported = tardis.syscall_mode_supported;

test "system-call mode: unsupported targets say so" {
    if (supported) return error.SkipZigTest;
    const S = struct {
        fn body(_: *Env) !void {}
    };
    try testing.expectError(error.SyscallModeUnsupported, tardis.check(gpa, S.body, .{ .iterations = 1, .mode = .syscalls }));
}

// --- raw calls ---------------------------------------------------------------

const cwd: usize = @bitCast(@as(isize, -100));

const o_rdonly = 0;
const o_wronly = 0o1;
const o_rdwr = 0o2;
const o_creat = 0o100;
const o_excl = 0o200;
const o_trunc = 0o1000;
const o_append = 0o2000;
const o_directory = 0o200000;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, d));
}

fn errOf(e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

fn openAt(dir: usize, path: [*:0]const u8, flags: usize) isize {
    return sys(.openat, dir, @intFromPtr(path), flags, 0o644);
}

fn open(path: [*:0]const u8, flags: usize) !usize {
    const rc = openAt(cwd, path, flags);
    if (rc < 0) return error.OpenFailed;
    return @intCast(rc);
}

fn close(fd: usize) void {
    _ = sys(.close, fd, 0, 0, 0);
}

fn writeAll(fd: usize, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = sys(.write, fd, @intFromPtr(bytes.ptr) + done, bytes.len - done, 0);
        if (rc <= 0) return error.WriteFailed;
        done += @intCast(rc);
    }
}

fn readAll(fd: usize, buf: []u8) !void {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = sys(.read, fd, @intFromPtr(buf.ptr) + done, buf.len - done, 0);
        if (rc <= 0) return error.ReadFailed;
        done += @intCast(rc);
    }
}

fn fsync(fd: usize) !void {
    if (sys(.fsync, fd, 0, 0, 0) != 0) return error.SyncFailed;
}

// --- a crash keeps and loses the same bytes either way -------------------------

const Way = enum { calls, io };

/// What the files held after the crash, for the test to compare.
const After = struct {
    kept: [16]u8 = @splat(0),
    kept_len: usize = 0,
    loose: [16]u8 = @splat(0),
    loose_len: usize = 0,
    loose_exists: bool = false,
};
threadlocal var after: After = .{};

/// "kept" is written and made durable, with its directory entry. "loose"
/// is written and never synced. Then the power goes.
fn durableAndLoose(env: *Env, comptime way: Way) !void {
    const io = env.io;
    switch (way) {
        .calls => {
            const fd = try open("kept", o_creat | o_wronly | o_trunc);
            try writeAll(fd, "durable!");
            try fsync(fd);
            close(fd);
            const dir = try open(".", o_rdonly);
            try fsync(dir);
            close(dir);
            const loose = try open("loose", o_creat | o_wronly | o_trunc);
            try writeAll(loose, "unsynced");
            close(loose);
        },
        .io => {
            const f = try env.dir.createFile(io, "kept", .{});
            try streamAll(io, f, "durable!");
            try f.sync(io);
            f.close(io);
            const dir = try env.dir.openFile(io, ".", .{});
            try dir.sync(io);
            dir.close(io);
            const loose = try env.dir.createFile(io, "loose", .{});
            try streamAll(io, loose, "unsynced");
            loose.close(io);
        },
    }
    try env.crashAndReboot(.power_loss);

    after = .{};
    const kept = try env.dir.readFile(io, "kept", &after.kept);
    after.kept_len = kept.len;
    try env.always("a file synced by system call survives a power loss", std.mem.eql(u8, kept, "durable!"));
    if (env.dir.readFile(io, "loose", &after.loose)) |loose| {
        after.loose_exists = true;
        after.loose_len = loose.len;
    } else |err| if (err != error.FileNotFound) return err;
    env.sometimes("an unsynced file written by system call is lost", !after.loose_exists);
    env.sometimes("an unsynced file written by system call survives whole", after.loose_exists and after.loose_len == 8);
}

fn streamAll(io: Io, f: Io.File, bytes: []const u8) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const one: [1][]const u8 = .{bytes[done..]};
        done += try f.writeStreaming(io, &.{}, &one, 1);
    }
}

fn byCalls(env: *Env) !void {
    return durableAndLoose(env, .calls);
}

fn byIo(env: *Env) !void {
    return durableAndLoose(env, .io);
}

test "system-call mode: raw file calls land in the simulated filesystem and meet a crash as env.dir writes do" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const personas: []const tardis.Persona = &.{ .linux_ext4, .linux_xfs, .posix_strict };
    // In a campaign: the synced file always survives, the unsynced one is
    // sometimes lost and sometimes kept.
    try tardis.check(gpa, byCalls, .{ .iterations = 300, .mode = .syscalls, .personas = personas });
    // Seed by seed, the same program through `env.dir`: the same events
    // (one trace hash) and the same bytes after the crash.
    for (personas) |persona| {
        var seed: u64 = 1;
        while (seed <= 200) : (seed += 1) {
            const options: tardis.Options = .{ .mode = .syscalls };
            const calls_hash = try tardis.traceHash(gpa, byCalls, seed, persona, options);
            const calls_after = after;
            const io_hash = try tardis.traceHash(gpa, byIo, seed, persona, options);
            try testing.expectEqual(io_hash, calls_hash);
            try testing.expectEqualDeep(after, calls_after);
        }
    }
}

// --- the answers ---------------------------------------------------------------

fn answers(env: *Env) !void {
    _ = env;
    // Errors come back as the kernel's numbers.
    try testing.expectEqual(errOf(.NOENT), openAt(cwd, "missing", o_rdonly));
    try testing.expectEqual(errOf(.NOENT), openAt(cwd, "no/such/dir", o_creat | o_wronly));
    const fd = try open("f", o_creat | o_rdwr | o_excl);
    try testing.expectEqual(@as(usize, 3), fd); // the lowest free number (revision 156)
    try testing.expectEqual(errOf(.EXIST), openAt(cwd, "f", o_creat | o_rdwr | o_excl));
    try testing.expectEqual(errOf(.NOTDIR), openAt(cwd, "f/x", o_rdonly));
    try testing.expectEqual(errOf(.NOTDIR), openAt(cwd, "f", o_rdonly | o_directory));

    // Positioned and streaming transfers, the position, the length.
    try writeAll(fd, "0123456789");
    try testing.expectEqual(@as(isize, 10), sys(.lseek, fd, 0, 1, 0));
    var buf: [32]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.read, fd, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(@as(isize, 3), sys(.lseek, fd, 3, 0, 0));
    try readAll(fd, buf[0..7]);
    try testing.expectEqualStrings("3456789", buf[0..7]);
    try testing.expect(sys(.pwrite64, fd, @intFromPtr("AB"), 2, 20) > 0);
    try testing.expectEqual(@as(isize, 0), sys(.ftruncate, fd, 21, 0, 0));
    try testing.expectEqual(@as(isize, 21), sys(.lseek, fd, 0, 2, 0));
    try testing.expect(sys(.pread64, fd, @intFromPtr(&buf), 1, 20) == 1);
    try testing.expectEqual(@as(u8, 'A'), buf[0]);
    try testing.expect(sys(.pread64, fd, @intFromPtr(&buf), 1, 15) == 1);
    try testing.expectEqual(@as(u8, 0), buf[0]); // a hole reads as zeros

    // stat, by descriptor and by name.
    var st: [18]u64 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.fstat, fd, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u64, 21), st[6]); // st_size
    try testing.expectEqual(@as(u64, 0o100644), st[3] & 0xffff_ffff); // st_mode
    try testing.expectEqual(@as(isize, 0), sys(.newfstatat, cwd, @intFromPtr("f"), @intFromPtr(&st), 0));
    try testing.expectEqual(@as(u64, 21), st[6]);
    try testing.expectEqual(errOf(.NOENT), sys(.newfstatat, cwd, @intFromPtr("g"), @intFromPtr(&st), 0));

    // A closed descriptor is closed.
    try testing.expectEqual(@as(isize, 0), sys(.close, fd, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.close, fd, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, fd, @intFromPtr("x"), 1, 0));

    // O_APPEND writes at the end wherever the position is.
    const a = try open("f", o_wronly | o_append);
    try testing.expectEqual(@as(isize, 0), sys(.lseek, a, 0, 0, 0));
    try writeAll(a, "Z");
    try testing.expectEqual(@as(isize, 0), sys(.fstat, a, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u64, 22), st[6]);
    close(a);

    // Directories: make, list, rename into, remove.
    try testing.expectEqual(@as(isize, 0), sys(.mkdirat, cwd, @intFromPtr("d"), 0o755, 0));
    try testing.expectEqual(errOf(.EXIST), sys(.mkdirat, cwd, @intFromPtr("d"), 0o755, 0));
    try testing.expectEqual(@as(isize, 0), sys(.renameat, cwd, @intFromPtr("f"), cwd, @intFromPtr("d/g")));
    try testing.expectEqual(errOf(.NOTEMPTY), sys(.unlinkat, cwd, @intFromPtr("d"), 0x200, 0));
    try testing.expectEqual(errOf(.ISDIR), sys(.unlinkat, cwd, @intFromPtr("d"), 0, 0));
    const d = try open("d", o_rdonly | o_directory);
    try testing.expectEqual(errOf(.ISDIR), sys(.read, d, @intFromPtr(&buf), 1, 0));
    var names: [8][8]u8 = undefined;
    var name_lens: [8]usize = undefined;
    var names_len: usize = 0;
    var ents: [256]u8 align(8) = undefined;
    while (true) {
        const rc = sys(.getdents64, d, @intFromPtr(&ents), ents.len, 0);
        try testing.expect(rc >= 0);
        if (rc == 0) break;
        var at: usize = 0;
        while (at < rc) {
            const reclen = std.mem.readInt(u16, ents[at + 16 ..][0..2], .little);
            const name = std.mem.sliceTo(ents[at + 19 .. at + reclen], 0);
            @memcpy(names[names_len][0..name.len], name);
            name_lens[names_len] = name.len;
            names_len += 1;
            at += reclen;
        }
    }
    try testing.expectEqual(@as(usize, 3), names_len);
    try testing.expectEqualStrings(".", names[0][0..name_lens[0]]);
    try testing.expectEqualStrings("..", names[1][0..name_lens[1]]);
    try testing.expectEqualStrings("g", names[2][0..name_lens[2]]);
    // Relative to the directory's descriptor.
    try testing.expectEqual(@as(isize, 0), sys(.unlinkat, d, @intFromPtr("g"), 0, 0));
    close(d);
    try testing.expectEqual(@as(isize, 0), sys(.unlinkat, cwd, @intFromPtr("d"), 0x200, 0));
}

test "system-call mode: errors, positions, stat and directory listing answer as the kernel does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, answers, .{
        .iterations = 50,
        .mode = .syscalls,
        .personas = &.{.linux_ext4},
        .faults = .{ .short_io_ppm = 0 },
    });
}

// --- descriptors and env.dir are one filesystem ----------------------------------

fn oneWorld(env: *Env) !void {
    const io = env.io;
    try env.dir.writeFile(io, .{ .sub_path = "from_io", .data = "hello" });
    const fd = try open("from_io", o_rdonly);
    var buf: [8]u8 = undefined;
    try readAll(fd, buf[0..5]);
    try testing.expectEqualStrings("hello", buf[0..5]);
    // A crash closes every descriptor: this one is from before it.
    try env.crashAndReboot(.process_crash);
    try testing.expectEqual(errOf(.BADF), sys(.read, fd, @intFromPtr(&buf), 1, 0));
    try testing.expectEqual(errOf(.BADF), sys(.close, fd, 0, 0, 0));
}

test "system-call mode: a descriptor reads what env.dir wrote, and does not outlive a crash" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, oneWorld, .{ .iterations = 50, .mode = .syscalls });
}

// --- time, sleeping, randomness ------------------------------------------------

const Timespec = extern struct { sec: i64, nsec: i64 };

fn monotonicNs() !u64 {
    var ts: Timespec = undefined;
    // The system call itself: `std.os.linux.clock_gettime` goes through
    // the vDSO, which is not trapped.
    if (sys(.clock_gettime, 1, @intFromPtr(&ts), 0, 0) != 0) return error.ClockFailed;
    return @intCast(ts.sec * std.time.ns_per_s + ts.nsec);
}

threadlocal var sleeper_woke_at: [2]u64 = @splat(0);

fn sleeper(index: usize, ms: i64) void {
    const req: Timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    sleeper_woke_at[index] = monotonicNs() catch 0;
}

fn clocks(env: *Env) !void {
    const io = env.io;
    const t0 = try monotonicNs();
    try testing.expectEqual(env.nowNs(), t0);

    // Two tasks asleep in the handler at once, and this one too: each
    // wakes at its own virtual time.
    sleeper_woke_at = @splat(0);
    var a = try io.concurrent(sleeper, .{ 0, 30 });
    var b = try io.concurrent(sleeper, .{ 1, 10 });
    const req: Timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    try testing.expectEqual(@as(isize, 0), sys(.nanosleep, @intFromPtr(&req), 0, 0, 0));
    const t1 = try monotonicNs();
    try testing.expect(t1 - t0 >= 20 * std.time.ns_per_ms);
    try testing.expect(t1 - t0 < 30 * std.time.ns_per_ms);
    a.await(io);
    b.await(io);
    try testing.expect(sleeper_woke_at[1] - t0 >= 10 * std.time.ns_per_ms);
    try testing.expect(sleeper_woke_at[1] < t1);
    try testing.expect(sleeper_woke_at[0] - t0 >= 30 * std.time.ns_per_ms);

    // An absolute deadline on the same clock.
    const t2 = try monotonicNs();
    const until = t2 + 5 * std.time.ns_per_ms;
    const abs: Timespec = .{ .sec = @intCast(until / std.time.ns_per_s), .nsec = @intCast(until % std.time.ns_per_s) };
    try testing.expectEqual(@as(isize, 0), sys(.clock_nanosleep, 1, 1, @intFromPtr(&abs), 0));
    try testing.expect(try monotonicNs() >= until);

    // The wall clock is the simulation's, not the host's.
    var real: Timespec = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.clock_gettime, 0, @intFromPtr(&real), 0, 0));
    try testing.expect(real.sec >= 1_700_000_000 and real.sec < 1_700_000_100);
}

test "system-call mode: clock reads and sleeps are in virtual time, and a sleeping task lets others run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const t0 = std.Io.Clock.awake.now(testing.io).nanoseconds;
    try tardis.check(gpa, clocks, .{ .iterations = 100, .mode = .syscalls });
    // A hundred runs of 35 ms of sleep took no such time.
    const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(testing.io).nanoseconds - t0, std.time.ns_per_ms);
    try testing.expect(elapsed_ms < 3000);
}

threadlocal var vdso_seen: [3]i64 = @splat(0);

fn vdsoClocks(env: *Env) !void {
    // Through the vDSO, as libc and `std.os.linux` read clocks: no system
    // call is made, so only the vDSO trap can answer it.
    var ts: linux.timespec = undefined;
    try testing.expectEqual(@as(usize, 0), linux.clock_gettime(.MONOTONIC, &ts));
    try testing.expectEqual(env.nowNs(), @as(u64, @intCast(ts.sec * std.time.ns_per_s + ts.nsec)));
    const req: Timespec = .{ .sec = 0, .nsec = 3 * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    var later: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &later);
    const slept = (later.sec - ts.sec) * std.time.ns_per_s + (later.nsec - ts.nsec);
    try testing.expect(slept >= 3 * std.time.ns_per_ms);
    var real: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &real);
    try testing.expect(real.sec >= 1_700_000_000 and real.sec < 1_700_000_100);
    vdso_seen = .{ ts.sec, ts.nsec, slept };
}

test "system-call mode: clock reads through the vDSO are in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, vdsoClocks, .{ .iterations = 20, .mode = .syscalls });
    // After the run the vDSO is the host's again.
    var ts: linux.timespec = undefined;
    try testing.expectEqual(@as(usize, 0), linux.clock_gettime(.REALTIME, &ts));
    try testing.expect(ts.sec > 1_700_000_100);
}

fn sleepsLong() void {
    const req: Timespec = .{ .sec = 10, .nsec = 0 };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
}

fn dropsASleeper(env: *Env) !void {
    var sleeper_task = try env.io.concurrent(sleepsLong, .{});
    _ = &sleeper_task;
    // Let it reach its sleep, inside the emulated call.
    const req: Timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    try env.crashAndReboot(.power_loss);
}

test "system-call mode: a task dropped inside a system call is noted, for later runs' reports" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, dropsASleeper, .{ .iterations = 1, .mode = .syscalls, .report = false });
    try testing.expect(tardis.droppedInCallSeed() != null);
}

threadlocal var drawn: [16]u8 = @splat(0);

fn randomBytes(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(usize, drawn.len), linux.getrandom(&drawn, drawn.len, 0));
}

/// A lock as a C library builds one (Drepper's three-state mutex): an
/// atomic fast path, and `futex` system calls only when contended.
const CLock = struct {
    state: u32 = 0, // 0 free, 1 held, 2 held with waiters

    fn lock(l: *CLock) void {
        if (@cmpxchgStrong(u32, &l.state, 0, 1, .acquire, .monotonic) == null) return;
        while (@atomicRmw(u32, &l.state, .Xchg, 2, .acquire) != 0) {
            const rc = sys(.futex, @intFromPtr(&l.state), 128, 2, 0); // FUTEX_WAIT_PRIVATE
            if (rc == 0) clock_waits += 1;
        }
    }

    fn unlock(l: *CLock) void {
        if (@atomicRmw(u32, &l.state, .Xchg, 0, .release) == 2)
            _ = sys(.futex, @intFromPtr(&l.state), 129, 1, 0); // FUTEX_WAKE_PRIVATE
    }
};

threadlocal var clock_waits: u32 = 0;
threadlocal var guarded: u32 = 0;
var c_lock: CLock = .{};

/// Holds the lock across emulated file calls, each of which may let the
/// other task run, and checks nobody else got in meanwhile.
fn lockedAppend(name: [*:0]const u8) !void {
    for (0..3) |_| {
        c_lock.lock();
        defer c_lock.unlock();
        const before = guarded;
        const fd = try open(name, o_creat | o_wronly | o_append);
        _ = sys(.write, fd, @intFromPtr("x"), 1, 0);
        _ = sys(.fsync, fd, 0, 0, 0);
        _ = sys(.close, fd, 0, 0, 0);
        try testing.expectEqual(before, guarded);
        guarded = before + 1;
    }
}

fn lockedWorker(name: [*:0]const u8) void {
    lockedAppend(name) catch @panic("lockedAppend");
}

fn twoTasksOneCLock(env: *Env) !void {
    c_lock = .{};
    guarded = 0;
    var other = try env.io.concurrent(lockedWorker, .{"b"});
    try lockedAppend("a");
    other.await(env.io);
    try testing.expectEqual(@as(u32, 6), guarded);
}

var wake_word: u32 = 0;

fn wakeAfter(ms: i64) void {
    const req: Timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    @atomicStore(u32, &wake_word, 1, .release);
    _ = sys(.futex, @intFromPtr(&wake_word), 129, 1, 0); // FUTEX_WAKE_PRIVATE
}

fn timedWait(env: *Env) !void {
    // A timed wait that a wake ends is woken, not timed out.
    wake_word = 0;
    var waker = try env.io.concurrent(wakeAfter, .{1});
    const long: Timespec = .{ .sec = 1, .nsec = 0 };
    while (@atomicLoad(u32, &wake_word, .acquire) == 0) {
        const rc = sys(.futex, @intFromPtr(&wake_word), 128, 0, @intFromPtr(&long));
        try testing.expect(rc == 0 or rc == errOf(.AGAIN));
    }
    waker.await(env.io);

    var word: u32 = 7;
    const t0 = try monotonicNs();
    const rel: Timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    // Nobody wakes it: it times out, in virtual time.
    try testing.expectEqual(errOf(.TIMEDOUT), sys(.futex, @intFromPtr(&word), 128, 7, @intFromPtr(&rel)));
    try testing.expect(try monotonicNs() - t0 >= 5 * std.time.ns_per_ms);
    // A value that already changed: no wait at all.
    try testing.expectEqual(errOf(.AGAIN), sys(.futex, @intFromPtr(&word), 128, 8, 0));
    // A wake with no waiter wakes nobody.
    try testing.expectEqual(@as(isize, 0), sys(.futex, @intFromPtr(&word), 129, 1, 0));
}

test "system-call mode: a C library's lock held across file calls by two tasks waits in the simulation, not on the thread" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    clock_waits = 0;
    // Before revision 76 the second task's wait was a real `futex` wait,
    // and the run hung for good the first time the lock was contended.
    try tardis.check(gpa, twoTasksOneCLock, .{ .iterations = 200, .mode = .syscalls });
    try testing.expect(clock_waits > 0); // it was contended, and the wait was woken
    try tardis.check(gpa, timedWait, .{ .iterations = 5, .mode = .syscalls });
}

test "system-call mode: getrandom follows the seed" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const options: tardis.Options = .{ .mode = .syscalls };
    _ = try tardis.traceHash(gpa, randomBytes, 7, .linux_ext4, options);
    const first = drawn;
    _ = try tardis.traceHash(gpa, randomBytes, 7, .linux_ext4, options);
    try testing.expectEqualSlices(u8, &first, &drawn);
    _ = try tardis.traceHash(gpa, randomBytes, 8, .linux_ext4, options);
    try testing.expect(!std.mem.eql(u8, &first, &drawn));
}

// --- what is not emulated is still stray -----------------------------------------

fn opensSocket(env: *Env) !void {
    _ = env;
    const rc = sys(.socket, 17, 3, 0, 0); // AF_PACKET, SOCK_RAW: not emulated
    if (rc >= 0) _ = linux.close(@intCast(rc));
}

fn readsRealDescriptor(env: *Env) !void {
    _ = env;
    var byte: [1]u8 = undefined;
    // Not a descriptor the simulator issued: the call is not answered.
    _ = sys(.pread64, 1 << 20, @intFromPtr(&byte), 1, 0);
}

fn opensBesideRealDescriptor(env: *Env) !void {
    _ = env;
    // Relative to a directory the simulator did not issue.
    _ = openAt(2, "x", o_rdonly);
}

/// A file is not a terminal: `isatty` (`TCGETS`) and musl's `fopen`
/// (`TIOCGWINSZ`) ask, and until revision 107 the question failed the
/// run, so no C program could write a file through `fopen`.
fn asksWhetherTerminal(env: *Env) !void {
    _ = env;
    const fd = try open("t", o_creat | o_rdwr);
    var buf: [64]u8 = undefined;
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, fd, 0x5401, @intFromPtr(&buf), 0));
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, fd, 0x5413, @intFromPtr(&buf), 0));
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, fd, 0x802C542A, @intFromPtr(&buf), 0));
    close(fd);
    try testing.expectEqual(errOf(.BADF), sys(.ioctl, fd, 0x5401, @intFromPtr(&buf), 0));
    const dir = try open(".", o_rdonly | o_directory);
    defer close(dir);
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, dir, 0x5401, @intFromPtr(&buf), 0));
    const random = try open("/dev/urandom", o_rdonly);
    defer close(random);
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, random, 0x5401, @intFromPtr(&buf), 0));
}

test "system-call mode: a file, a directory and the random device are not terminals" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, asksWhetherTerminal, .{ .iterations = 5, .mode = .syscalls });
}

/// Any other `ioctl` on a file is not emulated.
fn otherIoctlOnFile(env: *Env) !void {
    _ = env;
    const fd = try open("t", o_creat | o_rdwr);
    defer close(fd);
    var n: i32 = 0;
    _ = sys(.ioctl, fd, 0x541B, @intFromPtr(&n), 0); // FIONREAD
}

/// Files a runtime opens to learn about the machine (glibc's allocator
/// and its processor count, Rust's `available_parallelism`): they are
/// answered as missing, and are no strays (revisions 110 and 112).
fn opensLibcProbe(env: *Env) !void {
    _ = env;
    const paths = [_][*:0]const u8{
        "/proc/sys/vm/overcommit_memory",
        "/sys/devices/system/cpu/online",
        "/sys/devices/system/cpu/possible",
        "/proc/stat",
        "/proc/self/cgroup",
    };
    for (paths) |path| try testing.expectEqual(errOf(.NOENT), openAt(cwd, path, o_rdonly));
    // One processor, for the code that goes on to ask the kernel.
    var mask: [16]u8 = @splat(0xff);
    try testing.expectEqual(@as(usize, 8), linux.syscall3(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask)));
    try testing.expectEqual(@as(u8, 1), mask[0]);
    for (mask[1..8]) |byte| try testing.expectEqual(@as(u8, 0), byte);
}

fn affinityMask() !u64 {
    var mask: [16]u8 = @splat(0xff);
    try testing.expectEqual(@as(usize, 8), linux.syscall3(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask)));
    return std.mem.readInt(u64, mask[0..8], .little);
}

fn sixProcessors(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(u64, 0b111111), try affinityMask());
}

fn sixtyFourProcessors(env: *Env) !void {
    _ = env;
    try testing.expectEqual(~@as(u64, 0), try affinityMask());
}

fn oneProcessor(env: *Env) !void {
    _ = env;
    try testing.expectEqual(@as(u64, 1), try affinityMask());
}

fn machineIdentity(env: *Env) !void {
    _ = env;
    var name: [6][65]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.uname, @intFromPtr(&name), 0, 0, 0));
    try testing.expectEqualStrings("Linux", std.mem.sliceTo(&name[0], 0));
    try testing.expectEqualStrings("tardis", std.mem.sliceTo(&name[1], 0));
    try testing.expectEqualStrings("x86_64", std.mem.sliceTo(&name[4], 0));
    try testing.expectEqual(errOf(.FAULT), sys(.uname, 0, 0, 0, 0));
    // No netlink, no IPv6, no Unix-domain datagram socket: said so, and
    // no stray. (A Unix-domain stream socket is answered, revision 145.)
    for ([_]usize{ 16, 10 }) |family| {
        try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.socket, family, 1, 0, 0));
    }
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.socket, 1, 2, 0, 0));
}

test "system-call mode: uname is the same machine everywhere, and it has no IPv6 or netlink sockets" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, machineIdentity, .{ .iterations = 3, .mode = .syscalls });
}

test "system-call mode: the program is told of as many processors as the test asks for" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, sixProcessors, .{ .iterations = 3, .mode = .syscalls, .processors = 6 });
    try tardis.check(gpa, sixtyFourProcessors, .{ .iterations = 3, .mode = .syscalls, .processors = 64 });
    // Outside 1 to 64: the nearer end.
    try tardis.check(gpa, sixtyFourProcessors, .{ .iterations = 3, .mode = .syscalls, .processors = 200 });
    try tardis.check(gpa, oneProcessor, .{ .iterations = 3, .mode = .syscalls, .processors = 0 });
}

test "system-call mode: the files a runtime reads about the machine are missing, and not strays" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, opensLibcProbe, .{ .iterations = 5, .mode = .syscalls });
}

fn mapsSimulatedFile(env: *Env) !void {
    _ = env;
    const fd = try open("m", o_creat | o_rdwr);
    defer close(fd);
    // PROT_READ, MAP_PRIVATE: the kernel has no such file, and the
    // harness maps one it has (file mappings, revision 123).
    const rc: isize = @bitCast(linux.syscall6(.mmap, 0, 4096, 1, 2, fd, 0));
    try testing.expect(rc >= 0);
    _ = sys(.munmap, @intCast(rc), 4096, 0, 0);
}

/// A duplicate's number is not a file's (bit 30), and is no more the
/// kernel's to map (found by review, revision 101: it went to the kernel,
/// which said `EBADF`, and the run passed). It maps the file it is a
/// duplicate of.
fn mapsDuplicate(env: *Env) !void {
    _ = env;
    const fd = try open("m", o_creat | o_rdwr);
    defer close(fd);
    const d = try ok(sys(.dup, fd, 0, 0, 0));
    defer close(d);
    const rc: isize = @bitCast(linux.syscall6(.mmap, 0, 4096, 1, 2, d, 0));
    try testing.expect(rc >= 0);
    _ = sys(.munmap, @intCast(rc), 4096, 0, 0);
}

/// The random device and the root descriptor are not duplicated, by `dup`
/// or by `fcntl` (found by review, revision 101: `fcntl` said `EINVAL`
/// and `EBADF`, which a program takes for an answer).
fn duplicatesRandomDevice(env: *Env) !void {
    _ = env;
    const fd = try open("/dev/urandom", o_rdonly);
    defer close(fd);
    _ = sys(.fcntl, fd, 1030, 3, 0);
}

fn duplicatesRoot(env: *Env) !void {
    _ = env;
    const fd: usize = @intCast(tardis.syscall_root_fd);
    _ = sys(.fcntl, fd, 0, 0, 0);
}

fn opensHostTree(env: *Env) !void {
    _ = env;
    const rc = openAt(cwd, "/proc/self/no-such-file", o_rdonly);
    try testing.expect(rc < 0);
}

/// A stray that would change the host: it must be refused, not made.
var host_path_buf: [64]u8 = undefined;
var host_path: [:0]const u8 = "";
var stray_rc: isize = 0;

fn renamesOnHost(env: *Env) !void {
    _ = env;
    // `/dev/shm` is a host tree: the call is not the simulator's to answer.
    stray_rc = sys(.rename, @intFromPtr(host_path.ptr), @intFromPtr("/dev/shm/tardis-stray-moved"), 0, 0);
}

var named: [64]u8 = undefined;
var named_len: usize = 0;

/// Looks its own name up in the program's debug information, inside the
/// run, as a panic's trace does.
noinline fn namesItself(env: *Env) !void {
    _ = env;
    named_len = 0;
    const info = try std.debug.getSelfDebugInfo();
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    var symbols: std.ArrayList(std.debug.Symbol) = .empty;
    try info.getSymbols(std.Options.debug_io, arena.allocator(), arena.allocator(), @intFromPtr(&namesItself) + 1, false, &symbols);
    const name = symbols.items[0].name orelse return error.NoName;
    named_len = @min(name.len, named.len);
    @memcpy(named[0..named_len], name[0..named_len]);
}

test "system-call mode: a stack printed inside a run, and the report's after it, have names" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing) return error.SkipZigTest;
    if (!@hasDecl(std.debug.SelfInfo, "getSymbols") or builtin.strip_debug_info) return error.SkipZigTest;
    // Inside the run the program's file cannot be opened: the names were
    // loaded before it, and nothing the lookup does is a stray.
    try tardis.check(gpa, namesItself, .{ .iterations = 2, .mode = .syscalls });
    try testing.expect(std.mem.endsWith(u8, named[0..named_len], "namesItself"));
}

fn linkOf(path: [*:0]const u8, buf: []u8) isize {
    return sys(.readlink, @intFromPtr(path), @intFromPtr(buf.ptr), buf.len, 0);
}

fn expectLink(expected: []const u8, path: [*:0]const u8) !void {
    var buf: [256]u8 = undefined;
    const rc = linkOf(path, &buf);
    if (rc < 0) std.debug.print("readlink {s}: {d}\n", .{ path, rc });
    try testing.expect(rc >= 0);
    try testing.expectEqualStrings(expected, buf[0..@intCast(rc)]);
}

fn fdPath(fd: usize, buf: *[64]u8) [*:0]const u8 {
    return (std.mem.printSentinel(buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable).ptr;
}

/// `readlink` of `/proc/self/fd/N` and of a symbolic link.
fn readsLinks(env: *Env) !void {
    _ = try ok(sys(.mkdir, @intFromPtr("d"), 0o755, 0, 0));
    const f = try open("d/f", o_creat | o_rdwr);
    defer close(f);
    var name: [64]u8 = undefined;
    try expectLink("/d/f", fdPath(f, &name));
    try expectLink("/d/f", (try std.mem.printSentinel(&name, "/proc/thread-self/fd/{d}", .{f}, 0)).ptr);
    // Through a duplicate; of a directory; of the root.
    const g = try ok(sys(.dup, f, 0, 0, 0));
    try expectLink("/d/f", fdPath(g, &name));
    close(g);
    const d = try open("d", o_rdonly | o_directory);
    try expectLink("/d", fdPath(d, &name));
    close(d);
    const root = try open(".", o_rdonly | o_directory);
    try expectLink("/", fdPath(root, &name));
    close(root);
    // Cut to the buffer, with no zero after it, as the kernel's.
    var two: [3]u8 = .{ 'x', 'x', 'x' };
    try testing.expectEqual(@as(isize, 2), linkOf(fdPath(f, &name), two[0..2]));
    try testing.expectEqualSlices(u8, "/dx", &two);
    // A file renamed while open is found by its new name; one deleted has
    // none left.
    _ = try ok(sys(.rename, @intFromPtr("d/f"), @intFromPtr("d/moved"), 0, 0));
    try expectLink("/d/moved", fdPath(f, &name));
    _ = try ok(sys(.unlink, @intFromPtr("d/moved"), 0, 0, 0));
    try expectLink("/ (deleted)", fdPath(f, &name));
    // A descriptor that is not open, and the errors of a path.
    try testing.expectEqual(errOf(.NOENT), linkOf(fdPath(0x4000_0123, &name), &name));
    const plain = try open("plain", o_creat | o_rdwr);
    close(plain);
    try testing.expectEqual(errOf(.INVAL), linkOf("plain", &name));
    try testing.expectEqual(errOf(.NOENT), linkOf("missing", &name));
    try testing.expectEqual(errOf(.INVAL), linkOf("plain", name[0..0]));
    try testing.expectEqual(errOf(.NOENT), linkOf("", &name));
    // The size is the kernel's `int`.
    try testing.expectEqual(errOf(.INVAL), sys(.readlink, @intFromPtr("link"), @intFromPtr(&name), 0x8000_0000, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.readlink, @intFromPtr("link"), @intFromPtr(&name), 1 << 32, 0));
    // procfs names a descriptor by its digits only.
    var odd: [64]u8 = undefined;
    try testing.expectEqual(errOf(.NOENT), linkOf((try std.mem.printSentinel(&odd, "/proc/self/fd/0{d}", .{f}, 0)).ptr, &name));
    try testing.expectEqual(errOf(.NOENT), linkOf((try std.mem.printSentinel(&odd, "/proc/self/fd/+{d}", .{f}, 0)).ptr, &name));
    // A symbolic link, by `readlink` and `readlinkat`.
    try env.dir.symLink(env.io, "d/target", "link", .{});
    try expectLink("d/target", "link");
    var buf: [64]u8 = undefined;
    const rc = sys(.readlinkat, cwd, @intFromPtr("link"), @intFromPtr(&buf), buf.len);
    try testing.expectEqualStrings("d/target", buf[0..@intCast(try ok(rc))]);
    // std's `realPathFile`, which reads the link of the file it opened.
    const made = try open("d/real", o_creat | o_rdwr);
    close(made);
    // With libc it is `realpath`, which std gives no less than `PATH_MAX`.
    var real: [std.posix.PATH_MAX]u8 = undefined;
    const n = try std.Io.Dir.cwd().realPathFile(std.Options.debug_io, "d/real", &real);
    try testing.expectEqualStrings("/d/real", real[0..n]);
}

test "system-call mode: readlink of /proc/self/fd/N gives the simulated path, and of a link its target" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, readsLinks, .{ .iterations = 10, .mode = .syscalls });
}

fn failsAndStrays(env: *Env) !void {
    _ = env;
    _ = sys(.socket, 17, 3, 0, 0); // AF_PACKET: not emulated
    return error.TestUnexpectedResult;
}

var cpus: usize = 0;

fn countsProcessors(env: *Env) !void {
    _ = env;
    var mask: [128]u8 = undefined;
    const rc = sys(.sched_getaffinity, 0, mask.len, @intFromPtr(&mask), 0);
    try testing.expect(rc > 0);
    var n: usize = 0;
    for (mask[0..@intCast(rc)]) |b| n += @popCount(b);
    cpus = n;
}

test "system-call mode: a stray is refused, not made, and fails the run even when the body fails too" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // A real file in a host tree, which the stray would move.
    const text = try std.fmt.bufPrint(host_path_buf[0 .. host_path_buf.len - 1], "/dev/shm/tardis-stray-{d}", .{linux.getpid()});
    host_path_buf[text.len] = 0;
    host_path = host_path_buf[0..text.len :0];
    const made = sys(.open, @intFromPtr(host_path.ptr), o_creat | o_wronly, 0o600, 0);
    if (made < 0) return error.SkipZigTest; // no /dev/shm here
    _ = linux.close(@intCast(made));
    defer _ = sys(.unlink, @intFromPtr(host_path.ptr), 0, 0, 0);
    defer _ = sys(.unlink, @intFromPtr("/dev/shm/tardis-stray-moved"), 0, 0, 0);
    const options: tardis.Options = .{ .iterations = 2, .mode = .syscalls, .report = false, .shrink = false };
    try testing.expectError(error.StraySyscall, tardis.check(gpa, renamesOnHost, options));
    try testing.expectEqual(errOf(.NOSYS), stray_rc);
    // The file is where it was.
    try testing.expectEqual(@as(isize, 0), sys(.access, @intFromPtr(host_path.ptr), 0, 0, 0));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, failsAndStrays, options));
}

test "system-call mode: the processor count is one, on every machine" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, countsProcessors, .{ .iterations = 2, .mode = .syscalls });
    try testing.expectEqual(@as(usize, 1), cpus);
    // Without the mode, asking is a stray: it leaves the simulation.
    try testing.expectError(error.StraySyscall, tardis.check(gpa, countsProcessors, .{ .iterations = 1, .trap_syscalls = true, .report = false, .shrink = false }));
}

fn rootDescriptor(env: *Env) !void {
    const io = env.io;
    const root: usize = @intCast(tardis.syscall_root_fd);
    // A file made beside the root descriptor, made durable by syncing it.
    const fd: usize = @intCast(openAt(root, "r", o_creat | o_wronly));
    try writeAll(fd, "kept");
    try fsync(fd);
    close(fd);
    try fsync(root);
    try testing.expectEqual(@as(isize, 0), sys(.close, root, 0, 0, 0));
    var st: [18]u64 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.fstat, root, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u64, 0o040755), st[3] & 0xffff_ffff);
    try testing.expectEqual(@as(isize, 0), sys(.chmod, @intFromPtr("r"), 0o600, 0, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.chmod, @intFromPtr("none"), 0o600, 0, 0));
    try env.crashAndReboot(.power_loss);
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("kept", try env.dir.readFile(io, "r", &buf));
}

test "system-call mode: the root descriptor is a directory to be relative to, and to sync" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, rootDescriptor, .{ .iterations = 100, .mode = .syscalls, .personas = &.{ .linux_ext4, .posix_strict } });
}

threadlocal var unlinked_came_back: u32 = 0;

/// An unlink, then a write inside another file's length and that file's
/// `fdatasync` or `fsync`, then a power cut. On ext4 the `fsync` carries
/// the unlink out and the `fdatasync` does not (`docs/power-cut.md`, rows
/// 4j and 4k). The data is durable either way.
fn unlinkThenSync(env: *Env, comptime data_only: bool) !void {
    const a = try open("a", o_creat | o_wronly | o_trunc);
    try writeAll(a, "data");
    try fsync(a);
    close(a);
    const other = try open("other", o_creat | o_wronly | o_trunc);
    try writeAll(other, "0123456789");
    try fsync(other);
    const dir = try open(".", o_rdonly);
    try fsync(dir);
    close(dir);
    try testing.expectEqual(@as(isize, 0), sys(.unlink, @intFromPtr("a"), 0, 0, 0));
    // Past the tick of the clock in which the file was last changed, or
    // the write would change nothing in its inode (`Persona.clockTickNs`).
    try env.io.sleep(.fromMilliseconds(20), .awake);
    // The simulation may write less than was asked.
    var done: usize = 0;
    while (done < 4) {
        const rc = sys(.pwrite64, other, @intFromPtr("XXXX") + done, 4 - done, done);
        if (rc <= 0) return error.WriteFailed;
        done += @intCast(rc);
    }
    try testing.expectEqual(@as(isize, 0), sys(if (data_only) .fdatasync else .fsync, other, 0, 0, 0));
    close(other);
    try env.crashAndReboot(.power_loss);
    if (sys(.access, @intFromPtr("a"), 0, 0, 0) == 0) unlinked_came_back += 1;
    var buf: [10]u8 = undefined;
    try testing.expectEqualStrings("XXXX456789", try env.dir.readFile(env.io, "other", &buf));
}

fn unlinkThenFdatasync(env: *Env) !void {
    return unlinkThenSync(env, true);
}

fn unlinkThenFsync(env: *Env) !void {
    return unlinkThenSync(env, false);
}

test "system-call mode: fdatasync after a write inside the file does not commit an unlink on ext4, fsync does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const options: tardis.Options = .{ .iterations = 100, .mode = .syscalls, .personas = &.{.linux_ext4} };
    unlinked_came_back = 0;
    try tardis.check(gpa, unlinkThenFdatasync, options);
    try testing.expect(unlinked_came_back > 0);
    unlinked_came_back = 0;
    try tardis.check(gpa, unlinkThenFsync, options);
    try testing.expectEqual(@as(u32, 0), unlinked_came_back);
}

test "system-call mode: a call that is not emulated, or on a real descriptor, fails the run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const options: tardis.Options = .{ .iterations = 3, .mode = .syscalls, .report = false, .shrink = false };
    try testing.expectError(error.StraySyscall, tardis.check(gpa, opensSocket, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, readsRealDescriptor, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, opensBesideRealDescriptor, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, otherIoctlOnFile, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, duplicatesRandomDevice, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, duplicatesRoot, options));
    try testing.expectError(error.StraySyscall, tardis.check(gpa, opensHostTree, options));
}

// --- differential: the same calls against the kernel -----------------------------

/// The paths a call may name: files, a directory, files in it, a path whose
/// parent does not exist, and one through a file.
const diff_names = [_][*:0]const u8{ "a", "b", "c", "d", "d/x", "d/y", "e/z", "a/q" };

const DiffKind = enum {
    open,
    close,
    write,
    pwrite,
    read,
    pread,
    lseek,
    ftruncate,
    fsync,
    fstat,
    stat,
    unlink,
    rmdir,
    mkdir,
    rename,
    access,
    getdents,
};

const DiffOp = struct {
    kind: DiffKind,
    name: u8,
    other: u8,
    slot: u8,
    len: u8,
    offset: u8,
    flags: u8,
    fill: u8,
};

/// What a call gave: its return value (a new descriptor counts as 0), and
/// a digest of what it wrote into the memory of the caller.
const DiffResult = struct {
    rc: isize = 0,
    digest: u64 = 0,
};

const diff_ops_max = 32;
const diff_slots = 4;

const diff_open_flags = [_]usize{
    o_rdonly,
    o_wronly,
    o_rdwr,
    o_rdwr | o_creat,
    o_wronly | o_creat | o_trunc,
    o_rdwr | o_creat | o_excl,
    o_wronly | o_append,
    o_rdwr | o_creat | o_append,
    o_rdonly | o_directory,
    o_wronly | o_trunc,
    // Found by review (revision 75): a directory opened for writing, and
    // a read-only open that truncates.
    o_rdwr | o_directory,
    o_rdonly | o_trunc,
};

fn diffGenerate(seed: u64, ops: []DiffOp) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    for (ops) |*op| op.* = .{
        .kind = r.enumValue(DiffKind),
        .name = r.uintLessThan(u8, diff_names.len),
        .other = r.uintLessThan(u8, diff_names.len),
        .slot = r.uintLessThan(u8, diff_slots),
        .len = r.uintLessThan(u8, 48),
        .offset = r.uintLessThan(u8, 96),
        .flags = r.uintLessThan(u8, diff_open_flags.len),
        .fill = r.int(u8),
    };
}

/// Runs the calls relative to `dir` (a descriptor, or `AT_FDCWD`). The
/// same code for the kernel and for the simulator.
fn diffRun(dir: usize, ops: []const DiffOp, out: []DiffResult) void {
    var fds: [diff_slots]?usize = @splat(null);
    var buf: [512]u8 align(8) = undefined;
    for (ops, out) |op, *res| {
        res.* = .{};
        const name = @intFromPtr(diff_names[op.name]);
        const fd = fds[op.slot];
        switch (op.kind) {
            .open => {
                if (fd != null) continue;
                const rc = sys(.openat, dir, name, diff_open_flags[op.flags], 0o644);
                if (rc >= 0) fds[op.slot] = @intCast(rc);
                res.rc = @min(rc, 0);
            },
            .mkdir => res.rc = sys(.mkdirat, dir, name, 0o755, 0),
            .unlink => res.rc = sys(.unlinkat, dir, name, 0, 0),
            .rmdir => res.rc = sys(.unlinkat, dir, name, 0x200, 0),
            .rename => res.rc = sys(.renameat, dir, name, dir, @intFromPtr(diff_names[op.other])),
            .access => res.rc = sys(.faccessat, dir, name, 0, 0),
            .stat => {
                var st: [18]u64 = @splat(0);
                res.rc = sys(.newfstatat, dir, name, @intFromPtr(&st), 0);
                if (res.rc == 0) res.digest = statDigest(&st);
            },
            else => {
                // The calls on a descriptor.
                const f = fd orelse continue;
                switch (op.kind) {
                    .close => {
                        res.rc = sys(.close, f, 0, 0, 0);
                        fds[op.slot] = null;
                    },
                    .write, .pwrite => {
                        @memset(buf[0..op.len], op.fill);
                        res.rc = if (op.kind == .write)
                            sys(.write, f, @intFromPtr(&buf), op.len, 0)
                        else
                            sys(.pwrite64, f, @intFromPtr(&buf), op.len, op.offset);
                    },
                    .read, .pread => {
                        // A directory is read from its start: after a
                        // listing ext4 leaves a hash for a position, and
                        // refuses the read for that and not for what it is.
                        var st: [18]u64 = @splat(0);
                        if (sys(.fstat, f, @intFromPtr(&st), 0, 0) == 0 and st[3] & 0o170000 == 0o040000) _ = sys(.lseek, f, 0, 0, 0);
                        res.rc = if (op.kind == .read)
                            sys(.read, f, @intFromPtr(&buf), op.len, 0)
                        else
                            sys(.pread64, f, @intFromPtr(&buf), op.len, op.offset);
                        if (res.rc > 0) res.digest = std.hash.Wyhash.hash(0, buf[0..@intCast(res.rc)]);
                    },
                    .lseek => {
                        // Not on a directory: what its positions mean
                        // is the filesystem's own business.
                        var st: [18]u64 = @splat(0);
                        if (sys(.fstat, f, @intFromPtr(&st), 0, 0) != 0 or st[3] & 0o170000 == 0o040000) continue;
                        res.rc = sys(.lseek, f, op.offset, op.flags % 3, 0);
                    },
                    .ftruncate => res.rc = sys(.ftruncate, f, op.offset, 0, 0),
                    .fsync => res.rc = sys(if (op.flags & 1 == 0) .fsync else .fdatasync, f, 0, 0, 0),
                    .fstat => {
                        var st: [18]u64 = @splat(0);
                        res.rc = sys(.fstat, f, @intFromPtr(&st), 0, 0);
                        if (res.rc == 0) res.digest = statDigest(&st);
                    },
                    .getdents => {
                        // The names, whatever order they come in.
                        _ = sys(.lseek, f, 0, 0, 0);
                        var sum: u64 = 0;
                        while (true) {
                            const rc = sys(.getdents64, f, @intFromPtr(&buf), buf.len, 0);
                            if (rc <= 0) {
                                res.rc = rc;
                                break;
                            }
                            var at: usize = 0;
                            while (at < rc) {
                                const reclen = std.mem.readInt(u16, buf[at + 16 ..][0..2], .little);
                                const entry_name = std.mem.sliceTo(buf[at + 19 .. at + reclen], 0);
                                sum +%= std.hash.Wyhash.hash(buf[at + 18], entry_name);
                                at += reclen;
                            }
                        }
                        res.digest = sum;
                    },
                    else => unreachable,
                }
            },
        }
    }
    for (fds) |fd| if (fd) |f| close(f);
}

/// The kind of file, and the size of a regular file. Not compared: inode
/// numbers, times, owners, link counts, the size of a directory.
fn statDigest(st: *const [18]u64) u64 {
    const kind = (st[3] & 0xffff_ffff) & 0o170000;
    return (kind << 32) | (if (kind == 0o100000) st[6] else 0);
}

/// 20,000 agreed when this was written (revision 75); the suite runs fewer.
const diff_sequences = 5_000;

/// What the simulator answered, by iteration, with the seed the calls
/// were generated from.
const DiffRecord = struct {
    seed: u64 = 0,
    ran: bool = false,
    results: [diff_ops_max]DiffResult = undefined,
};
var diff_records: []DiffRecord = &.{};

fn diffBody(env: *Env) !void {
    if (env.iteration >= diff_records.len) return;
    const record = &diff_records[env.iteration];
    var ops: [diff_ops_max]DiffOp = undefined;
    diffGenerate(env.seed, &ops);
    diffRun(cwd, &ops, &record.results);
    record.seed = env.seed;
    record.ran = true;
}

test "system-call mode: random sequences of file calls answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    diff_records = try gpa.alloc(DiffRecord, diff_sequences);
    defer gpa.free(diff_records);
    @memset(diff_records, .{});

    // The simulator: the model alone, no faults.
    try tardis.check(gpa, diffBody, .{
        .iterations = diff_sequences,
        .mode = .syscalls,
        .personas = &.{.linux_ext4},
        .swarm = false,
        .leak_check = false,
        .shrink = false,
        .faults = .{ .short_io_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0 },
    });

    // The kernel: each sequence in a directory of its own.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_fd: usize = @intCast(tmp.dir.handle);
    var ops: [diff_ops_max]DiffOp = undefined;
    var real: [diff_ops_max]DiffResult = undefined;
    var compared: usize = 0;
    for (diff_records, 0..) |*record, sequence| {
        if (!record.ran) continue;
        diffGenerate(record.seed, &ops);
        try testing.expectEqual(@as(isize, 0), sys(.mkdirat, tmp_fd, @intFromPtr("s"), 0o755, 0));
        const real_dir = sys(.openat, tmp_fd, @intFromPtr("s"), o_rdonly | o_directory, 0);
        try testing.expect(real_dir >= 0);
        diffRun(@intCast(real_dir), &ops, &real);
        close(@intCast(real_dir));
        try tmp.dir.deleteTree(testing.io, "s");

        for (real, record.results, 0..) |want, got, i| {
            if (want.rc == got.rc and want.digest == got.digest) continue;
            std.debug.print("sequence {d} (seed 0x{x}), call {d}: the kernel gave {d} (digest {x}), the simulator {d} (digest {x})\n", .{ sequence, record.seed, i, want.rc, want.digest, got.rc, got.digest });
            for (ops[0 .. i + 1], 0..) |o, k| std.debug.print("  {d}: {s} name={s} other={s} slot={d} len={d} offset={d} flags={d}\n", .{ k, @tagName(o.kind), diff_names[o.name], diff_names[o.other], o.slot, o.len, o.offset, o.flags });
            return error.SimulatorDisagreesWithKernel;
        }
        compared += 1;
    }
    try testing.expect(compared > 0);
}

// --- sockets -------------------------------------------------------------------

const SockaddrIn = extern struct {
    family: u16 = 2,
    port_be: u16,
    addr: [4]u8,
    zero: [8]u8 = @splat(0),
};

fn sockaddr(addr: [4]u8, port: u16) SockaddrIn {
    return .{ .port_be = std.mem.nativeToBig(u16, port), .addr = addr };
}

fn sys6(number: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return @bitCast(linux.syscall6(number, a, b, c, d, e, f));
}

fn ok(rc: isize) !usize {
    if (rc < 0) {
        std.debug.print("system call failed: {d}\n", .{rc});
        return error.SystemCallFailed;
    }
    return @intCast(rc);
}

fn echoServer(listener: usize) void {
    echoOnce(listener) catch |err| std.debug.panic("echo server: {s}", .{@errorName(err)});
}

fn echoOnce(listener: usize) !void {
    var peer: SockaddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockaddrIn);
    const conn = try ok(sys(.accept, listener, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
    defer _ = sys(.close, conn, 0, 0, 0);
    try testing.expectEqual(@as(u16, 2), peer.family);
    var buf: [64]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const n = try ok(sys(.read, conn, @intFromPtr(&buf) + got, buf.len - got, 0));
        if (n == 0) break;
        got += n;
    }
    var sent: usize = 0;
    while (sent < got) sent += try ok(sys(.write, conn, @intFromPtr(&buf) + sent, got - sent, 0));
}

fn tcpEcho(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    const one: u32 = 1;
    _ = try ok(sys6(.setsockopt, listener, 1, 2, @intFromPtr(&one), 4, 0)); // SO_REUSEADDR
    const bound = sockaddr(.{ 0, 0, 0, 0 }, 7000);
    _ = try ok(sys(.bind, listener, @intFromPtr(&bound), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    var name: SockaddrIn = undefined;
    var name_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, listener, @intFromPtr(&name), @intFromPtr(&name_len), 0));
    try testing.expectEqual(@as(u16, 7000), std.mem.bigToNative(u16, name.port_be));

    var server = try env.io.concurrent(echoServer, .{listener});
    const client = try ok(sys(.socket, 2, 1 | 0o2000000, 0, 0)); // SOCK_CLOEXEC is fine
    const to = sockaddr(.{ 127, 0, 0, 1 }, 7000);
    _ = try ok(sys(.connect, client, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));
    var peer: SockaddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getpeername, client, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
    try testing.expectEqual(@as(u16, 7000), std.mem.bigToNative(u16, peer.port_be));
    _ = try ok(sys6(.sendto, client, @intFromPtr("ping"), 4, 0x4000, 0, 0)); // MSG_NOSIGNAL
    var buf: [16]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const n = try ok(sys6(.recvfrom, client, @intFromPtr(&buf) + got, buf.len - got, 0, 0, 0));
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqualStrings("ping", buf[0..got]);
    server.await(env.io);
    // The server closed: the stream ends.
    try testing.expectEqual(@as(isize, 0), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
    _ = sys(.close, client, 0, 0, 0);
    _ = sys(.close, listener, 0, 0, 0);
    // Closed descriptors are gone.
    try testing.expectEqual(errOf(.BADF), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
}

test "system-call mode: a TCP echo over loopback, by system calls" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, tcpEcho, .{ .iterations = 100, .mode = .syscalls });
}

fn datagrams(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    const b = try ok(sys(.socket, 2, 2, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9000);
    _ = try ok(sys(.bind, b, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    // Datagrams may be lost or duplicated: send until one arrives.
    var buf: [16]u8 = undefined;
    var from: SockaddrIn = undefined;
    var from_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys6(.sendto, a, @intFromPtr("hello"), 5, 0, @intFromPtr(&at), @sizeOf(SockaddrIn)));
    _ = try ok(sys6(.sendto, a, @intFromPtr("hello"), 5, 0, @intFromPtr(&at), @sizeOf(SockaddrIn)));
    _ = try ok(sys6(.sendto, a, @intFromPtr("hello"), 5, 0, @intFromPtr(&at), @sizeOf(SockaddrIn)));
    const n = try ok(sys6(.recvfrom, b, @intFromPtr(&buf), buf.len, 0, @intFromPtr(&from), @intFromPtr(&from_len)));
    try testing.expectEqualStrings("hello", buf[0..n]);
    // The sender was bound to an ephemeral port by its first send.
    var name: SockaddrIn = undefined;
    var name_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, a, @intFromPtr(&name), @intFromPtr(&name_len), 0));
    try testing.expectEqual(name.port_be, from.port_be);
    try testing.expect(name.port_be != 0);
    _ = sys(.close, a, 0, 0, 0);
    _ = sys(.close, b, 0, 0, 0);
}

fn socketErrors(env: *Env) !void {
    _ = env;
    // IPv6 is refused in a way callers fall back from.
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.socket, 10, 1, 0, 0));
    const s = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, s, 0, 0, 0);
    // Nobody listens there.
    const to = sockaddr(.{ 127, 0, 0, 1 }, 7999);
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, s, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));
    var buf: [4]u8 = undefined;
    try testing.expectEqual(errOf(.NOTCONN), sys(.read, s, @intFromPtr(&buf), buf.len, 0));
    var err_value: u32 = 99;
    var len: u32 = 4;
    _ = try ok(sys6(.getsockopt, s, 1, 4, @intFromPtr(&err_value), @intFromPtr(&len), 0)); // SO_ERROR
    try testing.expectEqual(@as(u32, 0), err_value);
}

var resets_injected = false;

fn acceptAndClose(listener: usize) void {
    const conn = sys(.accept, listener, 0, 0, 0);
    if (conn >= 0) _ = sys(.close, @intCast(conn), 0, 0, 0);
}

fn pause5ms() void {
    const req: Timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
}

/// A connection the peer closed: read to the end, write (the peer answers
/// with a reset), then what Linux gives, measured: the read ends, every
/// write fails with `EPIPE`, never `ENOTCONN` (the socket was in
/// CLOSE_WAIT when the reset came).
fn closeWaitReset(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    var server = try env.io.concurrent(acceptAndClose, .{listener});
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, client, 0, 0, 0);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    server.await(env.io);
    var buf: [4]u8 = undefined;
    const injected = resets_injected;
    const first_read = sys(.read, client, @intFromPtr(&buf), buf.len, 0);
    // An injected reset may come before the FIN: then it is a reset.
    if (injected and first_read == errOf(.CONNRESET)) return;
    try testing.expectEqual(@as(isize, 0), first_read);
    const first = sys6(.sendto, client, @intFromPtr("x"), 1, 0x4000, 0, 0);
    if (injected) {
        if (first != 1) try testing.expectEqual(errOf(.PIPE), first);
    } else try testing.expectEqual(@as(isize, 1), first);
    pause5ms();
    try testing.expectEqual(@as(isize, 0), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(errOf(.PIPE), sys6(.sendto, client, @intFromPtr("x"), 1, 0x4000, 0, 0));
    try testing.expectEqual(errOf(.PIPE), sys6(.sendto, client, @intFromPtr("x"), 1, 0x4000, 0, 0));
    try testing.expectEqual(@as(isize, 0), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
}

test "system-call mode: a write to a connection the peer closed breaks the pipe, as Linux does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    resets_injected = false;
    try tardis.check(gpa, closeWaitReset, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .net_reset_ppm = 0 } });
    resets_injected = true;
    defer resets_injected = false;
    // Every read and write may meet an injected reset.
    try tardis.check(gpa, closeWaitReset, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .net_reset_ppm = 1_000_000 } });
}

fn sendAndResetServer(listener: usize) void {
    const conn = sys(.accept, listener, 0, 0, 0);
    if (conn < 0) return;
    // One byte of the client's eight: the close is a reset.
    var one: [1]u8 = undefined;
    _ = sys(.read, @intCast(conn), @intFromPtr(&one), 1, 0);
    _ = sys6(.sendto, @intCast(conn), @intFromPtr("abc"), 3, 0x4000, 0, 0);
    _ = sys(.close, @intCast(conn), 0, 0, 0);
}

/// A reset with bytes waiting: a write meets it first, then the bytes are
/// read, then the end, and writes break, as Linux was measured to do in
/// the differential test (`reset_write_first`).
fn resetWithBytesWaiting(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7101);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    var server = try env.io.concurrent(sendAndResetServer, .{listener});
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, client, 0, 0, 0);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys6(.sendto, client, @intFromPtr("12345678"), 8, 0x4000, 0, 0));
    server.await(env.io);
    const req: Timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    var buf: [8]u8 = undefined;
    try testing.expectEqual(errOf(.CONNRESET), sys6(.sendto, client, @intFromPtr("x"), 1, 0x4000, 0, 0));
    try testing.expectEqual(@as(isize, 3), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqualStrings("abc", buf[0..3]);
    try testing.expectEqual(@as(isize, 0), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(errOf(.PIPE), sys6(.sendto, client, @intFromPtr("x"), 1, 0x4000, 0, 0));
}

test "system-call mode: a reset with bytes waiting: the bytes, then the end" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, resetWithBytesWaiting, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .net_reset_ppm = 0 } });
}

test "system-call mode: datagrams and socket errors, by system calls" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, datagrams, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
    try tardis.check(gpa, socketErrors, .{ .iterations = 20, .mode = .syscalls });
}

fn usesIoUring(env: *Env) !void {
    _ = env;
    _ = sys(.io_uring_setup, 8, 0, 0, 0); // io_uring: not emulated
}

test "system-call mode: io_uring is not emulated, and fails the run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, usesIoUring, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- non-blocking sockets and poll (revision 82) -----------------------------------

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };
const pollin = 0x1;
const pollout = 0x4;
const eagain = -11;

/// Waits for `events` on `fd`, as an event loop does.
fn waitFor(fd: usize, events: i16) !i16 {
    var p: PollFd = .{ .fd = @intCast(fd), .events = events, .revents = 0 };
    const n = try ok(sys(.poll, @intFromPtr(&p), 1, @as(u32, @bitCast(@as(i32, -1))), 0));
    try testing.expectEqual(@as(usize, 1), n);
    return p.revents;
}

/// Reads exactly `buf.len` bytes from a non-blocking stream, polling when
/// there is nothing yet.
fn readAllPolled(fd: usize, buf: []u8) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const rc = sys6(.recvfrom, fd, @intFromPtr(buf.ptr) + got, buf.len - got, 0, 0, 0);
        if (rc == eagain) {
            _ = try waitFor(fd, pollin);
            continue;
        }
        const n = try ok(rc);
        if (n == 0) return error.EndOfStream;
        got += n;
    }
}

fn pollServer(listener: usize) void {
    pollServe(listener) catch |err| std.debug.panic("poll server: {s}", .{@errorName(err)});
}

fn pollServe(listener: usize) !void {
    // Nothing waits yet: accept says so instead of waiting.
    var peer: SockaddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockaddrIn);
    const sock_nonblock = 0o4000;
    var rc = sys(.accept4, listener, @intFromPtr(&peer), @intFromPtr(&peer_len), sock_nonblock);
    while (rc == eagain) {
        _ = try waitFor(listener, pollin);
        rc = sys(.accept4, listener, @intFromPtr(&peer), @intFromPtr(&peer_len), sock_nonblock);
    }
    const conn = try ok(rc);
    defer _ = sys(.close, conn, 0, 0, 0);
    var buf: [4]u8 = undefined;
    try readAllPolled(conn, &buf);
    var sent: usize = 0;
    while (sent < buf.len) {
        const w = sys6(.sendto, conn, @intFromPtr(&buf) + sent, buf.len - sent, 0x4000, 0, 0);
        if (w == eagain) {
            _ = try waitFor(conn, pollout);
            continue;
        }
        sent += try ok(w);
    }
}

fn eventLoop(env: *Env) !void {
    const sock_nonblock = 0o4000;
    const listener = try ok(sys(.socket, 2, 1 | sock_nonblock, 0, 0));
    const bound = sockaddr(.{ 127, 0, 0, 1 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&bound), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    var server = try env.io.concurrent(pollServer, .{listener});

    // A client made blocking, then switched by fcntl, as libraries do.
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    const flags = try ok(sys(.fcntl, client, 3, 0, 0)); // F_GETFL
    _ = try ok(sys(.fcntl, client, 4, flags | sock_nonblock, 0)); // F_SETFL
    try testing.expect(try ok(sys(.fcntl, client, 3, 0, 0)) & sock_nonblock != 0);
    const rc = sys(.connect, client, @intFromPtr(&bound), @sizeOf(SockaddrIn), 0);
    try testing.expect(rc == 0 or rc == errOf(.INPROGRESS));
    try testing.expect(try waitFor(client, pollout) & pollout != 0);
    var err: u32 = 1;
    var err_len: u32 = 4;
    _ = try ok(sys6(.getsockopt, client, 1, 4, @intFromPtr(&err), @intFromPtr(&err_len), 0)); // SO_ERROR
    try testing.expectEqual(@as(u32, 0), err);
    // Nothing to read yet.
    var buf: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, eagain), sys6(.recvfrom, client, @intFromPtr(&buf), buf.len, 0, 0, 0));
    _ = try ok(sys6(.sendto, client, @intFromPtr("ping"), 4, 0x4000, 0, 0));
    try readAllPolled(client, &buf);
    try testing.expectEqualStrings("ping", &buf);
    server.await(env.io);
    // The server closed: readable, and the stream ends.
    try testing.expect(try waitFor(client, pollin) & pollin != 0);
    try testing.expectEqual(@as(isize, 0), sys6(.recvfrom, client, @intFromPtr(&buf), buf.len, 0, 0, 0));
    _ = sys(.close, client, 0, 0, 0);
    _ = sys(.close, listener, 0, 0, 0);
}

test "system-call mode: a non-blocking echo driven by poll, as an event loop runs it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, eventLoop, .{ .iterations = 100, .mode = .syscalls });
}

fn pollTimesOut(env: *Env) !void {
    _ = env;
    const s = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, s, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9100);
    _ = try ok(sys(.bind, s, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    var p: PollFd = .{ .fd = @intCast(s), .events = pollin, .revents = 0 };
    const before = try monotonicNs();
    // Nothing arrives: the timeout passes, in virtual time.
    try testing.expectEqual(@as(isize, 0), sys(.poll, @intFromPtr(&p), 1, 250, 0));
    try testing.expect(try monotonicNs() - before >= 250 * std.time.ns_per_ms);
    // MSG_DONTWAIT on a blocking socket.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, eagain), sys6(.recvfrom, s, @intFromPtr(&buf), buf.len, 0x40, 0, 0));
}

fn shutsDown(fd: usize) void {
    sleepsMs(5);
    _ = sys(.shutdown, fd, 0, 0, 0); // SHUT_RD
}

fn sleepsMs(ms: i64) void {
    const ts = Timespec{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
}

fn pollWokenByShutdown(env: *Env) !void {
    const s = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, s, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9200);
    _ = try ok(sys(.bind, s, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    const peer = sockaddr(.{ 127, 0, 0, 1 }, 9201);
    _ = try ok(sys(.connect, s, @intFromPtr(&peer), @sizeOf(SockaddrIn), 0));
    var other = try env.io.concurrent(shutsDown, .{s});
    // Nothing arrives; another task's shutdown ends the wait (found by
    // review, revision 82: it waited forever).
    const revents = try waitFor(s, pollin);
    try testing.expect(revents & pollin != 0);
    other.await(env.io);
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys6(.recvfrom, s, @intFromPtr(&buf), buf.len, 0, 0, 0));
}

test "system-call mode: a shutdown by another task wakes a poll and a read on a datagram socket" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, pollWokenByShutdown, .{ .iterations = 10, .mode = .syscalls });
}

fn listenerKeepsPort(env: *Env) !void {
    _ = env;
    const l = try ok(sys(.socket, 2, 1, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7200);
    _ = try ok(sys(.bind, l, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, l, 8, 0, 0));
    const c = try ok(sys(.socket, 2, 1, 0, 0));
    _ = try ok(sys(.connect, c, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    const conn = try ok(sys(.accept, l, 0, 0, 0));
    // With a connection still open on its port, the listener stops and
    // listens again on the same port (found by review, revision 82: it
    // took an ephemeral one).
    _ = try ok(sys(.shutdown, l, 0, 0, 0));
    _ = try ok(sys(.listen, l, 8, 0, 0));
    var name: SockaddrIn = undefined;
    var name_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, l, @intFromPtr(&name), @intFromPtr(&name_len), 0));
    try testing.expectEqual(@as(u16, 7200), std.mem.bigToNative(u16, name.port_be));
    _ = sys(.close, conn, 0, 0, 0);
    _ = sys(.close, c, 0, 0, 0);
    _ = sys(.close, l, 0, 0, 0);
}

test "system-call mode: a listener shut down for reading keeps its port" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, listenerKeepsPort, .{ .iterations = 10, .mode = .syscalls });
}

test "system-call mode: poll's timeout passes in virtual time, and MSG_DONTWAIT does not wait" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, pollTimesOut, .{ .iterations = 10, .mode = .syscalls });
}

// --- found by review (revision 79) ------------------------------------------------

fn stopsAcceptLoop(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 0, 0, 0, 0 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    var acceptor = try env.io.concurrent(acceptsOnce, .{listener});
    const req: Timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&req), 0, 0, 0);
    // Shutting the listener down wakes the waiting accept, which fails.
    try testing.expectEqual(@as(isize, 0), sys(.shutdown, listener, 0, 0, 0)); // SHUT_RD
    acceptor.await(env.io);
    try testing.expect(accept_rc < 0);
}

var accept_rc: isize = 0;

fn acceptsOnce(listener: usize) void {
    accept_rc = sys(.accept, listener, 0, 0, 0);
}

fn streamEdges(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 0, 0, 0, 0 }, 7200);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    var server = try env.io.concurrent(drains, .{listener});
    const c = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, c, 0, 0, 0);
    const to = sockaddr(.{ 127, 0, 0, 1 }, 7200);
    _ = try ok(sys(.connect, c, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));
    // A read of nothing returns at once, with nothing to read.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.read, c, @intFromPtr(&buf), 0, 0));
    // writev on a stream sends every vector.
    const iov = [_]Iovec2{ .{ .base = @intFromPtr("head"), .len = 4 }, .{ .base = @intFromPtr("body!"), .len = 5 } };
    try testing.expectEqual(@as(isize, 9), sys(.writev, c, @intFromPtr(&iov), iov.len, 0));
    // After this end's shutdown of sending, a write is EPIPE.
    _ = try ok(sys(.shutdown, c, 1, 0, 0)); // SHUT_WR
    try testing.expectEqual(errOf(.PIPE), sys(.write, c, @intFromPtr("x"), 1, 0));
    server.await(env.io);
    try testing.expectEqual(@as(usize, 9), drained);
}

const Iovec2 = extern struct { base: usize, len: usize };
var drained: usize = 0;

fn drains(listener: usize) void {
    drained = 0;
    const conn = sys(.accept, listener, 0, 0, 0);
    if (conn < 0) return;
    defer _ = sys(.close, @intCast(conn), 0, 0, 0);
    var buf: [32]u8 = undefined;
    while (true) {
        const n = sys(.read, @intCast(conn), @intFromPtr(&buf), buf.len, 0);
        if (n <= 0) break;
        drained += @intCast(n);
    }
}

fn connectedDatagram(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, a, 0, 0, 0);
    const to = sockaddr(.{ 127, 0, 0, 1 }, 9100);
    _ = try ok(sys(.connect, a, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));
    var peer: SockaddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getpeername, a, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
    try testing.expectEqual(@as(u16, 9100), std.mem.bigToNative(u16, peer.port_be));
}

test "system-call mode: socket edges Linux has (found by review)" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, stopsAcceptLoop, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, streamEdges, .{ .iterations = 50, .mode = .syscalls });
    try tardis.check(gpa, connectedDatagram, .{ .iterations = 5, .mode = .syscalls });
}

fn futexInSocketRange(env: *Env) !void {
    _ = env;
    // A futex word whose address falls where socket descriptors are
    // numbered: it is an address, not a descriptor.
    const word: *u32 = @ptrFromInt(0x2000_0000);
    word.* = 0;
    try testing.expectEqual(@as(isize, 0), sys(.futex, @intFromPtr(word), 129, 1, 0)); // FUTEX_WAKE_PRIVATE
}

test "system-call mode: an address in the socket range is not a descriptor (found by review)" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // MAP_FIXED_NOREPLACE: skip if something is already there.
    const map = linux.mmap(@ptrFromInt(0x2000_0000), 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED_NOREPLACE = true }, -1, 0);
    if (@as(isize, @bitCast(map)) < 0 or map != 0x2000_0000) return error.SkipZigTest;
    defer _ = linux.munmap(@ptrFromInt(0x2000_0000), 4096);
    try tardis.check(gpa, futexInSocketRange, .{ .iterations = 2, .mode = .syscalls });
}

// --- pipes, eventfd and epoll (revision 97, `sysfd.zig`) ------------------------------

const epipe = -32;
const o_nonblock = 0o4000;

fn pipe2(flags: usize) ![2]i32 {
    var fds: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&fds), flags, 0, 0));
    return fds;
}

fn fdu(fd: i32) usize {
    return @intCast(fd);
}

fn writesLater(fd: usize) void {
    sleepsMs(3);
    _ = sys(.write, fd, @intFromPtr("late"), 4, 0);
}

fn pipes(env: *Env) !void {
    const p = try pipe2(0);
    const r = fdu(p[0]);
    const w = fdu(p[1]);
    // Bytes come out in the order they went in, across the buffer's end.
    var block: [4096]u8 = undefined;
    for (&block, 0..) |*b, i| b.* = @truncate(i *% 31);
    var back: [4096]u8 = undefined;
    for (0..40) |_| {
        try testing.expectEqual(@as(usize, 4096), try ok(sys(.write, w, @intFromPtr(&block), block.len, 0)));
        try testing.expectEqual(@as(usize, 3000), try ok(sys(.read, r, @intFromPtr(&back), 3000, 0)));
        try testing.expectEqualSlices(u8, block[0..3000], back[0..3000]);
        try testing.expectEqual(@as(usize, 1096), try ok(sys(.read, r, @intFromPtr(&back), back.len, 0)));
        try testing.expectEqualSlices(u8, block[3000..], back[0..1096]);
    }
    // It is a FIFO, and says so.
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, r, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u32, 0o010000), std.mem.readInt(u32, st[24..28], .little) & 0o170000);
    try testing.expectEqual(errOf(.SPIPE), sys(.lseek, r, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, r, @intFromPtr("x"), 1, 0));
    try testing.expectEqual(errOf(.BADF), sys(.read, w, @intFromPtr(&back), 1, 0));

    // An empty pipe makes a reader wait, until another task writes.
    var other = try env.io.concurrent(writesLater, .{w});
    const before = try monotonicNs();
    try testing.expectEqual(@as(usize, 4), try ok(sys(.read, r, @intFromPtr(&back), back.len, 0)));
    try testing.expectEqualStrings("late", back[0..4]);
    try testing.expect(try monotonicNs() - before >= 3 * std.time.ns_per_ms);
    other.await(env.io);

    // Non-blocking: empty says so, and so does full.
    _ = try ok(sys(.fcntl, r, 4, o_nonblock, 0));
    _ = try ok(sys(.fcntl, w, 4, o_wronly | o_nonblock, 0));
    try testing.expectEqual(@as(isize, eagain), sys(.read, r, @intFromPtr(&back), back.len, 0));
    var filled: usize = 0;
    while (true) {
        const rc = sys(.write, w, @intFromPtr(&block), block.len, 0);
        if (rc == eagain) break;
        filled += try ok(rc);
    }
    try testing.expectEqual(@as(usize, 65536), filled);
    var pending: i32 = 0;
    _ = try ok(sys(.ioctl, r, 0x541B, @intFromPtr(&pending), 0)); // FIONREAD
    try testing.expectEqual(@as(i32, 65536), pending);
    // A page is free once all of it is read: a byte less makes no room,
    // and the last byte makes room for any write up to a page, which
    // takes the whole page however small it is.
    _ = try ok(sys(.read, r, @intFromPtr(&back), 4095, 0));
    try testing.expectEqual(@as(isize, eagain), sys(.write, w, @intFromPtr(&block), 1, 0));
    _ = try ok(sys(.read, r, @intFromPtr(&back), 1, 0));
    try testing.expectEqual(@as(usize, 100), try ok(sys(.write, w, @intFromPtr(&block), 100, 0)));
    // One that fits in what is left of that page joins it, another not.
    try testing.expectEqual(@as(isize, eagain), sys(.write, w, @intFromPtr(&block), 4000, 0));
    try testing.expectEqual(@as(usize, 3996), try ok(sys(.write, w, @intFromPtr(&block), 3996, 0)));

    // The writer closes: what is in the pipe is read, then the end.
    _ = try ok(sys(.close, w, 0, 0, 0));
    var left: usize = 65536;
    while (left > 0) left -= try ok(sys(.read, r, @intFromPtr(&back), back.len, 0));
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, r, @intFromPtr(&back), back.len, 0)));
    _ = try ok(sys(.close, r, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.read, r, @intFromPtr(&back), 1, 0));

    // The reader closes: a write fails, and nothing is raised.
    const q = try pipe2(0);
    _ = try ok(sys(.close, fdu(q[0]), 0, 0, 0));
    try testing.expectEqual(@as(isize, epipe), sys(.write, fdu(q[1]), @intFromPtr("x"), 1, 0));
    _ = try ok(sys(.close, fdu(q[1]), 0, 0, 0));
}

test "system-call mode: a pipe carries bytes in order, waits when empty, and ends when its writer closes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, pipes, .{ .iterations = 20, .mode = .syscalls });
}

fn addsLater(fd: usize) void {
    sleepsMs(2);
    const seven: u64 = 7;
    _ = sys(.write, fd, @intFromPtr(&seven), 8, 0);
}

fn eventfds(env: *Env) !void {
    const fd = try ok(sys(.eventfd2, 3, 0, 0, 0));
    var value: u64 = 0;
    // A read takes the whole count.
    const two: u64 = 2;
    _ = try ok(sys(.write, fd, @intFromPtr(&two), 8, 0));
    try testing.expectEqual(@as(usize, 8), try ok(sys(.read, fd, @intFromPtr(&value), 8, 0)));
    try testing.expectEqual(@as(u64, 5), value);
    try testing.expectEqual(errOf(.INVAL), sys(.read, fd, @intFromPtr(&value), 4, 0));
    // At zero a reader waits for another task's write.
    var other = try env.io.concurrent(addsLater, .{fd});
    _ = try ok(sys(.read, fd, @intFromPtr(&value), 8, 0));
    try testing.expectEqual(@as(u64, 7), value);
    other.await(env.io);
    _ = try ok(sys(.close, fd, 0, 0, 0));

    // A semaphore gives one at a time; non-blocking, it says when empty.
    const sem = try ok(sys(.eventfd2, 2, 1 | o_nonblock, 0, 0));
    for (0..2) |_| {
        _ = try ok(sys(.read, sem, @intFromPtr(&value), 8, 0));
        try testing.expectEqual(@as(u64, 1), value);
    }
    try testing.expectEqual(@as(isize, eagain), sys(.read, sem, @intFromPtr(&value), 8, 0));
    // The count cannot pass its maximum.
    const most: u64 = std.math.maxInt(u64) - 1;
    _ = try ok(sys(.write, sem, @intFromPtr(&most), 8, 0));
    const one: u64 = 1;
    try testing.expectEqual(@as(isize, eagain), sys(.write, sem, @intFromPtr(&one), 8, 0));
    const all_ones: u64 = std.math.maxInt(u64);
    try testing.expectEqual(errOf(.INVAL), sys(.write, sem, @intFromPtr(&all_ones), 8, 0));
    _ = try ok(sys(.close, sem, 0, 0, 0));
}

test "system-call mode: an eventfd counts, and a reader waits at zero" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, eventfds, .{ .iterations = 20, .mode = .syscalls });
}

const EpollEvent = extern struct { events: u32 align(1), data: u64 align(1) };
const epollin = 0x1;
const epollout = 0x4;
const epollhup = 0x10;
const epollet: u32 = 1 << 31;
const epolloneshot: u32 = 1 << 30;

fn epollAdd(ep: usize, op: usize, fd: usize, events: u32, data: u64) isize {
    var ev: EpollEvent = .{ .events = events, .data = data };
    return sys(.epoll_ctl, ep, op, fd, @intFromPtr(&ev));
}

fn epollWait(ep: usize, events: []EpollEvent, timeout_ms: i32) !usize {
    return ok(sys(.epoll_wait, ep, @intFromPtr(events.ptr), events.len, @as(u32, @bitCast(timeout_ms))));
}

fn epollRules(env: *Env) !void {
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer _ = sys(.close, ep, 0, 0, 0);
    const p = try pipe2(o_nonblock);
    const r = fdu(p[0]);
    const w = fdu(p[1]);
    var events: [8]EpollEvent = undefined;

    // What may not be in a set, and the errors of the three operations.
    const file = try open("plain", o_creat | o_rdwr);
    try testing.expectEqual(errOf(.PERM), epollAdd(ep, 1, file, epollin, 0));
    _ = sys(.close, file, 0, 0, 0);
    try testing.expectEqual(errOf(.INVAL), epollAdd(ep, 1, ep, epollin, 0));
    try testing.expectEqual(errOf(.NOENT), epollAdd(ep, 3, r, epollin, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.epoll_ctl, ep, 2, r, 0));
    _ = try ok(epollAdd(ep, 1, r, epollin, 11));
    try testing.expectEqual(errOf(.EXIST), epollAdd(ep, 1, r, epollin, 11));
    try testing.expectEqual(errOf(.INVAL), sys(.epoll_wait, ep, @intFromPtr(&events), 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.epoll_wait, r, @intFromPtr(&events), 8, 0));

    // Nothing is ready: the timeout passes, in virtual time.
    const before = try monotonicNs();
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 40));
    try testing.expect(try monotonicNs() - before >= 40 * std.time.ns_per_ms);

    // Level-triggered: reported for as long as it is so.
    _ = try ok(sys(.write, w, @intFromPtr("ab"), 2, 0));
    for (0..2) |_| {
        try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
        try testing.expectEqual(@as(u32, epollin), events[0].events);
        try testing.expectEqual(@as(u64, 11), events[0].data);
    }

    // Edge-triggered: reported once, and again when more arrives after
    // the pipe was drained.
    _ = try ok(epollAdd(ep, 3, r, epollin | epollet, 12));
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
    try testing.expectEqual(@as(u64, 12), events[0].data);
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), try ok(sys(.read, r, @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqual(@as(isize, eagain), sys(.read, r, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
    _ = try ok(sys(.write, w, @intFromPtr("c"), 1, 0));
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));

    // One shot: silent after its report, until it is set again.
    _ = try ok(epollAdd(ep, 3, r, epollin | epolloneshot, 13));
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
    _ = try ok(epollAdd(ep, 3, r, epollin | epolloneshot, 14));
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
    try testing.expectEqual(@as(u64, 14), events[0].data);

    // The writer closes: a hang-up nobody asked for is reported all the same.
    _ = try ok(epollAdd(ep, 3, r, 0, 15));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
    _ = try ok(sys(.close, w, 0, 0, 0));
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
    try testing.expectEqual(@as(u32, epollhup), events[0].events);

    // A closed descriptor leaves the set.
    _ = try ok(sys(.close, r, 0, 0, 0));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));

    // A waiter is woken by another task, through an eventfd, as a
    // runtime's waker does it.
    const waker = try ok(sys(.eventfd2, 0, o_nonblock, 0, 0));
    defer _ = sys(.close, waker, 0, 0, 0);
    _ = try ok(epollAdd(ep, 1, waker, epollin | epollet, 99));
    var other = try env.io.concurrent(addsLater, .{waker});
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, -1));
    try testing.expectEqual(@as(u64, 99), events[0].data);
    other.await(env.io);
}

test "system-call mode: epoll reports by level, by edge and once, and waits in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, epollRules, .{ .iterations = 20, .mode = .syscalls });
}

/// An edge-triggered echo server on one task: it accepts, reads until the
/// socket says it would wait, echoes, and stops when its eventfd fires.
fn epollServer(listener: usize, stop: usize) void {
    epollServe(listener, stop) catch |err| std.debug.panic("epoll server: {s}", .{@errorName(err)});
}

fn epollServe(listener: usize, stop: usize) !void {
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer _ = sys(.close, ep, 0, 0, 0);
    _ = try ok(epollAdd(ep, 1, listener, epollin | epollet, listener));
    _ = try ok(epollAdd(ep, 1, stop, epollin, stop));
    var events: [8]EpollEvent = undefined;
    // The connections still open, to close when told to stop.
    var open_conns: [8]usize = undefined;
    var open_len: usize = 0;
    defer for (open_conns[0..open_len]) |conn| {
        _ = sys(.close, conn, 0, 0, 0);
    };
    while (true) {
        const n = try epollWait(ep, &events, -1);
        for (events[0..n]) |ev| {
            if (ev.data == stop) return;
            if (ev.data == listener) {
                while (true) {
                    const rc = sys(.accept4, listener, 0, 0, o_nonblock);
                    if (rc == eagain) break;
                    const conn = try ok(rc);
                    _ = try ok(epollAdd(ep, 1, conn, epollin | epollet | 0x2000, conn));
                    open_conns[open_len] = conn;
                    open_len += 1;
                }
                continue;
            }
            const conn: usize = @intCast(ev.data);
            var buf: [64]u8 = undefined;
            while (true) {
                const rc = sys6(.recvfrom, conn, @intFromPtr(&buf), buf.len, 0, 0, 0);
                if (rc == eagain) break;
                const got = ok(rc) catch 0;
                if (got == 0) {
                    _ = sys(.close, conn, 0, 0, 0);
                    const at = std.mem.indexOfScalar(usize, open_conns[0..open_len], conn).?;
                    open_len -= 1;
                    open_conns[at] = open_conns[open_len];
                    break;
                }
                var sent: usize = 0;
                while (sent < got) {
                    const w = sys6(.sendto, conn, @intFromPtr(&buf) + sent, got - sent, 0x4000, 0, 0);
                    if (w == eagain) {
                        _ = try waitFor(conn, pollout);
                        continue;
                    }
                    sent += try ok(w);
                }
            }
        }
    }
}

fn epollClient(port: u16, tag: u8) void {
    epollClientRun(port, tag) catch |err| std.debug.panic("epoll client: {s}", .{@errorName(err)});
}

fn epollClientRun(port: u16, tag: u8) !void {
    const to = sockaddr(.{ 127, 0, 0, 1 }, port);
    const fd = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, fd, 0, 0, 0);
    _ = try ok(sys(.connect, fd, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));
    for (0..3) |round| {
        const msg = [4]u8{ tag, @intCast(round), tag, @intCast(round) };
        _ = try ok(sys6(.sendto, fd, @intFromPtr(&msg), msg.len, 0x4000, 0, 0));
        var back: [4]u8 = undefined;
        var got: usize = 0;
        while (got < back.len) {
            const n = try ok(sys6(.recvfrom, fd, @intFromPtr(&back) + got, back.len - got, 0, 0, 0));
            if (n == 0) return error.EndOfStream;
            got += n;
        }
        try testing.expectEqualSlices(u8, &msg, &back);
    }
}

fn epollEcho(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1 | o_nonblock, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7300);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    const stop = try ok(sys(.eventfd2, 0, 0, 0, 0));
    defer _ = sys(.close, stop, 0, 0, 0);
    var server = try env.io.concurrent(epollServer, .{ listener, stop });
    var a = try env.io.concurrent(epollClient, .{ 7300, 'a' });
    var b = try env.io.concurrent(epollClient, .{ 7300, 'b' });
    var c = try env.io.concurrent(epollClient, .{ 7300, 'c' });
    a.await(env.io);
    b.await(env.io);
    c.await(env.io);
    const one: u64 = 1;
    _ = try ok(sys(.write, stop, @intFromPtr(&one), 8, 0));
    server.await(env.io);
}

test "system-call mode: an edge-triggered epoll loop serves three clients and is stopped through an eventfd" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, epollEcho, .{ .iterations = 100, .mode = .syscalls });
}

fn descriptorsAndCrash(env: *Env) !void {
    const p = try pipe2(0);
    const ev = try ok(sys(.eventfd2, 1, 0, 0, 0));
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    const pair = try socketPair(0);
    _ = try ok(sys(.write, pair[0], @intFromPtr("lost"), 4, 0));
    try env.crashAndReboot(.power_loss);
    // The process is gone, and its descriptors with it.
    var buf: [8]u8 = undefined;
    try testing.expectEqual(errOf(.BADF), sys(.read, pair[1], @intFromPtr(&buf), 8, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, pair[0], @intFromPtr(&buf), 8, 0));
    try testing.expectEqual(errOf(.BADF), sys(.read, fdu(p[0]), @intFromPtr(&buf), 8, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, fdu(p[1]), @intFromPtr(&buf), 8, 0));
    try testing.expectEqual(errOf(.BADF), sys(.read, ev, @intFromPtr(&buf), 8, 0));
    try testing.expectEqual(errOf(.BADF), sys(.epoll_wait, ep, @intFromPtr(&buf), 1, 0));
    // And a new one works.
    const q = try pipe2(0);
    _ = try ok(sys(.write, fdu(q[1]), @intFromPtr("z"), 1, 0));
    try testing.expectEqual(@as(usize, 1), try ok(sys(.read, fdu(q[0]), @intFromPtr(&buf), 8, 0)));
    // A new pair starts empty: nothing of the old one is in it.
    const fresh = try socketPair(o_nonblock);
    try testing.expectEqual(@as(isize, eagain), sys(.read, fresh[1], @intFromPtr(&buf), 8, 0));
}

test "system-call mode: pipes, eventfds and epoll sets do not outlive a crash" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, descriptorsAndCrash, .{ .iterations = 10, .mode = .syscalls });
}

// --- a pair of sockets (revision 118, `sysfd.zig`) -----------------------------------

const pollhup = 0x10;
const pollrdhup = 0x2000;

fn socketPair(flags: usize) ![2]usize {
    var fds: [2]i32 = undefined;
    _ = try ok(sys(.socketpair, 1, 1 | flags, 0, @intFromPtr(&fds))); // AF_UNIX, SOCK_STREAM
    return .{ fdu(fds[0]), fdu(fds[1]) };
}

/// What `poll` says of `fd` now, of everything it could say.
fn pollNow(fd: usize) !i16 {
    var p: PollFd = .{ .fd = @intCast(fd), .events = pollin | pollout | pollrdhup, .revents = 0 };
    _ = try ok(sys(.poll, @intFromPtr(&p), 1, 0, 0));
    return p.revents;
}

fn socketPairs(env: *Env) !void {
    const pair = try socketPair(0);
    const a = pair[0];
    const b = pair[1];
    var buf: [4096]u8 = undefined;

    // Each end reads what the other wrote, and neither its own.
    _ = try ok(sys(.write, a, @intFromPtr("to b"), 4, 0));
    _ = try ok(sys6(.sendto, b, @intFromPtr("to a!"), 5, 0x4000, 0, 0)); // MSG_NOSIGNAL
    try testing.expectEqual(@as(usize, 5), try ok(sys(.read, a, @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqualStrings("to a!", buf[0..5]);
    // A look leaves the bytes; a read takes them.
    try testing.expectEqual(@as(usize, 2), try ok(sys6(.recvfrom, b, @intFromPtr(&buf), 2, 2, 0, 0))); // MSG_PEEK
    try testing.expectEqualStrings("to", buf[0..2]);
    var pending: i32 = 0;
    _ = try ok(sys(.ioctl, b, 0x541B, @intFromPtr(&pending), 0)); // FIONREAD
    try testing.expectEqual(@as(i32, 4), pending);
    var name: [16]u8 = @splat(0xAA);
    var name_len: u32 = name.len;
    try testing.expectEqual(@as(usize, 4), try ok(sys6(.recvfrom, b, @intFromPtr(&buf), buf.len, 0, @intFromPtr(&name), @intFromPtr(&name_len))));
    try testing.expectEqualStrings("to b", buf[0..4]);
    try testing.expectEqual(@as(u32, 0), name_len);

    // It is a socket of the Unix domain, a stream, with no name.
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, a, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u32, 0o140000), std.mem.readInt(u32, st[24..28], .little) & 0o170000);
    var value: i32 = -1;
    var value_len: u32 = 4;
    _ = try ok(sys6(.getsockopt, a, 1, 3, @intFromPtr(&value), @intFromPtr(&value_len), 0)); // SO_TYPE
    try testing.expectEqual(@as(i32, 1), value);
    _ = try ok(sys6(.getsockopt, a, 1, 4, @intFromPtr(&value), @intFromPtr(&value_len), 0)); // SO_ERROR
    try testing.expectEqual(@as(i32, 0), value);
    name_len = name.len;
    _ = try ok(sys(.getpeername, a, @intFromPtr(&name), @intFromPtr(&name_len), 0));
    try testing.expectEqual(@as(u32, 2), name_len);
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, name[0..2], .little));
    try testing.expectEqual(errOf(.SPIPE), sys(.lseek, a, 0, 0, 0));
    // A pipe is not a socket.
    const p = try pipe2(0);
    try testing.expectEqual(errOf(.NOTSOCK), sys(.shutdown, fdu(p[0]), 1, 0, 0));
    _ = try ok(sys(.close, fdu(p[0]), 0, 0, 0));
    _ = try ok(sys(.close, fdu(p[1]), 0, 0, 0));

    // Nothing to read: a reader waits until the other end writes, and a
    // call that was told not to wait says so.
    try testing.expectEqual(@as(isize, eagain), sys6(.recvfrom, a, @intFromPtr(&buf), buf.len, 0x40 | 0x4000, 0, 0)); // MSG_DONTWAIT
    try testing.expectEqual(@as(i16, pollout), try pollNow(a));
    var other = try env.io.concurrent(writesLater, .{b});
    const before = try monotonicNs();
    try testing.expectEqual(@as(usize, 4), try ok(sys(.read, a, @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqualStrings("late", buf[0..4]);
    try testing.expect(try monotonicNs() - before >= 3 * std.time.ns_per_ms);
    other.await(env.io);

    // Non-blocking and full: a write takes what there is room for (no
    // all-or-nothing rule, unlike a pipe's), then says it would wait. The
    // end is writable again when the reader has made room.
    _ = try ok(sys(.fcntl, a, 4, o_rdwr | o_nonblock, 0));
    var block: [4096]u8 = undefined;
    for (&block, 0..) |*x, i| x.* = @truncate(i *% 37);
    var filled: usize = 0;
    while (true) {
        const rc = sys(.write, a, @intFromPtr(&block), 4000, 0);
        if (rc == eagain) break;
        filled += try ok(rc);
    }
    try testing.expectEqual(@as(usize, 65536), filled);
    try testing.expectEqual(@as(i16, 0), try pollNow(a));
    // That is at a quarter in use, as on Linux, and not a byte before.
    var read_back: usize = 0;
    const quarter = 65536 / 4;
    while (read_back < filled) {
        const stop: usize = if (read_back < filled - quarter - 1) filled - quarter - 1 else if (read_back == filled - quarter - 1) filled - quarter else filled;
        const n = try ok(sys(.read, b, @intFromPtr(&buf), @min(buf.len, stop - read_back), 0));
        for (buf[0..n], read_back..) |x, i| try testing.expectEqual(block[i % 4000], x);
        read_back += n;
        if (read_back == filled - quarter - 1) try testing.expectEqual(@as(i16, 0), try pollNow(a));
        if (read_back == filled - quarter) try testing.expectEqual(@as(i16, pollout), try pollNow(a));
    }

    // One end stops writing: the other reads what was sent and then the
    // end, and can still answer.
    _ = try ok(sys(.write, a, @intFromPtr("last"), 4, 0));
    _ = try ok(sys(.shutdown, a, 1, 0, 0)); // SHUT_WR
    try testing.expectEqual(@as(isize, epipe), sys(.write, a, @intFromPtr("x"), 1, 0));
    try testing.expectEqual(@as(i16, pollin | pollout | pollrdhup), try pollNow(b));
    try testing.expectEqual(@as(usize, 4), try ok(sys(.read, b, @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, b, @intFromPtr(&buf), buf.len, 0)));
    _ = try ok(sys(.write, b, @intFromPtr("answer"), 6, 0));
    try testing.expectEqual(@as(usize, 6), try ok(sys(.read, a, @intFromPtr(&buf), buf.len, 0)));

    // One end closes: the other reads the end and cannot write, and is
    // told so by `poll`.
    _ = try ok(sys(.close, b, 0, 0, 0));
    const revents = try pollNow(a);
    try testing.expect(revents & pollhup != 0 and revents & pollin != 0);
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, a, @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqual(@as(isize, epipe), sys(.write, a, @intFromPtr("x"), 1, 0));
    _ = try ok(sys(.close, a, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.read, a, @intFromPtr(&buf), 1, 0));

    // A duplicate keeps its end open: the other end sees no close until
    // the last is gone.
    const again = try socketPair(o_nonblock);
    const dup = try ok(sys(.dup, again[0], 0, 0, 0));
    _ = try ok(sys(.close, again[0], 0, 0, 0));
    try testing.expectEqual(@as(isize, eagain), sys(.read, again[1], @intFromPtr(&buf), buf.len, 0));
    _ = try ok(sys(.write, dup, @intFromPtr("dup"), 3, 0));
    try testing.expectEqual(@as(usize, 3), try ok(sys(.read, again[1], @intFromPtr(&buf), buf.len, 0)));
    _ = try ok(sys(.close, dup, 0, 0, 0));
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, again[1], @intFromPtr(&buf), buf.len, 0)));
    _ = try ok(sys(.close, again[1], 0, 0, 0));

    // One end stops reading: what was already sent is read, then the end;
    // the other end cannot write, and this one still can.
    const third = try socketPair(0);
    const iov = [_]Iovec2{ .{ .base = @intFromPtr("ke"), .len = 2 }, .{ .base = @intFromPtr("pt"), .len = 2 } };
    try testing.expectEqual(@as(usize, 4), try ok(sys(.writev, third[1], @intFromPtr(&iov), 2, 0)));
    _ = try ok(sys(.shutdown, third[0], 0, 0, 0)); // SHUT_RD
    var parts: [2][3]u8 = undefined;
    const into = [_]Iovec2{ .{ .base = @intFromPtr(&parts[0]), .len = 3 }, .{ .base = @intFromPtr(&parts[1]), .len = 3 } };
    try testing.expectEqual(@as(usize, 4), try ok(sys(.readv, third[0], @intFromPtr(&into), 2, 0)));
    try testing.expectEqualStrings("kep", &parts[0]);
    try testing.expectEqual(@as(u8, 't'), parts[1][0]);
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, third[0], @intFromPtr(&buf), buf.len, 0)));
    try testing.expectEqual(@as(isize, epipe), sys(.write, third[1], @intFromPtr("x"), 1, 0));
    _ = try ok(sys(.write, third[0], @intFromPtr("ok"), 2, 0));
    try testing.expectEqual(@as(usize, 2), try ok(sys(.read, third[1], @intFromPtr(&buf), buf.len, 0)));
    // Both ways at once, from the other end.
    _ = try ok(sys(.shutdown, third[1], 2, 0, 0)); // SHUT_RDWR
    try testing.expectEqual(@as(isize, epipe), sys(.write, third[0], @intFromPtr("x"), 1, 0));
    try testing.expectEqual(@as(usize, 0), try ok(sys(.read, third[1], @intFromPtr(&buf), buf.len, 0)));
    try testing.expect(try pollNow(third[0]) & pollhup != 0);
    try testing.expectEqual(errOf(.INVAL), sys(.shutdown, third[0], 3, 0, 0));
    _ = try ok(sys(.close, third[0], 0, 0, 0));
    _ = try ok(sys(.close, third[1], 0, 0, 0));

    // The Internet family has no pairs, on Linux either.
    var fds: [2]i32 = undefined;
    try testing.expectEqual(errOf(.OPNOTSUPP), sys(.socketpair, 2, 1, 0, @intFromPtr(&fds)));
}

test "system-call mode: a pair of sockets carries bytes both ways, and each end sees the other shut down and close" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, socketPairs, .{ .iterations = 20, .mode = .syscalls });
}

/// Echoes what it reads on `fd` until the other end stops writing.
fn pairEcho(fd: usize) void {
    var buf: [512]u8 = undefined;
    while (true) {
        const n = sys(.read, fd, @intFromPtr(&buf), buf.len, 0);
        if (n <= 0) break;
        var sent: usize = 0;
        while (sent < @as(usize, @intCast(n))) {
            const rc = sys(.write, fd, @intFromPtr(&buf) + sent, @as(usize, @intCast(n)) - sent, 0);
            if (rc <= 0) return;
            sent += @intCast(rc);
        }
    }
    _ = sys(.shutdown, fd, 1, 0, 0);
}

/// An event loop's side of a pair: edge-triggered, non-blocking, with
/// more to send than the pair holds.
fn pairInEpoll(env: *Env) !void {
    const pair = try socketPair(o_nonblock);
    const mine = pair[0];
    _ = try ok(sys(.fcntl, pair[1], 4, o_rdwr, 0));
    var echo = try env.io.concurrent(pairEcho, .{pair[1]});
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    try testing.expectEqual(@as(isize, 0), epollAdd(ep, 1, mine, epollin | epollout | pollrdhup | epollet, 7));

    // Not on the task's stack: it is smaller than this.
    const memory = try std.heap.page_allocator.alloc(u8, 400_000);
    defer std.heap.page_allocator.free(memory);
    const out = memory[0..200_000];
    const back = memory[200_000..];
    for (out, 0..) |*x, i| x.* = @truncate(i *% 131 +% i / 251);
    var sent: usize = 0;
    var got: usize = 0;
    var ended = false;
    var events: [4]EpollEvent = undefined;
    var rounds: usize = 0;
    while (!ended) : (rounds += 1) {
        try testing.expect(rounds < 10_000);
        const n = try epollWait(ep, &events, -1);
        try testing.expectEqual(@as(usize, 1), n);
        try testing.expectEqual(@as(u64, 7), events[0].data);
        // Until each would wait: an edge is not given twice.
        while (sent < out.len) {
            const rc = sys(.write, mine, @intFromPtr(out.ptr) + sent, out.len - sent, 0);
            if (rc == eagain) break;
            sent += try ok(rc);
            if (sent == out.len) _ = try ok(sys(.shutdown, mine, 1, 0, 0));
        }
        while (true) {
            const rc = sys(.read, mine, @intFromPtr(back.ptr) + got, back.len - got, 0);
            if (rc == eagain) break;
            if (try ok(rc) == 0) {
                ended = true;
                break;
            }
            got += @intCast(rc);
        }
    }
    try testing.expectEqual(out.len, got);
    try testing.expectEqualSlices(u8, out, back);
    echo.await(env.io);
    _ = try ok(sys(.close, mine, 0, 0, 0));
    _ = try ok(sys(.close, pair[1], 0, 0, 0));
    _ = try ok(sys(.close, ep, 0, 0, 0));
}

test "system-call mode: an edge-triggered epoll loop sends more through a pair of sockets than it holds and reads it all back" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, pairInEpoll, .{ .iterations = 30, .mode = .syscalls });
}

fn pairsOfDatagrams(env: *Env) !void {
    _ = env;
    var fds: [2]i32 = undefined;
    _ = sys(.socketpair, 1, 2, 0, @intFromPtr(&fds)); // SOCK_DGRAM: not emulated
}

test "system-call mode: a pair of datagram sockets is still a stray call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, pairsOfDatagrams, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- sendmsg and recvmsg (revision 120) -------------------------------------------

const Msghdr = extern struct {
    name: usize = 0,
    namelen: u32 = 0,
    iov: usize = 0,
    iovlen: usize = 0,
    control: usize = 0,
    controllen: usize = 0,
    flags: u32 = 0xdead,
};
const msg_trunc_flag = 0x20;

fn vec(bytes: []const u8) Iovec2 {
    return .{ .base = @intFromPtr(bytes.ptr), .len = bytes.len };
}

/// Reads four bytes with `recvmsg` and answers them with `sendmsg`, the
/// answer in three pieces.
fn messageEchoServer(listener: usize) void {
    messageEchoOnce(listener) catch |err| std.debug.panic("message echo server: {s}", .{@errorName(err)});
}

fn messageEchoOnce(listener: usize) !void {
    const conn = try ok(sys(.accept, listener, 0, 0, 0));
    defer _ = sys(.close, conn, 0, 0, 0);
    var buf: [8]u8 = undefined;
    var got: usize = 0;
    while (got < 4) {
        const into = [_]Iovec2{vec(buf[got..])};
        var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = 1 };
        const n = try ok(sys(.recvmsg, conn, @intFromPtr(&msg), 0, 0));
        if (n == 0) break;
        got += n;
    }
    try testing.expectEqual(@as(usize, 4), got);
    const out = [_]Iovec2{ vec(buf[0..1]), vec(""), vec(buf[1..3]), vec(buf[3..4]) };
    const msg: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(@as(usize, 4), try ok(sys(.sendmsg, conn, @intFromPtr(&msg), 0x4000, 0))); // MSG_NOSIGNAL
}

fn streamMessages(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    const bound = sockaddr(.{ 0, 0, 0, 0 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&bound), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    var server = try env.io.concurrent(messageEchoServer, .{listener});
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    const to = sockaddr(.{ 127, 0, 0, 1 }, 7100);
    _ = try ok(sys(.connect, client, @intFromPtr(&to), @sizeOf(SockaddrIn), 0));

    // Nothing has come yet, and this one call does not wait for it.
    var buf: [16]u8 = undefined;
    var name: SockaddrIn = undefined;
    var control: [32]u8 = undefined;
    const into = [_]Iovec2{ vec(buf[0..3]), vec(buf[3..]) };
    var msg: Msghdr = .{ .name = @intFromPtr(&name), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&into), .iovlen = 2, .control = @intFromPtr(&control), .controllen = control.len };
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, client, @intFromPtr(&msg), 0x40, 0)); // MSG_DONTWAIT
    try testing.expectEqual(@as(u32, 0xdead), msg.flags); // a failed call leaves the header alone

    // A stream takes the address in the header and ignores it, as TCP does.
    const elsewhere = sockaddr(.{ 127, 0, 0, 1 }, 1);
    const out = [_]Iovec2{ vec("pi"), vec("n"), vec("g") };
    const send: Msghdr = .{ .name = @intFromPtr(&elsewhere), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(@as(usize, 4), try ok(sys(.sendmsg, client, @intFromPtr(&send), 0, 0)));

    var got: usize = 0;
    while (got < 4) {
        const rest = [_]Iovec2{ vec(buf[got..@max(got, 3)]), vec(buf[@max(got, 3)..]) };
        msg.iov = @intFromPtr(&rest);
        msg.namelen = @sizeOf(SockaddrIn);
        msg.controllen = control.len;
        const n = try ok(sys(.recvmsg, client, @intFromPtr(&msg), 0x4000_0000, 0)); // MSG_CMSG_CLOEXEC
        if (n == 0) break;
        got += n;
        // A stream names no sender; nothing came beside the bytes; the
        // flag asked for is reported back, as Linux's (revision 158).
        try testing.expectEqual(@as(u32, 0), msg.namelen);
        try testing.expectEqual(@as(usize, 0), msg.controllen);
        try testing.expectEqual(@as(u32, 0x4000_0000), msg.flags);
    }
    try testing.expectEqualStrings("ping", buf[0..got]);
    server.await(env.io);
    // The server closed: the end, as a message of no bytes.
    msg.iov = @intFromPtr(&into);
    try testing.expectEqual(@as(isize, 0), sys(.recvmsg, client, @intFromPtr(&msg), 0, 0));
    try testing.expectEqual(@as(u32, 0), msg.flags);
    // A length below zero for the address is refused before anything.
    msg.namelen = 0x8000_0000;
    try testing.expectEqual(errOf(.INVAL), sys(.recvmsg, client, @intFromPtr(&msg), 0, 0));
    var bad = send;
    bad.namelen = 0x8000_0000;
    try testing.expectEqual(errOf(.INVAL), sys(.sendmsg, client, @intFromPtr(&bad), 0, 0));
    // Ancillary data that is not there.
    bad = .{ .iov = @intFromPtr(&out), .iovlen = out.len, .controllen = 16 };
    try testing.expectEqual(errOf(.FAULT), sys(.sendmsg, client, @intFromPtr(&bad), 0, 0));
    // A stream that is not connected says so to a message of no bytes too.
    const fresh = try ok(sys(.socket, 2, 1, 0, 0));
    bad = .{ .control = @intFromPtr(&control) };
    try testing.expectEqual(errOf(.PIPE), sys(.sendmsg, fresh, @intFromPtr(&bad), 0x4000, 0));
    bad = .{ .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(errOf(.PIPE), sys(.sendmsg, fresh, @intFromPtr(&bad), 0x4000, 0));
    _ = sys(.close, fresh, 0, 0, 0);
    try testing.expectEqual(errOf(.INVAL), sys(.writev, client, @intFromPtr(&out), 1025, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.readv, client, @intFromPtr(&into), 1025, 0));

    // The header's own errors.
    try testing.expectEqual(errOf(.FAULT), sys(.sendmsg, client, 0, 0, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.recvmsg, client, 0, 0, 0));
    const many: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = 1025 };
    try testing.expectEqual(errOf(.MSGSIZE), sys(.sendmsg, client, @intFromPtr(&many), 0, 0));
    try testing.expectEqual(errOf(.MSGSIZE), sys(.recvmsg, client, @intFromPtr(&many), 0, 0));
    _ = sys(.close, client, 0, 0, 0);
    _ = sys(.close, listener, 0, 0, 0);
    try testing.expectEqual(errOf(.BADF), sys(.sendmsg, client, @intFromPtr(&send), 0, 0));
}

fn datagramMessages(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    const b = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, a, 0, 0, 0);
    defer _ = sys(.close, b, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9200);
    _ = try ok(sys(.bind, b, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));

    // Three pieces are one datagram, to the address in the header.
    const out = [_]Iovec2{ vec("hel"), vec(""), vec("lo, "), vec("world") };
    var send: Msghdr = .{ .name = @intFromPtr(&at), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(@as(usize, 12), try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0)));
    var mine: SockaddrIn = undefined;
    var mine_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, a, @intFromPtr(&mine), @intFromPtr(&mine_len), 0));

    // It arrives spread over the reader's pieces, with its sender.
    var buf: [32]u8 = @splat('.');
    var from: SockaddrIn = undefined;
    var control: [32]u8 = undefined;
    const into = [_]Iovec2{ vec(buf[0..2]), vec(buf[2..2]), vec(buf[2..9]), vec(buf[9..]) };
    var msg: Msghdr = .{ .name = @intFromPtr(&from), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&into), .iovlen = into.len, .control = @intFromPtr(&control), .controllen = control.len };
    try testing.expectEqual(@as(usize, 12), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqualStrings("hello, world.", buf[0..13]);
    try testing.expectEqual(@as(u32, @sizeOf(SockaddrIn)), msg.namelen);
    try testing.expectEqual(mine.port_be, from.port_be);
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, from.addr);
    try testing.expectEqual(@as(u32, 0), msg.flags);
    try testing.expectEqual(@as(usize, 0), msg.controllen);

    // Nothing more: one call that does not wait says so.
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, b, @intFromPtr(&msg), 0x40, 0));

    // One that does not fit is cut, the rest is lost, and the header says
    // so: over several pieces, and over one.
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    buf = @splat('.');
    const short = [_]Iovec2{ vec(buf[0..3]), vec(buf[3..7]) };
    msg = .{ .iov = @intFromPtr(&short), .iovlen = 2 };
    try testing.expectEqual(@as(usize, 7), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqualStrings("hello, .", buf[0..8]);
    try testing.expectEqual(@as(u32, msg_trunc_flag), msg.flags);
    msg = .{ .iov = @intFromPtr(&short), .iovlen = 1 };
    try testing.expectEqual(@as(usize, 3), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqual(@as(u32, msg_trunc_flag), msg.flags);

    // A message of no pieces is an empty datagram, which is received as
    // one; a `writev` of nothing sends nothing.
    send.iovlen = 0;
    try testing.expectEqual(@as(usize, 0), try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0)));
    try testing.expectEqual(@as(usize, 0), try ok(sys(.writev, a, @intFromPtr(&out), 0, 0)));
    msg = .{ .name = @intFromPtr(&from), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&into), .iovlen = into.len };
    try testing.expectEqual(@as(usize, 0), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqual(@as(u32, 0), msg.flags);
    try testing.expectEqual(mine.port_be, from.port_be);
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, b, @intFromPtr(&msg), 0x40, 0));
    // A reader with no room takes a datagram all the same, and loses it.
    send.iovlen = out.len;
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    msg = .{};
    try testing.expectEqual(@as(usize, 0), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqual(@as(u32, msg_trunc_flag), msg.flags);
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, b, @intFromPtr(&msg), 0x40, 0));

    // A connected socket needs no address, and `writev` and `readv` deal
    // in whole datagrams too.
    _ = try ok(sys(.connect, a, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    send = .{ .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(@as(usize, 12), try ok(sys(.sendmsg, a, @intFromPtr(&send), 0x40, 0)));
    try testing.expectEqual(@as(usize, 12), try ok(sys(.writev, a, @intFromPtr(&out), out.len, 0)));
    buf = @splat('.');
    try testing.expectEqual(@as(usize, 12), try ok(sys(.readv, b, @intFromPtr(&into), into.len, 0)));
    try testing.expectEqualStrings("hello, world.", buf[0..13]);
    buf = @splat('.');
    try testing.expectEqual(@as(usize, 7), try ok(sys(.readv, b, @intFromPtr(&short), 2, 0)));
    try testing.expectEqualStrings("hello, .", buf[0..8]);
    try testing.expectEqual(errOf(.AGAIN), sys6(.recvfrom, b, @intFromPtr(&buf), buf.len, 0x40, 0, 0));

    // Without a place for the sender, its length is left as it was.
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    msg = .{ .namelen = 99, .iov = @intFromPtr(&into), .iovlen = into.len };
    try testing.expectEqual(@as(usize, 12), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqual(@as(u32, 99), msg.namelen);
    // A place and no length, or a length and no place, is no address: the
    // connected peer gets it.
    send = .{ .name = @intFromPtr(&at), .iov = @intFromPtr(&out), .iovlen = out.len };
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    send = .{ .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = out.len };
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    try testing.expectEqual(@as(usize, 12), try ok(sys(.readv, b, @intFromPtr(&into), into.len, 0)));
    try testing.expectEqual(@as(usize, 12), try ok(sys(.readv, b, @intFromPtr(&into), into.len, 0)));
    // Exactly as much in pieces as is put together (4096 bytes).
    const half: [2048]u8 = @splat('h');
    const halves = [_]Iovec2{ vec(&half), vec(&half) };
    send = .{ .iov = @intFromPtr(&halves), .iovlen = 2 };
    try testing.expectEqual(@as(usize, 4096), try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0)));
    var big: [5000]u8 = undefined;
    const two = [_]Iovec2{ vec(big[0..1]), vec(big[1..]) };
    msg = .{ .iov = @intFromPtr(&two), .iovlen = 2 };
    try testing.expectEqual(@as(usize, 4096), try ok(sys(.recvmsg, b, @intFromPtr(&msg), 0, 0)));
    try testing.expectEqual(@as(u32, 0), msg.flags);
    for (big[0..4096]) |x| try testing.expectEqual(@as(u8, 'h'), x);
    // A piece with nowhere to go: nothing waits, so it would wait; with a
    // datagram there, the datagram is taken and the call faults.
    const nowhere = [_]Iovec2{ vec(big[0..1]), .{ .base = 0, .len = 8 } };
    msg = .{ .iov = @intFromPtr(&nowhere), .iovlen = 2 };
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, b, @intFromPtr(&msg), 0x40, 0));
    _ = try ok(sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.recvmsg, b, @intFromPtr(&msg), 0, 0));
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, b, @intFromPtr(&msg), 0x40, 0));
    send = .{ .iov = @intFromPtr(&nowhere), .iovlen = 2 };
    try testing.expectEqual(errOf(.FAULT), sys(.sendmsg, a, @intFromPtr(&send), 0, 0));

    // An address of another family is refused as `sendto` refuses it.
    var unix: SockaddrIn = at;
    unix.family = 1;
    send = .{ .name = @intFromPtr(&unix), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.sendmsg, a, @intFromPtr(&send), 0, 0));
}

fn pairMessages(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    defer _ = sys(.close, pair[0], 0, 0, 0);
    defer _ = sys(.close, pair[1], 0, 0, 0);
    var buf: [16]u8 = @splat('.');
    var name: SockaddrIn = undefined;
    var control: [32]u8 = undefined;
    const into = [_]Iovec2{ vec(buf[0..2]), vec(buf[2..]) };
    var msg: Msghdr = .{ .name = @intFromPtr(&name), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&into), .iovlen = 2, .control = @intFromPtr(&control), .controllen = control.len };
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, pair[1], @intFromPtr(&msg), 0x40, 0));
    const out = [_]Iovec2{ vec("qu"), vec("est"), vec("ion") };
    var send: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = out.len };
    try testing.expectEqual(@as(usize, 8), try ok(sys(.sendmsg, pair[0], @intFromPtr(&send), 0x4000 | 0x40, 0)));
    try testing.expectEqual(@as(usize, 8), try ok(sys(.recvmsg, pair[1], @intFromPtr(&msg), 0x4000_0000, 0)));
    try testing.expectEqualStrings("question.", buf[0..9]);
    try testing.expectEqual(@as(u32, 0), msg.namelen);
    try testing.expectEqual(@as(usize, 0), msg.controllen);
    try testing.expectEqual(@as(u32, 0x4000_0000), msg.flags); // MSG_CMSG_CLOEXEC, back
    // A pair is connected: a message cannot name another destination.
    send.name = @intFromPtr(&name);
    send.namelen = @sizeOf(SockaddrIn);
    try testing.expectEqual(errOf(.ISCONN), sys(.sendmsg, pair[0], @intFromPtr(&send), 0, 0));
    // A full pair takes what fits of a message that does not wait.
    const block: [4000]u8 = @splat('x');
    const blocks = [_]Iovec2{ vec(&block), vec(&block) };
    send = .{ .iov = @intFromPtr(&blocks), .iovlen = 2 };
    var filled: usize = 0;
    while (true) {
        const rc = sys(.sendmsg, pair[0], @intFromPtr(&send), 0x40, 0);
        if (rc == errOf(.AGAIN)) break;
        const n = try ok(rc);
        filled += n;
        if (n < 8000) break;
    }
    try testing.expectEqual(@as(usize, 65536), filled);
    try testing.expectEqual(errOf(.AGAIN), sys(.sendmsg, pair[0], @intFromPtr(&send), 0x40, 0));
    // The end, after a shutdown, as a message of no bytes; and no more out.
    _ = try ok(sys(.shutdown, pair[1], 2, 0, 0));
    try testing.expectEqual(@as(isize, 0), sys(.recvmsg, pair[0], @intFromPtr(&msg), 0, 0));
    try testing.expectEqual(errOf(.PIPE), sys(.sendmsg, pair[0], @intFromPtr(&send), 0x4000, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.sendmsg, pair[0], 0, 0, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.recvmsg, pair[0], 0, 0, 0));
    // A pipe is no socket.
    var fds: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    try testing.expectEqual(errOf(.NOTSOCK), sys(.sendmsg, fdu(fds[1]), @intFromPtr(&send), 0, 0));
    try testing.expectEqual(errOf(.NOTSOCK), sys(.recvmsg, fdu(fds[0]), @intFromPtr(&msg), 0, 0));
    _ = sys(.close, fdu(fds[0]), 0, 0, 0);
    _ = sys(.close, fdu(fds[1]), 0, 0, 0);
}

test "system-call mode: sendmsg and recvmsg, on a stream, on datagrams and on a pair" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, streamMessages, .{ .iterations = 100, .mode = .syscalls });
    try tardis.check(gpa, datagramMessages, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
    try tardis.check(gpa, pairMessages, .{ .iterations = 20, .mode = .syscalls });
}

/// A descriptor to pass (`SCM_RIGHTS`), through a pair and through a socket.
fn passesDescriptor(fd: usize) void {
    const Control = extern struct { len: usize = 20, level: i32 = 1, kind: i32 = 1, fd: i32 = 0 };
    const control: Control = .{};
    const out = [_]Iovec2{vec("x")};
    const msg: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&control), .controllen = 20 };
    _ = sys(.sendmsg, fd, @intFromPtr(&msg), 0, 0);
}

fn passesThroughPair(env: *Env) !void {
    _ = env;
    passesDescriptor((try socketPair(0))[0]);
}

/// A datagram of 4098 bytes in two pieces: more than is put together.
fn longGatheredDatagram(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9300);
    const block: [2049]u8 = @splat('x');
    const out = [_]Iovec2{ vec(&block), vec(&block) };
    const msg: Msghdr = .{ .name = @intFromPtr(&at), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = 2 };
    _ = sys(.sendmsg, a, @intFromPtr(&msg), 0, 0);
}

fn peeksAtSocketMessage(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(a);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9301);
    _ = try ok(sys(.bind, a, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    var buf: [4]u8 = undefined;
    const into = [_]Iovec2{vec(&buf)};
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = 1 };
    try testing.expectEqual(errOf(.AGAIN), sys(.recvmsg, a, @intFromPtr(&msg), 2 | 0x40, 0)); // MSG_PEEK, MSG_DONTWAIT
}

fn sendsMore(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9302);
    const out = [_]Iovec2{vec("x")};
    const msg: Msghdr = .{ .name = @intFromPtr(&at), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = 1 };
    _ = sys(.sendmsg, a, @intFromPtr(&msg), 0x8000, 0); // MSG_MORE
}

fn peeksAtMessage(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    var buf: [4]u8 = undefined;
    const into = [_]Iovec2{vec(&buf)};
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = 1 };
    _ = sys(.recvmsg, pair[0], @intFromPtr(&msg), 2, 0); // MSG_PEEK
}

test "system-call mode: a message with a descriptor in it, a long datagram in pieces and a look at a pair's message are still stray calls" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    inline for (.{ passesThroughPair, longGatheredDatagram, peeksAtMessage, sendsMore }) |body| {
        try testing.expectError(error.StraySyscall, tardis.check(gpa, body, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
    }
    // A look at an IPv4 socket's message is answered (revision 144): with
    // nothing there, and asked not to wait, `EAGAIN`.
    try tardis.check(gpa, peeksAtSocketMessage, .{ .iterations = 1, .mode = .syscalls });
}

// --- hard links and open-file-description locks (revision 122) -----------------------

fn readWhole(path: [*:0]const u8, buf: []u8) ![]u8 {
    const fd = try open(path, o_rdonly);
    defer close(fd);
    // A read may be short (the simulator says so at times): to the end.
    var got: usize = 0;
    while (got < buf.len) {
        const n = try ok(sys(.read, fd, @intFromPtr(buf.ptr) + got, buf.len - got, 0));
        if (n == 0) break;
        got += n;
    }
    return buf[0..got];
}

const at_cwd: usize = @bitCast(@as(isize, -100));

fn hardLinks(env: *Env) !void {
    _ = env;
    const f = try open("first", o_creat | o_wronly);
    try writeAll(f, "linked");
    // `link`: a second name for the same file.
    _ = try ok(sys(.link, @intFromPtr("first"), @intFromPtr("second"), 0, 0));
    try writeAll(f, " twice");
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("linked twice", try readWhole("second", &buf));
    // The first name can go; the file stays under the second.
    _ = try ok(sys(.unlink, @intFromPtr("first"), 0, 0, 0));
    try testing.expectEqualStrings("linked twice", try readWhole("second", &buf));
    // `AT_EMPTY_PATH`: the file a descriptor is open on.
    _ = try ok(sys6(.linkat, f, @intFromPtr(""), at_cwd, @intFromPtr("third"), 0x1000, 0));
    try testing.expectEqualStrings("linked twice", try readWhole("third", &buf));
    try testing.expectEqual(errOf(.NOENT), sys6(.linkat, f, @intFromPtr(""), at_cwd, @intFromPtr("fourth"), 0, 0));
    close(f);
    // Relative to a directory descriptor.
    _ = try ok(sys(.mkdir, @intFromPtr("d"), 0o755, 0, 0));
    const d = try open("d", o_rdonly | o_directory);
    defer close(d);
    _ = try ok(sys6(.linkat, at_cwd, @intFromPtr("second"), d, @intFromPtr("inside"), 0, 0));
    try testing.expectEqualStrings("linked twice", try readWhole("d/inside", &buf));
    _ = try ok(sys6(.linkat, d, @intFromPtr("inside"), at_cwd, @intFromPtr("back"), 0, 0));
    try testing.expectEqualStrings("linked twice", try readWhole("back", &buf));
    // What Linux refuses.
    try testing.expectEqual(errOf(.EXIST), sys(.link, @intFromPtr("second"), @intFromPtr("third"), 0, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.link, @intFromPtr("missing"), @intFromPtr("fifth"), 0, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.link, @intFromPtr("second"), @intFromPtr("nowhere/fifth"), 0, 0));
    try testing.expectEqual(errOf(.PERM), sys(.link, @intFromPtr("d"), @intFromPtr("dir2"), 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys6(.linkat, at_cwd, @intFromPtr("second"), at_cwd, @intFromPtr("sixth"), 0x1, 0));
    // A directory by descriptor; a file whose last name is gone.
    try testing.expectEqual(errOf(.PERM), sys6(.linkat, d, @intFromPtr(""), at_cwd, @intFromPtr("dir3"), 0x1000, 0));
    const gone = try open("gone", o_creat | o_wronly);
    defer close(gone);
    _ = try ok(sys(.unlink, @intFromPtr("gone"), 0, 0, 0));
    try testing.expectEqual(errOf(.NOENT), sys6(.linkat, gone, @intFromPtr(""), at_cwd, @intFromPtr("back_again"), 0x1000, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.access, @intFromPtr("back_again"), 0, 0, 0));
}

const Flock = extern struct { type: i16, whence: i16 = 0, start: i64, len: i64, pid: i32 = 0 };
const f_rdlck = 0;
const f_wrlck = 1;
const f_unlck = 2;
const f_ofd_getlk = 36;
const f_ofd_setlk = 37;
const f_ofd_setlkw = 38;

fn lockRange(fd: usize, cmd: usize, kind: i16, start: i64, len: i64) isize {
    var fl: Flock = .{ .type = kind, .start = start, .len = len };
    return sys(.fcntl, fd, cmd, @intFromPtr(&fl), 0);
}

fn ofdLocks(env: *Env) !void {
    _ = env;
    const a = try open("wal", o_creat | o_rdwr);
    defer close(a);
    try writeAll(a, "0123456789abcdefghij");
    const b = try open("wal", o_rdwr);
    defer close(b);
    // One open file locks bytes 0 to 9 for writing; another, opened on
    // the same file by the same process, is refused any of them.
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 10));
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_rdlck, 5, 1));
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_wrlck, 9, 0));
    // What is in the way, and that no process holds it.
    var fl: Flock = .{ .type = f_rdlck, .start = 5, .len = 1 };
    _ = try ok(sys(.fcntl, b, f_ofd_getlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(@as(i16, f_wrlck), fl.type);
    try testing.expectEqual(@as(i64, 0), fl.start);
    try testing.expectEqual(@as(i64, 10), fl.len);
    try testing.expectEqual(@as(i32, -1), fl.pid);
    fl = .{ .type = f_wrlck, .start = 10, .len = 0 };
    _ = try ok(sys(.fcntl, b, f_ofd_getlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(@as(i16, f_unlck), fl.type);
    // Read locks share; a write lock does not.
    _ = try ok(lockRange(b, f_ofd_setlk, f_rdlck, 10, 10));
    _ = try ok(lockRange(a, f_ofd_setlk, f_rdlck, 12, 1));
    try testing.expectEqual(errOf(.AGAIN), lockRange(a, f_ofd_setlk, f_wrlck, 15, 1));
    fl = .{ .type = f_wrlck, .start = 15, .len = 1 };
    _ = try ok(sys(.fcntl, a, f_ofd_getlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(@as(i16, f_rdlck), fl.type);
    try testing.expectEqual(@as(i64, 10), fl.start);
    try testing.expectEqual(@as(i64, 10), fl.len);
    // A duplicate is the same open file: its own locks are no obstacle.
    const a2 = try ok(sys(.dup, a, 0, 0, 0));
    _ = try ok(lockRange(a2, f_ofd_setlk, f_wrlck, 2, 3));
    // Unlocking the middle of a range leaves both sides locked.
    _ = try ok(lockRange(a, f_ofd_setlk, f_unlck, 3, 1));
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 3, 1));
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_wrlck, 2, 1));
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_wrlck, 4, 1));
    // From the end of the file (20 bytes): byte 0.
    var from_end: Flock = .{ .type = f_wrlck, .whence = 2, .start = -20, .len = 1 };
    try testing.expectEqual(errOf(.AGAIN), sys(.fcntl, b, f_ofd_setlk, @intFromPtr(&from_end), 0));
    // From the position: byte 0 too, after a seek there.
    _ = try ok(sys(.lseek, b, 0, 0, 0));
    var from_here: Flock = .{ .type = f_wrlck, .whence = 1, .start = 0, .len = 1 };
    try testing.expectEqual(errOf(.AGAIN), sys(.fcntl, b, f_ofd_setlk, @intFromPtr(&from_here), 0));
    // Closing the duplicate keeps them: the open file is still open.
    close(a2);
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_wrlck, 2, 1));
    // Everything this open file holds, at once; then the other may.
    _ = try ok(lockRange(a, f_ofd_setlk, f_unlck, 0, 0));
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 0, 3));
    // A range given backwards: bytes 10 and 11, under b's read lock.
    _ = try ok(lockRange(a, f_ofd_setlk, f_rdlck, 12, -2));
    try testing.expectEqual(errOf(.AGAIN), lockRange(a, f_ofd_setlk, f_wrlck, 12, -2));
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 22, -2)); // past the end is fine
    // A lock that changes kind over part of its range: b's read lock on
    // 10..19 becomes a write lock on 15, and a's read lock on 10..11 is
    // no obstacle there.
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 15, 1));
    try testing.expectEqual(errOf(.AGAIN), lockRange(a, f_ofd_setlk, f_rdlck, 15, 1));
    _ = try ok(lockRange(a, f_ofd_setlk, f_rdlck, 16, 1));
    // What Linux refuses.
    fl = .{ .type = f_wrlck, .start = 0, .len = 1, .pid = 7 };
    try testing.expectEqual(errOf(.INVAL), sys(.fcntl, a, f_ofd_setlk, @intFromPtr(&fl), 0));
    fl = .{ .type = f_unlck, .start = 0, .len = 1 };
    try testing.expectEqual(errOf(.INVAL), sys(.fcntl, a, f_ofd_getlk, @intFromPtr(&fl), 0));
    fl = .{ .type = 9, .start = 0, .len = 1 };
    try testing.expectEqual(errOf(.INVAL), sys(.fcntl, a, f_ofd_setlk, @intFromPtr(&fl), 0));
    fl = .{ .type = f_wrlck, .whence = 7, .start = 0, .len = 1 };
    try testing.expectEqual(errOf(.INVAL), sys(.fcntl, a, f_ofd_setlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(errOf(.INVAL), lockRange(a, f_ofd_setlk, f_wrlck, -1, 1));
    try testing.expectEqual(errOf(.INVAL), lockRange(a, f_ofd_setlk, f_wrlck, -10, 5));
    try testing.expectEqual(errOf(.INVAL), lockRange(a, f_ofd_setlk, f_wrlck, -1, -1));
    try testing.expectEqual(errOf(.INVAL), lockRange(a, f_ofd_setlk, f_wrlck, 0, -1));
    // The last byte may be the largest offset, and not past it.
    const max = std.math.maxInt(i64);
    try testing.expectEqual(errOf(.OVERFLOW), lockRange(a, f_ofd_setlk, f_wrlck, max, 2));
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 1000, max - 1000 + 1));
    _ = try ok(lockRange(a, f_ofd_setlk, f_unlck, 1000, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.fcntl, a, f_ofd_setlk, 0, 0));
    const ro = try open("wal", o_rdonly);
    defer close(ro);
    try testing.expectEqual(errOf(.BADF), lockRange(ro, f_ofd_setlk, f_wrlck, 30, 1));
    _ = try ok(lockRange(ro, f_ofd_setlk, f_rdlck, 30, 1));
    const wo = try open("wal", o_wronly);
    defer close(wo);
    try testing.expectEqual(errOf(.BADF), lockRange(wo, f_ofd_setlk, f_rdlck, 40, 1));
    // A POSIX record lock is in the way of the open files' locks
    // (revision 164; until then it was granted whatever was locked).
    try testing.expectEqual(errOf(.AGAIN), lockRange(wo, 6, f_wrlck, 0, 0)); // F_SETLK
}

var waiter_result: isize = 1;
var waiter_at: u64 = 0;

fn lockWaiter(fd: usize) void {
    waiter_result = lockRange(fd, f_ofd_setlkw, f_wrlck, 0, 1);
    waiter_at = monotonicNs() catch 0;
}

fn ofdWaits(env: *Env) !void {
    const a = try open("wal", o_creat | o_rdwr);
    const c = try open("wal", o_rdwr);
    defer close(c);
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 1));
    waiter_result = 1;
    var waiter = try env.io.concurrent(lockWaiter, .{c});
    const before = try monotonicNs();
    const ts: Timespec = .{ .sec = 0, .nsec = 3 * std.time.ns_per_ms };
    _ = try ok(sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0));
    try testing.expectEqual(@as(isize, 1), waiter_result); // still waiting
    // Closing the last descriptor of the open file lets it go.
    close(a);
    waiter.await(env.io);
    try testing.expectEqual(@as(isize, 0), waiter_result);
    try testing.expect(waiter_at >= before + 3 * std.time.ns_per_ms);
}

/// Records locked one after another, as a log's writer does: they join
/// into one range, so there is no end to how many.
fn ofdRecords(env: *Env) !void {
    _ = env;
    const a = try open("wal", o_creat | o_rdwr);
    const b = try open("wal", o_rdwr);
    defer close(b);
    // Through a duplicate, closed first: the locks stay with the open
    // file until its last descriptor closes.
    const a2 = try ok(sys(.dup, a, 0, 0, 0));
    var i: i64 = 0;
    while (i < 300) : (i += 1) _ = try ok(lockRange(a2, f_ofd_setlk, f_wrlck, i * 10, 10));
    var fl: Flock = .{ .type = f_rdlck, .start = 1500, .len = 1 };
    _ = try ok(sys(.fcntl, b, f_ofd_getlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(@as(i16, f_wrlck), fl.type);
    try testing.expectEqual(@as(i64, 0), fl.start);
    try testing.expectEqual(@as(i64, 3000), fl.len);
    close(a);
    try testing.expectEqual(errOf(.AGAIN), lockRange(b, f_ofd_setlk, f_rdlck, 2999, 1));
    close(a2);
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 0, 0));
}

fn unlocksAfter(fd: usize) void {
    const ts: Timespec = .{ .sec = 0, .nsec = 2 * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
    _ = lockRange(fd, f_ofd_setlk, f_unlck, 0, 0);
}

fn closesAndReopens(fd: usize) void {
    const ts: Timespec = .{ .sec = 0, .nsec = 2 * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
    close(fd);
    // The number, and the handle under it, may be the next open's.
    reopened = open("other", o_creat | o_rdwr) catch 0;
}

var reopened: usize = 0;

fn ofdWaitEnds(env: *Env) !void {
    const a = try open("wal", o_creat | o_rdwr);
    defer close(a);
    const c = try open("wal", o_rdwr);
    defer close(c);
    // The holder unlocks: the waiter has it.
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 1));
    var unlocker = try env.io.concurrent(unlocksAfter, .{a});
    try testing.expectEqual(@as(isize, 0), lockRange(c, f_ofd_setlkw, f_wrlck, 0, 1));
    unlocker.await(env.io);
    try testing.expectEqual(errOf(.AGAIN), lockRange(a, f_ofd_setlk, f_rdlck, 0, 1));
    _ = try ok(lockRange(c, f_ofd_setlk, f_unlck, 0, 0));
    // The waiter's file is closed under it, and another open may take its
    // number: it comes back with nothing held, by either.
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 1));
    const d = try open("wal", o_rdwr);
    var closer = try env.io.concurrent(closesAndReopens, .{d});
    var unlocker2 = try env.io.concurrent(unlocksAfter, .{a});
    try testing.expectEqual(@as(isize, 0), lockRange(d, f_ofd_setlkw, f_wrlck, 0, 1));
    closer.await(env.io);
    unlocker2.await(env.io);
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 0));
    if (reopened != 0) {
        const e = try open("other", o_rdwr);
        defer close(e);
        _ = try ok(lockRange(e, f_ofd_setlk, f_wrlck, 0, 0));
        close(reopened);
    }
}

fn ofdCrash(env: *Env) !void {
    const a = try open("wal", o_creat | o_rdwr);
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 0));
    try env.crashAndReboot(.process_crash);
    // The process is gone, and its locks with it.
    const b = try open("wal", o_creat | o_rdwr);
    defer close(b);
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 0, 0));
}

fn otherHalf(fd: usize) void {
    _ = lockRange(fd, f_ofd_setlkw, f_wrlck, 1, 1);
}

/// Two open files, each waiting for the other's byte.
fn ofdDeadlock(env: *Env) !void {
    const a = try open("wal", o_creat | o_rdwr);
    const b = try open("wal", o_rdwr);
    _ = try ok(lockRange(a, f_ofd_setlk, f_wrlck, 0, 1));
    _ = try ok(lockRange(b, f_ofd_setlk, f_wrlck, 1, 1));
    var other = try env.io.concurrent(otherHalf, .{a});
    _ = lockRange(b, f_ofd_setlkw, f_wrlck, 0, 1);
    other.await(env.io);
}

test "system-call mode: link and linkat give a file a second name" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, hardLinks, .{ .iterations = 20, .mode = .syscalls });
}

test "system-call mode: open-file-description locks conflict between two opens of a file, wait, and go with the file" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, ofdLocks, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, ofdWaits, .{ .iterations = 50, .mode = .syscalls });
    try tardis.check(gpa, ofdCrash, .{ .iterations = 10, .mode = .syscalls });
    try tardis.check(gpa, ofdRecords, .{ .iterations = 5, .mode = .syscalls });
    try tardis.check(gpa, ofdWaitEnds, .{ .iterations = 50, .mode = .syscalls });
    try testing.expectError(error.Deadlock, tardis.check(gpa, ofdDeadlock, .{ .iterations = 3, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- file mappings ------------------------------------------------------------------

const prot_read = 0x1;
const prot_write = 0x2;
const map_shared = 0x1;
const map_private = 0x2;
const ms_sync = 0x4;

fn mapOf(fd: usize, len: usize, prot: usize, flags: usize, off: usize) ![*]u8 {
    const rc = sys6(.mmap, 0, len, prot, flags, fd, off);
    if (rc < 0) {
        std.debug.print("mmap failed: {d}\n", .{rc});
        return error.MapFailed;
    }
    return @ptrFromInt(@as(usize, @intCast(rc)));
}

fn unmap(p: [*]u8, len: usize) void {
    _ = sys(.munmap, @intFromPtr(p), len, 0, 0);
}

fn preadAll(fd: usize, buf: []u8, off: usize) !void {
    var got: usize = 0;
    while (got < buf.len) {
        const n = try ok(sys(.pread64, fd, @intFromPtr(buf.ptr) + got, buf.len - got, off + got));
        if (n == 0) return error.ShortFile;
        got += n;
    }
}

fn pwriteAll(fd: usize, bytes: []const u8, off: usize) !void {
    var done: usize = 0;
    while (done < bytes.len) done += try ok(sys(.pwrite64, fd, @intFromPtr(bytes.ptr) + done, bytes.len - done, off + done));
}

/// A file made durable, name and all, of `len` zero bytes.
fn durableFile(name: [*:0]const u8, len: usize) !usize {
    const fd = try open(name, o_creat | o_rdwr);
    _ = try ok(sys(.ftruncate, fd, len, 0, 0));
    _ = try ok(sys(.fsync, fd, 0, 0, 0));
    const dir = try open(".", o_rdonly | o_directory);
    defer close(dir);
    _ = try ok(sys(.fsync, dir, 0, 0, 0));
    return fd;
}

fn sharedMappings(env: *Env) !void {
    _ = env;
    const fd = try durableFile("shm", 8192);
    defer close(fd);
    const p = try mapOf(fd, 8192, prot_read | prot_write, map_shared, 0);
    defer unmap(p, 8192);
    // A store is what a read of the file sees.
    @memcpy(p[0..5], "hello");
    var buf: [5]u8 = undefined;
    try preadAll(fd, &buf, 0);
    try testing.expectEqualStrings("hello", &buf);
    // A write to the file is what the mapping sees, and the store next to
    // it stays.
    try pwriteAll(fd, "WORLD", 100);
    try testing.expectEqualStrings("WORLD", p[100..105]);
    try testing.expectEqualStrings("hello", p[0..5]);
    // A second mapping of the second page is the same memory.
    const q = try mapOf(fd, 4096, prot_read | prot_write, map_shared, 4096);
    defer unmap(q, 4096);
    @memcpy(p[4096..4099], "abc");
    try testing.expectEqualStrings("abc", q[0..3]);
    @memcpy(q[10..13], "xyz");
    try testing.expectEqualStrings("xyz", p[4106..4109]);
    // A private mapping sees the file, and keeps its own stores.
    const r = try mapOf(fd, 4096, prot_read | prot_write, map_private, 0);
    defer unmap(r, 4096);
    try testing.expectEqualStrings("hello", r[0..5]);
    @memcpy(r[0..5], "priv!");
    try preadAll(fd, &buf, 0);
    try testing.expectEqualStrings("hello", &buf);
    try testing.expectEqualStrings("hello", p[0..5]);
    // A read through `read` after a store, at the position.
    @memcpy(p[200..204], "read");
    _ = try ok(sys(.lseek, fd, 200, 0, 0));
    var four: [4]u8 = undefined;
    var got: usize = 0;
    while (got < 4) got += try ok(sys(.read, fd, @intFromPtr(&four) + got, 4 - got, 0));
    try testing.expectEqualStrings("read", &four);
    // The file grows under a mapping that was longer than it: the new
    // page is there, zero, and a store into it reaches the file.
    const small = try durableFile("grows", 4096);
    defer close(small);
    const g = try mapOf(small, 8192, prot_read | prot_write, map_shared, 0);
    defer unmap(g, 8192);
    _ = try ok(sys(.ftruncate, small, 8192, 0, 0));
    try testing.expectEqual(@as(u8, 0), g[5000]);
    @memcpy(g[5000..5003], "new");
    var three: [3]u8 = undefined;
    try preadAll(small, &three, 5000);
    try testing.expectEqualStrings("new", &three);
    // Bytes of a shrunk file are gone from the mapping's last page.
    @memcpy(g[1000..1004], "keep");
    _ = try ok(sys(.ftruncate, small, 1002, 0, 0));
    try testing.expectEqualStrings("ke", g[1000..1002]);
    try testing.expectEqual(@as(u8, 0), g[1002]);
    // What Linux refuses.
    const ro = try open("shm", o_rdonly);
    defer close(ro);
    try testing.expectEqual(errOf(.ACCES), sys6(.mmap, 0, 4096, prot_read | prot_write, map_shared, ro, 0));
    const rp = try mapOf(ro, 4096, prot_read | prot_write, map_private, 0); // private may be written
    unmap(rp, 4096);
    const wo = try open("shm", o_wronly);
    defer close(wo);
    try testing.expectEqual(errOf(.ACCES), sys6(.mmap, 0, 4096, prot_read, map_shared, wo, 0));
    const ap = try open("shm", o_rdwr | o_append);
    defer close(ap);
    try testing.expectEqual(errOf(.ACCES), sys6(.mmap, 0, 4096, prot_read | prot_write, map_shared, ap, 0));
    _ = try ok(sys(.mkdir, @intFromPtr("dir"), 0o755, 0, 0));
    const d = try open("dir", o_rdonly | o_directory);
    defer close(d);
    try testing.expectEqual(errOf(.NODEV), sys6(.mmap, 0, 4096, prot_read, map_shared, d, 0));
    try testing.expectEqual(errOf(.INVAL), sys6(.mmap, 0, 4096, prot_read, map_shared, fd, 100)); // not a page
}

fn mappingsAndCrashes(env: *Env) !void {
    const fd = try durableFile("wal-index", 4096);
    var p = try mapOf(fd, 4096, prot_read | prot_write, map_shared, 0);
    // Synced by `msync`: kept through a power loss.
    @memcpy(p[0..6], "synced");
    _ = try ok(sys(.msync, @intFromPtr(p), 4096, ms_sync, 0));
    // Stored and never carried over: lost with the power.
    @memcpy(p[100..104], "lost");
    try env.crashAndReboot(.power_loss);
    var buf: [6]u8 = undefined;
    var f = try open("wal-index", o_rdwr);
    try preadAll(f, &buf, 0);
    try testing.expectEqualStrings("synced", &buf);
    var four: [4]u8 = undefined;
    try preadAll(f, &four, 100);
    try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), &four);
    // A process that dies leaves the page cache: a store survives it,
    // though nothing synced it.
    p = try mapOf(f, 4096, prot_read | prot_write, map_shared, 0);
    @memcpy(p[200..204], "kept");
    try env.crashAndReboot(.process_crash);
    f = try open("wal-index", o_rdwr);
    defer close(f);
    try preadAll(f, &four, 200);
    try testing.expectEqualStrings("kept", &four);
    // And `fsync` of the file carries a store over and keeps it.
    p = try mapOf(f, 4096, prot_read | prot_write, map_shared, 0);
    @memcpy(p[300..305], "fsync");
    _ = try ok(sys(.fsync, f, 0, 0, 0));
    try env.crashAndReboot(.power_loss);
    const g = try open("wal-index", o_rdonly);
    defer close(g);
    var five: [5]u8 = undefined;
    try preadAll(g, &five, 300);
    try testing.expectEqualStrings("fsync", &five);
}

/// What the review of the first version found (revision 123).
fn mappingEdges(env: *Env) !void {
    _ = env;
    // A write through an appending descriptor lands at the end, whatever
    // offset `pwrite` was given, and the mapping sees it there.
    const fd = try durableFile("edges", 4096);
    defer close(fd);
    const p = try mapOf(fd, 8192, prot_read | prot_write, map_shared, 0);
    defer unmap(p, 8192);
    const ap = try open("edges", o_wronly | o_append);
    defer close(ap);
    try pwriteAll(ap, "tail", 0);
    try testing.expectEqualStrings("tail", p[4096..4100]);
    var four: [4]u8 = undefined;
    try preadAll(fd, &four, 4096);
    try testing.expectEqualStrings("tail", &four);
    // Bytes stored past the end read as zeros once the file grows over
    // them (the file is 4100 bytes; its last page goes on to 8192).
    @memcpy(p[5000..5004], "gone");
    _ = try ok(sys(.ftruncate, fd, 6000, 0, 0));
    try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), p[5000..5004]);
    try preadAll(fd, &four, 5000);
    try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), &four);
    // A file that was mapped, unmapped, closed and deleted: a new file
    // made after it starts empty, with nothing of the old one's.
    const old = try durableFile("old", 4096);
    const q = try mapOf(old, 4096, prot_read | prot_write, map_shared, 0);
    @memcpy(q[0..3], "old");
    unmap(q, 4096);
    close(old);
    _ = try ok(sys(.unlink, @intFromPtr("old"), 0, 0, 0));
    const fresh = try open("fresh", o_creat | o_rdwr);
    defer close(fresh);
    try pwriteAll(fresh, "new", 0);
    var three: [3]u8 = undefined;
    try preadAll(fresh, &three, 0);
    try testing.expectEqualStrings("new", &three);
}

/// `msync` of one mapping keeps that file's stores, not another's.
fn msyncOneFile(env: *Env) !void {
    const a = try durableFile("a", 4096);
    const b = try durableFile("b", 4096);
    const pa = try mapOf(a, 4096, prot_read | prot_write, map_shared, 0);
    const pb = try mapOf(b, 4096, prot_read | prot_write, map_shared, 0);
    @memcpy(pa[0..4], "aaaa");
    @memcpy(pb[0..4], "bbbb");
    _ = try ok(sys(.msync, @intFromPtr(pa), 4096, ms_sync, 0));
    try env.crashAndReboot(.power_loss);
    const a2 = try open("a", o_rdonly);
    defer close(a2);
    const b2 = try open("b", o_rdonly);
    defer close(b2);
    var four: [4]u8 = undefined;
    try preadAll(a2, &four, 0);
    try testing.expectEqualStrings("aaaa", &four);
    try preadAll(b2, &four, 0);
    try testing.expectEqualSlices(u8, &@as([4]u8, @splat(0)), &four);
}

var raced: [*]u8 = undefined;

fn mapsWhileWritten(fd: usize) void {
    raced = mapOf(fd, 4096, prot_read | prot_write, map_shared, 0) catch unreachable;
}

/// A file mapped by one task while another writes it: whichever comes
/// first, the mapping and the file agree afterwards.
fn mapRacesWrite(env: *Env) !void {
    const fd = try durableFile("race", 4096);
    defer close(fd);
    var mapper = try env.io.concurrent(mapsWhileWritten, .{fd});
    try pwriteAll(fd, "written", 10);
    mapper.await(env.io);
    defer unmap(raced, 4096);
    try testing.expectEqualStrings("written", raced[10..17]);
    var seven: [7]u8 = undefined;
    try preadAll(fd, &seven, 10);
    try testing.expectEqualStrings("written", &seven);
}

test "system-call mode: a shared mapping of a file is the file, to reads, writes, other mappings and crashes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, sharedMappings, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, mapsSimulatedFile, .{ .iterations = 2, .mode = .syscalls });
    try tardis.check(gpa, mapsDuplicate, .{ .iterations = 2, .mode = .syscalls });
    try tardis.check(gpa, mappingEdges, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, mapRacesWrite, .{ .iterations = 100, .mode = .syscalls });
    try tardis.check(gpa, msyncOneFile, .{ .iterations = 10, .mode = .syscalls, .faults = .{ .torn_writes = false, .metadata_loss = false } });
    try tardis.check(gpa, mappingsAndCrashes, .{ .iterations = 20, .mode = .syscalls, .faults = .{ .torn_writes = false, .metadata_loss = false } });
}

// --- threads (revision 97, `systhread.zig`) -----------------------------------------

/// A thread's work, by system calls only: sleep, count, and say so on a pipe.
fn threadWorker(counter: *std.atomic.Value(u32), fd: usize, tag: u8, ms: i64) void {
    sleepsMs(ms);
    _ = counter.fetchAdd(1, .seq_cst);
    _ = sys(.write, fd, @intFromPtr(&tag), 1, 0);
}

fn threadsJoin(env: *Env) !void {
    _ = env;
    var counter: std.atomic.Value(u32) = .init(0);
    const p = try pipe2(0);
    defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
    defer _ = sys(.close, fdu(p[1]), 0, 0, 0);
    const before = try monotonicNs();
    const a = try std.Thread.spawn(.{}, threadWorker, .{ &counter, fdu(p[1]), 'a', 5 });
    const b = try std.Thread.spawn(.{}, threadWorker, .{ &counter, fdu(p[1]), 'b', 2 });
    // The parent waits on the pipe while the threads sleep, in virtual
    // time: the one with the shorter sleep writes first.
    var order: [2]u8 = undefined;
    for (&order) |*o| try testing.expectEqual(@as(usize, 1), try ok(sys(.read, fdu(p[0]), @intFromPtr(o), 1, 0)));
    try testing.expectEqualStrings("ba", &order);
    a.join();
    b.join();
    try testing.expectEqual(@as(u32, 2), counter.load(.seq_cst));
    const took = try monotonicNs() - before;
    try testing.expect(took >= 5 * std.time.ns_per_ms and took < 50 * std.time.ns_per_ms);
}

test "system-call mode: threads are tasks: they sleep in virtual time, write to a pipe, and are joined" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadsJoin, .{ .iterations = 50, .mode = .syscalls });
}

/// Each thread has a thread pointer of its own: a thread-local is not
/// shared, and a thread's number is its own.
threadlocal var per_thread: u32 = 7;

fn threadLocalWorker(seen: *u32, tid: *i32) void {
    per_thread += 1;
    _ = sys(.sched_yield, 0, 0, 0, 0);
    per_thread += 1;
    seen.* = per_thread;
    tid.* = @intCast(sys(.gettid, 0, 0, 0, 0));
}

fn threadLocals(env: *Env) !void {
    _ = env;
    per_thread = 100;
    var seen: [3]u32 = @splat(0);
    var tids: [3]i32 = @splat(0);
    var threads: [3]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, threadLocalWorker, .{ &seen[i], &tids[i] });
    for (threads) |t| t.join();
    for (seen) |v| try testing.expectEqual(@as(u32, 9), v);
    try testing.expectEqual(@as(u32, 100), per_thread);
    const mine: i32 = @intCast(sys(.gettid, 0, 0, 0, 0));
    for (tids, 0..) |tid, i| {
        try testing.expect(tid != mine);
        for (tids[0..i]) |other| try testing.expect(tid != other);
    }
}

test "system-call mode: a thread has its own thread-local storage and its own number" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadLocals, .{ .iterations = 50, .mode = .syscalls });
}

const Shared = struct {
    mutex: CLock = .{},
    inside: u32 = 0,
    total: u32 = 0,
    overlapped: bool = false,
};

fn lockingWorker(shared: *Shared, fd: usize) void {
    for (0..4) |_| {
        shared.mutex.lock();
        shared.inside += 1;
        if (shared.inside != 1) shared.overlapped = true;
        // A call that lets other threads run, with the lock held.
        _ = sys(.write, fd, @intFromPtr("x"), 1, 0);
        shared.total += 1;
        shared.inside -= 1;
        shared.mutex.unlock();
    }
}

fn threadsLock(env: *Env) !void {
    _ = env;
    var shared: Shared = .{};
    const fd = try open("log", o_creat | o_wronly | o_append);
    defer _ = sys(.close, fd, 0, 0, 0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, lockingWorker, .{ &shared, fd });
    for (threads) |t| t.join();
    try testing.expect(!shared.overlapped);
    try testing.expectEqual(@as(u32, 16), shared.total);
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, fd, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(i64, 16), std.mem.readInt(i64, st[48..56], .little)); // st_size
}

test "system-call mode: a mutex between four threads holds across file calls" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadsLock, .{ .iterations = 100, .mode = .syscalls });
}

fn detachedWorker(fd: usize) void {
    sleepsMs(1);
    const one: u64 = 1;
    _ = sys(.write, fd, @intFromPtr(&one), 8, 0);
}

fn threadsDetached(env: *Env) !void {
    _ = env;
    const ev = try ok(sys(.eventfd2, 0, 0, 0, 0));
    defer _ = sys(.close, ev, 0, 0, 0);
    // A detached thread frees its own stack as it exits.
    for (0..3) |_| (try std.Thread.spawn(.{}, detachedWorker, .{ev})).detach();
    var seen: u64 = 0;
    while (seen < 3) {
        var value: u64 = 0;
        _ = try ok(sys(.read, ev, @intFromPtr(&value), 8, 0));
        seen += value;
    }
    // Let them finish exiting before the run ends.
    sleepsMs(1);
}

test "system-call mode: detached threads run and exit" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadsDetached, .{ .iterations = 50, .mode = .syscalls });
}

fn forks(env: *Env) !void {
    _ = env;
    _ = sys(.fork, 0, 0, 0, 0); // a new process: not emulated
}

test "system-call mode: fork is not a thread, and fails the run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, forks, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

fn longSleeper(ms: i64) void {
    sleepsMs(ms);
}

fn threadLeftRunning(env: *Env) !void {
    _ = env;
    (try std.Thread.spawn(.{}, longSleeper, .{1000})).detach();
}

test "system-call mode: a thread still running when the body returns is a leaked task, and later runs are sound" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try testing.expectError(error.ResourceLeak, tardis.check(gpa, threadLeftRunning, .{ .iterations = 5, .mode = .syscalls, .report = false }));
    // The process and its trap are as they were: threads work again.
    try tardis.check(gpa, threadsJoin, .{ .iterations = 20, .mode = .syscalls });
}

// --- found by review (revision 97) ----------------------------------------------------

const Iov = extern struct { base: usize, len: usize };

fn readsSlowly(fd: usize) void {
    var buf: [4096]u8 = undefined;
    var left: usize = 65536 + 5000;
    while (left > 0) {
        sleepsMs(1);
        const n = ok(sys(.read, fd, @intFromPtr(&buf), buf.len, 0)) catch return;
        if (n == 0) return;
        left -= n;
    }
}

fn reviewedDescriptors(env: *Env) !void {
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer _ = sys(.close, ep, 0, 0, 0);
    var events: [4]EpollEvent = undefined;

    // An edge for every write to the other end, read or not: a waker that
    // is never drained still wakes (it hung).
    {
        const p = try pipe2(o_nonblock);
        defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
        defer _ = sys(.close, fdu(p[1]), 0, 0, 0);
        _ = try ok(epollAdd(ep, 1, fdu(p[0]), epollin | epollet, 1));
        for (0..3) |_| {
            _ = try ok(sys(.write, fdu(p[1]), @intFromPtr("w"), 1, 0));
            try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, 0));
            try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
        }
    }

    // A blocking writev writes everything, waiting for a reader to make
    // room (it returned short), and a small one is not split.
    {
        const p = try pipe2(0);
        defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
        var big: [65536]u8 = @splat('a');
        var more: [5000]u8 = @splat('b');
        const iov = [2]Iov{ .{ .base = @intFromPtr(&big), .len = big.len }, .{ .base = @intFromPtr(&more), .len = more.len } };
        var reader = try env.io.concurrent(readsSlowly, .{fdu(p[0])});
        try testing.expectEqual(@as(usize, big.len + more.len), try ok(sys(.writev, fdu(p[1]), @intFromPtr(&iov), 2, 0)));
        _ = sys(.close, fdu(p[1]), 0, 0, 0);
        reader.await(env.io);
    }
    {
        const p = try pipe2(o_nonblock);
        defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
        defer _ = sys(.close, fdu(p[1]), 0, 0, 0);
        var fill: [4096]u8 = @splat('f');
        while (sys(.write, fdu(p[1]), @intFromPtr(&fill), fill.len, 0) != eagain) {}
        var one: [1]u8 = undefined;
        _ = try ok(sys(.read, fdu(p[0]), @intFromPtr(&one), 1, 0));
        // One byte of room: two vectors of one byte each do not fit.
        const iov = [2]Iov{ .{ .base = @intFromPtr("x"), .len = 1 }, .{ .base = @intFromPtr("y"), .len = 1 } };
        try testing.expectEqual(@as(isize, eagain), sys(.writev, fdu(p[1]), @intFromPtr(&iov), 2, 0));
    }

    // poll over a pipe, an eventfd and a socket together.
    {
        const p = try pipe2(0);
        defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
        defer _ = sys(.close, fdu(p[1]), 0, 0, 0);
        const ev = try ok(sys(.eventfd2, 0, 0, 0, 0));
        defer _ = sys(.close, ev, 0, 0, 0);
        const sock = try ok(sys(.socket, 2, 2, 0, 0));
        defer _ = sys(.close, sock, 0, 0, 0);
        var fds = [3]PollFd{
            .{ .fd = p[0], .events = pollin, .revents = 0 },
            .{ .fd = @intCast(ev), .events = pollin, .revents = 0 },
            .{ .fd = @intCast(sock), .events = pollin, .revents = 0 },
        };
        try testing.expectEqual(@as(isize, 0), sys(.poll, @intFromPtr(&fds), 3, 5, 0));
        const one: u64 = 1;
        _ = try ok(sys(.write, ev, @intFromPtr(&one), 8, 0));
        try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&fds), 3, 5, 0));
        try testing.expectEqual(@as(i16, pollin), fds[1].revents & pollin);
        try testing.expectEqual(@as(i16, 0), fds[0].revents);
    }

    // No ready entry starves another when one event is taken at a time.
    {
        const a = try ok(sys(.eventfd2, 1, 0, 0, 0));
        defer _ = sys(.close, a, 0, 0, 0);
        const b = try ok(sys(.eventfd2, 1, 0, 0, 0));
        defer _ = sys(.close, b, 0, 0, 0);
        _ = try ok(epollAdd(ep, 1, a, epollin, 100));
        _ = try ok(epollAdd(ep, 1, b, epollin, 200));
        var seen: u64 = 0;
        for (0..2) |_| {
            try testing.expectEqual(@as(usize, 1), try epollWait(ep, events[0..1], 0));
            seen += events[0].data;
        }
        try testing.expectEqual(@as(u64, 300), seen);
    }

    // A signal mask is read back as it was set, and never reaches the kernel.
    var old: u64 = 0;
    const all: u64 = ~@as(u64, 0);
    _ = try ok(sys(.rt_sigprocmask, 2, @intFromPtr(&all), 0, 8));
    _ = try ok(sys(.rt_sigprocmask, 2, 0, @intFromPtr(&old), 8));
    // `KILL` and `STOP` cannot be blocked.
    try testing.expectEqual(all & ~@as(u64, 1 << 8 | 1 << 18), old);
    const none: u64 = 0;
    _ = try ok(sys(.rt_sigprocmask, 2, @intFromPtr(&none), 0, 8));
}

test "system-call mode: descriptor and signal-mask edges (found by review)" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, reviewedDescriptors, .{ .iterations = 30, .mode = .syscalls });
}

/// `dup` and `fcntl(F_DUPFD_CLOEXEC)` (mio duplicates its epoll set): a
/// second descriptor for the same object, which lives until the last one
/// is closed.
fn duplicates(env: *Env) !void {
    _ = env;
    var byte: [8]u8 = undefined;
    // A pipe's write end twice: the reader sees the end only when both
    // are closed.
    {
        const p = try pipe2(o_nonblock);
        defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
        const w2 = try ok(sys(.dup, fdu(p[1]), 0, 0, 0));
        try testing.expect(w2 != fdu(p[1]));
        _ = try ok(sys(.write, w2, @intFromPtr("a"), 1, 0));
        _ = try ok(sys(.close, fdu(p[1]), 0, 0, 0));
        try testing.expectEqual(@as(usize, 1), try ok(sys(.read, fdu(p[0]), @intFromPtr(&byte), 8, 0)));
        try testing.expectEqual(errOf(.AGAIN), sys(.read, fdu(p[0]), @intFromPtr(&byte), 8, 0));
        _ = try ok(sys(.close, w2, 0, 0, 0));
        try testing.expectEqual(@as(isize, 0), sys(.read, fdu(p[0]), @intFromPtr(&byte), 8, 0));
        // O_NONBLOCK is the description's: cleared through one, it is
        // cleared for its duplicate, and not for the other end.
        const q = try pipe2(o_nonblock);
        defer _ = sys(.close, fdu(q[0]), 0, 0, 0);
        defer _ = sys(.close, fdu(q[1]), 0, 0, 0);
        const r2 = try ok(sys(.fcntl, fdu(q[0]), 1030, 0, 0)); // F_DUPFD_CLOEXEC
        defer _ = sys(.close, r2, 0, 0, 0);
        _ = try ok(sys(.fcntl, r2, 4, 0, 0)); // F_SETFL
        try testing.expectEqual(@as(usize, 0), try ok(sys(.fcntl, fdu(q[0]), 3, 0, 0)) & o_nonblock);
        try testing.expectEqual(@as(usize, o_nonblock), try ok(sys(.fcntl, fdu(q[1]), 3, 0, 0)) & o_nonblock);
    }
    // An eventfd: one counter.
    {
        const ev = try ok(sys(.eventfd2, 0, o_nonblock, 0, 0));
        const ev2 = try ok(sys(.fcntl, ev, 0, 0, 0)); // F_DUPFD
        const three: u64 = 3;
        _ = try ok(sys(.write, ev, @intFromPtr(&three), 8, 0));
        _ = try ok(sys(.close, ev, 0, 0, 0));
        var value: u64 = 0;
        _ = try ok(sys(.read, ev2, @intFromPtr(&value), 8, 0));
        try testing.expectEqual(@as(u64, 3), value);
        _ = try ok(sys(.close, ev2, 0, 0, 0));
        // The counter is not the next eventfd's.
        const fresh = try ok(sys(.eventfd2, 0, o_nonblock, 0, 0));
        defer _ = sys(.close, fresh, 0, 0, 0);
        try testing.expectEqual(errOf(.AGAIN), sys(.read, fresh, @intFromPtr(&value), 8, 0));
    }
    // An epoll set: registered through one descriptor, waited on through
    // the other, and still there when the first is closed.
    {
        const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
        const ep2 = try ok(sys(.dup, ep, 0, 0, 0));
        const ev = try ok(sys(.eventfd2, 1, 0, 0, 0));
        defer _ = sys(.close, ev, 0, 0, 0);
        _ = try ok(epollAdd(ep, 1, ev, epollin, 77));
        // A set is not put inside itself, by either of its descriptors.
        try testing.expectEqual(errOf(.INVAL), epollAdd(ep, 1, ep2, epollin, 0));
        _ = try ok(sys(.close, ep, 0, 0, 0));
        var events: [2]EpollEvent = undefined;
        try testing.expectEqual(@as(usize, 1), try epollWait(ep2, &events, 0));
        try testing.expectEqual(@as(u64, 77), events[0].data);
        _ = try ok(sys(.close, ep2, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.epoll_wait, ep2, @intFromPtr(&events), 2, 0));
        // An edge through a duplicate is an edge for the descriptor in
        // the set: a second write, with nothing read, is reported again.
        const watched = try ok(sys(.eventfd2, 0, o_nonblock, 0, 0));
        defer _ = sys(.close, watched, 0, 0, 0);
        const other = try ok(sys(.dup, watched, 0, 0, 0));
        defer _ = sys(.close, other, 0, 0, 0);
        const edges = try ok(sys(.epoll_create1, 0, 0, 0, 0));
        defer _ = sys(.close, edges, 0, 0, 0);
        _ = try ok(epollAdd(edges, 1, watched, epollin | epollet, 5));
        const one: u64 = 1;
        _ = try ok(sys(.write, other, @intFromPtr(&one), 8, 0));
        try testing.expectEqual(@as(usize, 1), try epollWait(edges, &events, 0));
        try testing.expectEqual(@as(usize, 0), try epollWait(edges, &events, 0));
        _ = try ok(sys(.write, other, @intFromPtr(&one), 8, 0));
        try testing.expectEqual(@as(usize, 1), try epollWait(edges, &events, 0));
        // The set is gone: a new one starts empty.
        const next = try ok(sys(.epoll_create1, 0, 0, 0, 0));
        defer _ = sys(.close, next, 0, 0, 0);
        try testing.expectEqual(@as(usize, 0), try epollWait(next, &events, 0));
    }
}

test "system-call mode: a duplicate is a second descriptor for the same pipe, counter or epoll set" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, duplicates, .{ .iterations = 20, .mode = .syscalls });
}

/// `dup` of a file and of a socket (Rust's `File::try_clone` and
/// `TcpStream::try_clone` are `fcntl(F_DUPFD_CLOEXEC)`): one open file,
/// one position and one set of flags under two numbers, closed with the
/// last of them.
fn duplicatesOfFilesAndSockets(env: *Env) !void {
    var buf: [8]u8 = undefined;
    {
        const f = try open("dup", o_creat | o_rdwr | o_trunc);
        try writeAll(f, "abcdef");
        const d = try ok(sys(.fcntl, f, 1030, 3, 0)); // F_DUPFD_CLOEXEC
        try testing.expect(d != f);
        // One position: set through one, read through the other.
        try testing.expectEqual(@as(usize, 0), try ok(sys(.lseek, d, 0, 0, 0)));
        try readAll(f, buf[0..3]);
        try testing.expectEqualStrings("abc", buf[0..3]);
        try testing.expectEqual(@as(usize, 3), try ok(sys(.lseek, d, 0, 1, 0)));
        // One set of flags.
        _ = try ok(sys(.fcntl, d, 4, o_append, 0)); // F_SETFL
        try testing.expect(try ok(sys(.fcntl, f, 3, 0, 0)) & o_append != 0);
        _ = try ok(sys(.fcntl, f, 4, 0, 0));
        // The first number is closed: it is no descriptor, and the file is open.
        _ = try ok(sys(.close, f, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.read, f, @intFromPtr(&buf), 1, 0));
        try testing.expectEqual(errOf(.BADF), sys(.close, f, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.dup, f, 0, 0, 0));
        try readAll(d, buf[0..3]);
        try testing.expectEqualStrings("def", buf[0..3]);
        try writeAll(d, "gh");
        try fsync(d);
        // A file opened now is not taken for the number that was closed.
        const other = try open("other", o_creat | o_rdwr | o_trunc);
        try writeAll(other, "x");
        var st: [144]u8 = undefined;
        _ = try ok(sys(.fstat, d, @intFromPtr(&st), 0, 0));
        const d2 = try ok(sys(.dup, d, 0, 0, 0));
        _ = try ok(sys(.close, d, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.lseek, d, 0, 1, 0));
        try testing.expectEqual(@as(usize, 8), try ok(sys(.lseek, d2, 0, 1, 0)));
        _ = try ok(sys(.close, d2, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.lseek, d2, 0, 1, 0));
        try testing.expectEqual(@as(usize, 1), try ok(sys(.lseek, other, 0, 1, 0)));
        close(other);
        var content: [16]u8 = undefined;
        try testing.expectEqualStrings("abcdefgh", try env.dir.readFile(env.io, "dup", &content));
        // A directory too, to be relative to.
        const dir = try open(".", o_rdonly | o_directory);
        const dir2 = try ok(sys(.dup, dir, 0, 0, 0));
        close(dir);
        const again = openAt(dir2, "dup", o_rdonly);
        try testing.expect(again > 0);
        close(@intCast(again));
        close(dir2);
    }
    {
        const l = try ok(sys(.socket, 2, 1, 0, 0));
        const at = sockaddr(.{ 127, 0, 0, 1 }, 7300);
        _ = try ok(sys(.bind, l, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
        _ = try ok(sys(.listen, l, 8, 0, 0));
        const c = try ok(sys(.socket, 2, 1, 0, 0));
        _ = try ok(sys(.connect, c, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
        const conn = try ok(sys(.accept, l, 0, 0, 0));
        // A reader and a writer of one connection, as `try_clone` makes.
        const writer = try ok(sys(.fcntl, c, 1030, 3, 0));
        try testing.expect(writer != c);
        try writeAll(writer, "ping");
        try readAll(conn, buf[0..4]);
        try testing.expectEqualStrings("ping", buf[0..4]);
        // O_NONBLOCK is the socket's, whichever number sets it.
        _ = try ok(sys(.fcntl, writer, 4, o_nonblock, 0));
        try testing.expectEqual(errOf(.AGAIN), sys(.read, c, @intFromPtr(&buf), 4, 0));
        _ = try ok(sys(.fcntl, c, 4, 0, 0));
        // Closing one number does not close the connection: the other
        // still carries data both ways.
        _ = try ok(sys(.close, c, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.write, c, @intFromPtr("x"), 1, 0));
        try writeAll(conn, "pong");
        try readAll(writer, buf[0..4]);
        try testing.expectEqualStrings("pong", buf[0..4]);
        var name: SockaddrIn = undefined;
        var name_len: u32 = @sizeOf(SockaddrIn);
        _ = try ok(sys(.getpeername, writer, @intFromPtr(&name), @intFromPtr(&name_len), 0));
        try testing.expectEqual(@as(u16, 7300), std.mem.bigToNative(u16, name.port_be));
        // A socket made now takes the closed number, the lowest free, as
        // on Linux (revision 156; the connection lives on through `writer`).
        const fresh = try ok(sys(.socket, 2, 1, 0, 0));
        try testing.expectEqual(c, fresh);
        _ = try ok(sys(.close, fresh, 0, 0, 0));
        // An epoll set sees a duplicate as it sees the socket.
        const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
        _ = try ok(epollAdd(ep, 1, writer, epollin, 5));
        var events: [2]EpollEvent = undefined;
        try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 0));
        try writeAll(conn, "!");
        try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, -1));
        try testing.expectEqual(@as(u64, 5), events[0].data);
        _ = try ok(sys(.close, ep, 0, 0, 0));
        try readAll(writer, buf[0..1]);
        // The last number closes it: the peer reads the end.
        _ = try ok(sys(.close, writer, 0, 0, 0));
        try testing.expectEqual(errOf(.BADF), sys(.read, writer, @intFromPtr(&buf), 1, 0));
        try testing.expectEqual(@as(isize, 0), sys(.read, conn, @intFromPtr(&buf), 4, 0));
        _ = try ok(sys(.close, conn, 0, 0, 0));
        // A listener's duplicate accepts.
        const l2 = try ok(sys(.dup, l, 0, 0, 0));
        _ = try ok(sys(.close, l, 0, 0, 0));
        const c2 = try ok(sys(.socket, 2, 1, 0, 0));
        _ = try ok(sys(.connect, c2, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
        const conn2 = try ok(sys(.accept, l2, 0, 0, 0));
        _ = try ok(sys(.close, conn2, 0, 0, 0));
        _ = try ok(sys(.close, c2, 0, 0, 0));
        _ = try ok(sys(.close, l2, 0, 0, 0));
    }
}

test "system-call mode: a duplicate of a file or a socket shares its position and flags, and the last one closes it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, duplicatesOfFilesAndSockets, .{ .iterations = 50, .mode = .syscalls });
}

/// A duplicate does not outlive a crash: the numbers are closed, and a
/// file opened after it is not taken for one of them.
fn duplicateAcrossCrash(env: *Env) !void {
    const f = try open("kept", o_creat | o_rdwr | o_trunc);
    try writeAll(f, "abc");
    try fsync(f);
    const d = try ok(sys(.dup, f, 0, 0, 0));
    _ = try ok(sys(.close, f, 0, 0, 0));
    try env.crashAndReboot(.power_loss);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(errOf(.BADF), sys(.read, d, @intFromPtr(&byte), 1, 0));
    const g = try open("kept", o_creat | o_rdwr);
    defer close(g);
    try testing.expect(sys(.read, g, @intFromPtr(&byte), 1, 0) >= 0);
    const d2 = try ok(sys(.dup, g, 0, 0, 0));
    _ = try ok(sys(.close, d2, 0, 0, 0));
}

test "system-call mode: a duplicate does not outlive a crash" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, duplicateAcrossCrash, .{ .iterations = 50, .mode = .syscalls });
}

/// A thread's signal to itself goes to the real thread it runs on: its
/// simulated number is not one the kernel knows. Signal 0 asks only
/// whether the thread exists.
fn selfSignalWorker(result: *[4]isize, other: i32, main: usize) void {
    const pid: usize = @intCast(sys(.getpid, 0, 0, 0, 0));
    const tid: usize = @intCast(sys(.gettid, 0, 0, 0, 0));
    result[0] = sys(.tgkill, pid, tid, 0, 0);
    result[1] = sys(.tkill, tid, 0, 0, 0);
    result[2] = sys(.tgkill, pid, @intCast(other), 0, 0);
    // The thread the run began on has its real number: the kernel's.
    result[3] = sys(.tgkill, pid, main, 0, 0);
}

fn signalsAnother(target: *const std.atomic.Value(i32), result: *isize) void {
    const pid: usize = @intCast(sys(.getpid, 0, 0, 0, 0));
    result.* = sys(.tgkill, pid, @intCast(target.load(.seq_cst)), 0, 0);
}

fn reportsItsNumber(tid: *std.atomic.Value(i32)) void {
    tid.store(@intCast(sys(.gettid, 0, 0, 0, 0)), .seq_cst);
    sleepsMs(50);
}

/// Another simulated thread is there to be signaled.
fn threadSignalsAnother(env: *Env) !void {
    _ = env;
    var tid: std.atomic.Value(i32) = .init(0);
    var result: isize = 0;
    const target = try std.Thread.spawn(.{}, reportsItsNumber, .{&tid});
    sleepsMs(5);
    const sender = try std.Thread.spawn(.{}, signalsAnother, .{ &tid, &result });
    sender.join();
    target.join();
    try testing.expectEqual(@as(isize, 0), result);
}

fn raisesInThread(signal: usize, result: *isize) void {
    const pid: usize = @intCast(sys(.getpid, 0, 0, 0, 0));
    const tid: usize = @intCast(sys(.gettid, 0, 0, 0, 0));
    result.* = sys(.tgkill, pid, tid, signal, 0);
}

var usr1_ran: u32 = 0;

fn countsUsr1(_: i32) callconv(.c) void {
    usr1_ran += 1;
}

fn returnsFromHandler() callconv(.naked) noreturn {
    asm volatile (
        \\ movl $15, %%eax
        \\ syscall
    );
}

const sigusr1 = 10;

/// Sets what SIGUSR1 does, as the kernel's `struct sigaction` has it: 0
/// the default, 1 ignored, else a handler.
fn setUsr1(handler: usize) !void {
    const action = [4]usize{ handler, 0x04000000, @intFromPtr(&returnsFromHandler), 0 }; // SA_RESTORER
    _ = try ok(sys(.rt_sigaction, sigusr1, @intFromPtr(&action), 0, @sizeOf(usize)));
}

/// A thread raises a signal the program ignores: delivered, and nothing
/// happens.
fn threadRaisesIgnored(env: *Env) !void {
    _ = env;
    try setUsr1(1);
    defer setUsr1(0) catch {};
    var result: isize = -1;
    const t = try std.Thread.spawn(.{}, raisesInThread, .{ sigusr1, &result });
    t.join();
    try testing.expectEqual(@as(isize, 0), result);
}

/// A thread raises a signal the program catches: its handler has run when
/// the call returns (`syssignal_test.zig` has the rest).
fn threadRaisesCaught(env: *Env) !void {
    _ = env;
    usr1_ran = 0;
    try setUsr1(@intFromPtr(&countsUsr1));
    defer setUsr1(0) catch {};
    var result: isize = -1;
    const t = try std.Thread.spawn(.{}, raisesInThread, .{ sigusr1, &result });
    t.join();
    try testing.expectEqual(@as(isize, 0), result);
    try testing.expectEqual(1, usr1_ran);
}

fn threadSelfSignal(env: *Env) !void {
    _ = env;
    var first: [4]isize = @splat(-1);

    var tid: i32 = 0;
    var seen: u32 = 0;
    const sleeper_thread = try std.Thread.spawn(.{}, threadLocalWorker, .{ &seen, &tid });
    sleeper_thread.join();
    // To itself: there. To a thread that has ended: not there.
    const main: usize = @intCast(sys(.gettid, 0, 0, 0, 0));
    const a = try std.Thread.spawn(.{}, selfSignalWorker, .{ &first, tid, main });
    a.join();
    try testing.expectEqual(@as(isize, 0), first[0]);
    try testing.expectEqual(@as(isize, 0), first[1]);
    try testing.expectEqual(errOf(.SRCH), first[2]);
    try testing.expectEqual(@as(isize, 0), first[3]);
}

test "system-call mode: a thread signals itself and others" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadSelfSignal, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, threadSignalsAnother, .{ .iterations = 5, .mode = .syscalls });
    try tardis.check(gpa, threadRaisesIgnored, .{ .iterations = 5, .mode = .syscalls });
    try tardis.check(gpa, threadRaisesCaught, .{ .iterations = 5, .mode = .syscalls });
}

fn threadCrash(env: *Env) !void {
    (try std.Thread.spawn(.{}, longSleeper, .{1000})).detach();
    sleepsMs(5);
    // The process dies with its thread asleep in a system call.
    try env.crashAndReboot(.process_crash);
    // Threads work again after it.
    var counter: std.atomic.Value(u32) = .init(0);
    const p = try pipe2(0);
    defer _ = sys(.close, fdu(p[0]), 0, 0, 0);
    defer _ = sys(.close, fdu(p[1]), 0, 0, 0);
    const t = try std.Thread.spawn(.{}, threadWorker, .{ &counter, fdu(p[1]), 'z', 1 });
    t.join();
    try testing.expectEqual(@as(u32, 1), counter.load(.seq_cst));
}

test "system-call mode: a crash takes the process's threads with it, and new ones start" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadCrash, .{ .iterations = 30, .mode = .syscalls });
}

// --- a crash inside a run ------------------------------------------------------

// Signal 0 everywhere: it checks the target is there and sends nothing.

fn signalsItselfEachWay(_: *Env) !void {
    const pid = linux.syscall0(.getpid);
    const tid = linux.syscall0(.gettid);
    try testing.expectEqual(@as(usize, 0), linux.syscall2(.tkill, tid, 0));
    try testing.expectEqual(@as(usize, 0), linux.syscall3(.tgkill, pid, tid, 0));
    try testing.expectEqual(@as(usize, 0), linux.syscall2(.kill, pid, 0));
}

/// No process or thread has this number: above any `pid_max`, below the
/// simulated threads' numbers.
const nobody: usize = 0x2fff_ffff;
const every_process: usize = @bitCast(@as(isize, -1));

/// Ignored unless the program catches it: harmless if it were delivered.
const sigwinch = 28;

const Elsewhere = enum { tkill_other, tgkill_other_thread, tgkill_other_process, kill_other, kill_group, kill_every, kill_itself_with_a_signal };
var signal_target: Elsewhere = .tkill_other;
var signal_result: usize = 0;

fn signalsElsewhere(_: *Env) !void {
    const pid = linux.syscall0(.getpid);
    const tid = linux.syscall0(.gettid);
    signal_result = switch (signal_target) {
        .tkill_other => linux.syscall2(.tkill, nobody, 0),
        .tgkill_other_thread => linux.syscall3(.tgkill, pid, nobody, 0),
        .tgkill_other_process => linux.syscall3(.tgkill, nobody, tid, 0),
        .kill_other => linux.syscall2(.kill, nobody, 0),
        .kill_group => linux.syscall2(.kill, 0, 0),
        .kill_every => linux.syscall2(.kill, every_process, 0),
        // Any thread of the process may take it, a worker's among them.
        .kill_itself_with_a_signal => linux.syscall2(.kill, pid, sigwinch),
    };
}

test "system-call mode: a signal to this process or the calling thread is sent; one aimed elsewhere finds nobody, and is a stray where calls are only trapped" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // std's `raise`, and musl's, signal the thread with `tkill`, glibc's
    // with `tgkill`: `abort` after a panic or a stack overflow inside a
    // run. Refused as a stray, the crash handler panicked again and the
    // process spun forever.
    try tardis.check(gpa, signalsItselfEachWay, .{ .iterations = 1, .mode = .syscalls });
    // Another thread of the harness, another process, the process group,
    // every process the user has: the code under test cannot reach them.
    for (std.enums.values(Elsewhere)) |e| {
        signal_target = e;
        try tardis.check(gpa, signalsElsewhere, .{ .iterations = 1, .mode = .syscalls });
        try testing.expectEqual(switch (e) {
            .kill_group, .kill_itself_with_a_signal => 0,
            else => errOf(.SRCH),
        }, @as(isize, @bitCast(signal_result)));
    }
    // Trapped only, with no emulator: strays are made there, but not
    // these. The run fails, and the signal is not sent.
    for (std.enums.values(Elsewhere)) |e| {
        signal_target = e;
        signal_result = 0;
        try testing.expectError(error.StraySyscall, tardis.check(gpa, signalsElsewhere, .{ .iterations = 1, .trap_syscalls = true, .report = false }));
        try testing.expectEqual(errOf(.PERM), @as(isize, @bitCast(signal_result)));
    }
}

// --- a socket's timeouts (SO_RCVTIMEO, SO_SNDTIMEO) -----------------------------

const so_rcvtimeo = 20;
const so_sndtimeo = 21;
const Timeval = extern struct { sec: i64, usec: i64 };

fn setTimeout(fd: usize, name: usize, sec: i64, usec: i64) isize {
    const tv: Timeval = .{ .sec = sec, .usec = usec };
    return sys6(.setsockopt, fd, 1, name, @intFromPtr(&tv), @sizeOf(Timeval), 0);
}

fn getTimeout(fd: usize, name: usize) !Timeval {
    var tv: Timeval = .{ .sec = -1, .usec = -1 };
    var len: u32 = @sizeOf(Timeval);
    _ = try ok(sys6(.getsockopt, fd, 1, name, @intFromPtr(&tv), @intFromPtr(&len), 0));
    try testing.expectEqual(@as(u32, @sizeOf(Timeval)), len);
    return tv;
}

/// Runs `call`, which must fail with `EAGAIN` after exactly `ms` of
/// virtual time.
fn expectTimesOut(ms: u64, call: anytype, args: anytype) !void {
    const before = try monotonicNs();
    try testing.expectEqual(errOf(.AGAIN), @call(.auto, call, args));
    try testing.expectEqual(ms * std.time.ns_per_ms, try monotonicNs() - before);
}

var accepted: std.atomic.Value(usize) = .init(0);

fn acceptsOne(listener: usize) void {
    accepted.store(ok(sys(.accept, listener, 0, 0, 0)) catch 0, .seq_cst);
}

fn writesOneByteLater(fd: usize) void {
    sleepsMs(10);
    _ = sys(.write, fd, @intFromPtr("x"), 1, 0);
}

fn socketTimeouts(env: *Env) !void {
    var buf: [64 * 1024]u8 = @splat(7);

    // A listener's `accept`.
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, listener, 0, 0, 0);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7300);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    _ = try ok(setTimeout(listener, so_rcvtimeo, 0, 50_000));
    try expectTimesOut(50, sys, .{ .accept, listener, 0, 0, 0 });

    // A connected stream: a read with nothing coming, then one that gets
    // what arrives in time.
    _ = try ok(setTimeout(listener, so_rcvtimeo, 0, 0));
    // An accepted socket has its listener's timeouts.
    _ = try ok(setTimeout(listener, so_sndtimeo, 0, 7_000));
    accepted.store(0, .seq_cst);
    var server = try env.io.concurrent(acceptsOne, .{listener});
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, client, 0, 0, 0);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    server.await(env.io);
    const conn = accepted.load(.seq_cst);
    try testing.expect(conn != 0);
    defer _ = sys(.close, conn, 0, 0, 0);
    try testing.expectEqual(Timeval{ .sec = 0, .usec = 7_000 }, try getTimeout(conn, so_sndtimeo));
    try testing.expectEqual(Timeval{ .sec = 0, .usec = 0 }, try getTimeout(conn, so_rcvtimeo));
    _ = try ok(setTimeout(client, so_rcvtimeo, 0, 30_000));
    try testing.expectEqual(Timeval{ .sec = 0, .usec = 30_000 }, try getTimeout(client, so_rcvtimeo));
    try expectTimesOut(30, sys, .{ .read, client, @intFromPtr(&buf), buf.len, 0 });
    try expectTimesOut(30, sys6, .{ .recvfrom, client, @intFromPtr(&buf), buf.len, 0, 0, 0 });
    var writer = try env.io.concurrent(writesOneByteLater, .{conn});
    try testing.expectEqual(@as(isize, 1), sys(.read, client, @intFromPtr(&buf), buf.len, 0));
    writer.await(env.io);

    // A write to a peer that reads nothing: what fit, then `EAGAIN`.
    _ = try ok(setTimeout(client, so_sndtimeo, 0, 20_000));
    var sent: usize = 0;
    var timed_out = false;
    for (0..1000) |_| {
        const rc = sys(.write, client, @intFromPtr(&buf), buf.len, 0);
        if (rc == errOf(.AGAIN)) {
            timed_out = true;
            break;
        }
        sent += try ok(rc);
    }
    try testing.expect(timed_out and sent > 0);

    // Negative seconds: over at once. 0 and 0: none. Linux's errors.
    _ = try ok(setTimeout(client, so_rcvtimeo, -1, 0));
    try expectTimesOut(0, sys, .{ .read, client, @intFromPtr(&buf), buf.len, 0 });
    _ = try ok(setTimeout(client, so_rcvtimeo, 0, 0));
    try testing.expectEqual(Timeval{ .sec = 0, .usec = 0 }, try getTimeout(client, so_rcvtimeo));
    try testing.expectEqual(errOf(.DOM), setTimeout(client, so_rcvtimeo, 1, 1_000_000));
    try testing.expectEqual(errOf(.DOM), setTimeout(client, so_rcvtimeo, 1, -1));
    const tv: Timeval = .{ .sec = 1, .usec = 0 };
    try testing.expectEqual(errOf(.INVAL), sys6(.setsockopt, client, 1, so_rcvtimeo, @intFromPtr(&tv), 8, 0));
    // The 64-bit option numbers are the same option.
    _ = try ok(sys6(.setsockopt, client, 1, 66, @intFromPtr(&tv), @sizeOf(Timeval), 0));
    try testing.expectEqual(tv, try getTimeout(client, so_rcvtimeo));

    // Datagrams: bound, and not bound (nothing can come).
    const bound = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, bound, 0, 0, 0);
    const there = sockaddr(.{ 127, 0, 0, 1 }, 9300);
    _ = try ok(sys(.bind, bound, @intFromPtr(&there), @sizeOf(SockaddrIn), 0));
    _ = try ok(setTimeout(bound, so_rcvtimeo, 0, 25_000));
    try expectTimesOut(25, sys6, .{ .recvfrom, bound, @intFromPtr(&buf), buf.len, 0, 0, 0 });
    const unbound = try ok(sys(.socket, 2, 2, 0, 0));
    defer _ = sys(.close, unbound, 0, 0, 0);
    _ = try ok(setTimeout(unbound, so_rcvtimeo, 0, 5_000));
    try expectTimesOut(5, sys, .{ .read, unbound, @intFromPtr(&buf), buf.len, 0 });

    // A listener shut down while a timed `accept` waits: `EINVAL` then,
    // as without a timeout.
    const stopped = try ok(sys(.socket, 2, 1, 0, 0));
    defer _ = sys(.close, stopped, 0, 0, 0);
    const stop_at = sockaddr(.{ 127, 0, 0, 1 }, 7301);
    _ = try ok(sys(.bind, stopped, @intFromPtr(&stop_at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, stopped, 8, 0, 0));
    _ = try ok(setTimeout(stopped, so_rcvtimeo, 0, 50_000));
    var stopper = try env.io.concurrent(shutsDown, .{stopped});
    try testing.expectEqual(errOf(.INVAL), sys(.accept, stopped, 0, 0, 0));
    stopper.await(env.io);

    // A pair: the timeout is the socket's, so a duplicate has it.
    const pair = try socketPair(0);
    defer for (pair) |fd| {
        _ = sys(.close, fd, 0, 0, 0);
    };
    _ = try ok(setTimeout(pair[0], so_rcvtimeo, 0, 15_000));
    const copy = try ok(sys(.dup, pair[0], 0, 0, 0));
    defer _ = sys(.close, copy, 0, 0, 0);
    try expectTimesOut(15, sys, .{ .read, copy, @intFromPtr(&buf), buf.len, 0 });
    _ = try ok(setTimeout(copy, so_rcvtimeo, 0, 3_000));
    try expectTimesOut(3, sys, .{ .read, pair[0], @intFromPtr(&buf), buf.len, 0 });
    _ = try ok(setTimeout(pair[0], so_sndtimeo, 0, 4_000));
    var pair_sent: usize = 0;
    while (true) {
        const rc = sys(.write, pair[0], @intFromPtr(&buf), buf.len, 0);
        if (rc == errOf(.AGAIN)) break;
        pair_sent += try ok(rc);
        try testing.expect(pair_sent < 1 << 20);
    }
    try testing.expect(pair_sent > 0);
}

test "system-call mode: SO_RCVTIMEO and SO_SNDTIMEO expire in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, socketTimeouts, .{ .iterations = 30, .mode = .syscalls });
}

// --- flock ------------------------------------------------------------------------

const lock_sh = 1;
const lock_ex = 2;
const lock_nb = 4;
const lock_un = 8;

fn flock(fd: usize, op: usize) isize {
    return sys(.flock, fd, op, 0, 0);
}

fn unlocksLater(fd: usize) void {
    sleepsMs(10);
    _ = flock(fd, lock_un);
}

fn flocks(env: *Env) !void {
    const a = try open("lockfile", o_creat | o_rdwr);
    const b = try open("lockfile", o_rdonly);
    defer close(b);

    // Two opens of one file are two holders; a duplicate is the same one.
    _ = try ok(flock(a, lock_ex));
    try testing.expectEqual(errOf(.AGAIN), flock(b, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(b, lock_sh | lock_nb));
    const a2 = try ok(sys(.dup, a, 0, 0, 0));
    try testing.expectEqual(@as(isize, 0), flock(a2, lock_ex | lock_nb));
    // A `flock` lock and a byte-range lock are not in each other's way,
    // and one open file can hold both. `struct flock`: its type first,
    // the rest 0, the whole file.
    var range: [32]u8 = @splat(0);
    // `b` reads-locks the file while `a` holds an exclusive `flock`.
    _ = try ok(sys(.fcntl, b, 37, @intFromPtr(&range), 0)); // F_OFD_SETLK
    // `F_OFD_GETLK` of a write lock through `a` sees `b`'s range, not its
    // own `flock`; with `b`'s range gone it sees nothing.
    std.mem.writeInt(i16, range[0..2], 1, .little); // F_WRLCK
    _ = try ok(sys(.fcntl, a, 36, @intFromPtr(&range), 0)); // F_OFD_GETLK
    try testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, range[0..2], .little)); // F_RDLCK, b's
    range = @splat(0);
    std.mem.writeInt(i16, range[0..2], 2, .little); // F_UNLCK
    _ = try ok(sys(.fcntl, b, 37, @intFromPtr(&range), 0));
    std.mem.writeInt(i16, range[0..2], 1, .little);
    _ = try ok(sys(.fcntl, a, 36, @intFromPtr(&range), 0));
    try testing.expectEqual(@as(i16, 2), std.mem.readInt(i16, range[0..2], .little)); // F_UNLCK: none
    // `a` write-locks bytes and lets them go: its `flock` stays.
    range = @splat(0);
    std.mem.writeInt(i16, range[0..2], 1, .little);
    std.mem.writeInt(i64, range[16..24], 10, .little); // l_len
    _ = try ok(sys(.fcntl, a, 37, @intFromPtr(&range), 0));
    std.mem.writeInt(i16, range[0..2], 2, .little);
    _ = try ok(sys(.fcntl, a, 37, @intFromPtr(&range), 0));
    try testing.expectEqual(errOf(.AGAIN), flock(b, lock_sh | lock_nb));
    // And a byte-range lock another open file holds does not stop a
    // `flock`: `b` holds one while `a` lets go and takes its lock again.
    range = @splat(0);
    _ = try ok(sys(.fcntl, b, 37, @intFromPtr(&range), 0)); // F_RDLCK (b is read-only)
    _ = try ok(flock(a, lock_un));
    _ = try ok(flock(a, lock_ex | lock_nb));
    std.mem.writeInt(i16, range[0..2], 2, .little);
    _ = try ok(sys(.fcntl, b, 37, @intFromPtr(&range), 0));
    // A wait, in virtual time, until the holder lets go.
    var releaser = try env.io.concurrent(unlocksLater, .{a});
    const before = try monotonicNs();
    _ = try ok(flock(b, lock_sh));
    try testing.expectEqual(10 * std.time.ns_per_ms, try monotonicNs() - before);
    releaser.await(env.io);
    // Shared with shared.
    _ = try ok(flock(a, lock_sh | lock_nb));
    // A change that cannot be made at once, asked not to wait: the lock
    // held before is given up all the same, as on Linux.
    try testing.expectEqual(errOf(.AGAIN), flock(a, lock_ex | lock_nb));
    _ = try ok(flock(b, lock_ex | lock_nb));
    // The last descriptor of the open file takes its lock with it.
    _ = flock(b, lock_un);
    _ = try ok(flock(a, lock_sh));
    _ = try ok(flock(a2, lock_ex | lock_nb));
    close(a);
    try testing.expectEqual(errOf(.AGAIN), flock(b, lock_sh | lock_nb));
    close(a2);
    _ = try ok(flock(b, lock_sh | lock_nb));
    // Linux's errors.
    try testing.expectEqual(errOf(.INVAL), flock(b, 0));
    try testing.expectEqual(errOf(.INVAL), flock(b, lock_sh | lock_ex));
    try testing.expectEqual(errOf(.INVAL), flock(b, lock_nb));
    try testing.expectEqual(errOf(.BADF), flock(a, lock_sh));
    // std's own: `File.lock`, `tryLock` and the `lock` option of an open.
    const io = std.Options.debug_io;
    const first = try std.Io.Dir.cwd().openFile(io, "lockfile", .{ .mode = .read_write });
    defer first.close(io);
    _ = flock(b, lock_un);
    try first.lock(io, .exclusive);
    const second = try std.Io.Dir.cwd().openFile(io, "lockfile", .{});
    defer second.close(io);
    try testing.expect(!try second.tryLock(io, .shared));
    first.unlock(io);
    try testing.expect(try second.tryLock(io, .shared));
    try testing.expectError(error.WouldBlock, std.Io.Dir.cwd().openFile(io, "lockfile", .{ .lock = .exclusive, .lock_nonblocking = true }));
}

fn sharesAWait(fd: usize) void {
    _ = flock(fd, lock_sh);
}

var flock_result: isize = 0;

fn waitsExclusive(fd: usize) void {
    flock_result = flock(fd, lock_ex);
}

/// Two tasks waiting through one open file, and a file closed under a
/// task waiting through it.
fn flocksSharedWaits(env: *Env) !void {
    const holder = try open("shared", o_creat | o_rdwr);
    defer close(holder);
    const f = try open("shared", o_rdwr);
    defer close(f);
    const other = try open("shared", o_rdwr);
    defer close(other);
    _ = try ok(flock(holder, lock_ex));
    var one = try env.io.concurrent(sharesAWait, .{f});
    var two = try env.io.concurrent(sharesAWait, .{f});
    sleepsMs(5);
    _ = try ok(flock(holder, lock_un));
    one.await(env.io);
    two.await(env.io);
    // `f` holds one shared lock, which one unlock gives up.
    try testing.expectEqual(errOf(.AGAIN), flock(other, lock_ex | lock_nb));
    _ = try ok(flock(f, lock_un));
    _ = try ok(flock(other, lock_ex | lock_nb));
    _ = try ok(flock(other, lock_un));

    // Closed while its task waits: the call goes on waiting until the
    // lock is free, then returns, and nothing is held.
    _ = try ok(flock(holder, lock_ex));
    const g = try open("shared", o_rdwr);
    flock_result = -1;
    var waiter = try env.io.concurrent(waitsExclusive, .{g});
    sleepsMs(5);
    close(g);
    sleepsMs(5);
    try testing.expectEqual(@as(isize, -1), flock_result);
    _ = try ok(flock(holder, lock_un));
    waiter.await(env.io);
    try testing.expectEqual(@as(isize, 0), flock_result);
    _ = try ok(flock(other, lock_ex | lock_nb));
}

test "system-call mode: flock locks the whole file for its open file, shared or exclusive, and waits in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, flocks, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, flocksSharedWaits, .{ .iterations = 20, .mode = .syscalls });
}

/// Two tasks each holding one file and waiting for the other's: every
/// task waits, which the simulator reports, where Linux would wait
/// forever.
fn flockDeadlock(env: *Env) !void {
    const x = try open("x", o_creat | o_rdwr);
    const y = try open("y", o_creat | o_rdwr);
    _ = try ok(flock(x, lock_ex));
    var other = try env.io.concurrent(holdsYThenX, .{});
    sleepsMs(1);
    _ = flock(y, lock_ex);
    other.await(env.io);
}

fn holdsYThenX() void {
    const y = open("y", o_rdwr) catch return;
    const x = open("x", o_rdwr) catch return;
    _ = flock(y, lock_ex);
    sleepsMs(5);
    _ = flock(x, lock_ex);
}

test "system-call mode: two tasks each waiting for the other's flock is a deadlock" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.Deadlock, tardis.check(gpa, flockDeadlock, .{ .iterations = 1, .mode = .syscalls, .report = false }));
}

// --- timerfd ----------------------------------------------------------------------

const ItimerSpec = extern struct { interval: Timespec, value: Timespec };
const tfd_abstime = 1;
const ms_ns = std.time.ns_per_ms;

fn spec(interval_ns: u64, value_ns: u64) ItimerSpec {
    return .{
        .interval = .{ .sec = @intCast(interval_ns / std.time.ns_per_s), .nsec = @intCast(interval_ns % std.time.ns_per_s) },
        .value = .{ .sec = @intCast(value_ns / std.time.ns_per_s), .nsec = @intCast(value_ns % std.time.ns_per_s) },
    };
}

fn timerSet(fd: usize, flags: usize, interval_ns: u64, value_ns: u64) isize {
    const new = spec(interval_ns, value_ns);
    return sys(.timerfd_settime, fd, flags, @intFromPtr(&new), 0);
}

fn timerGet(fd: usize) !ItimerSpec {
    var out: ItimerSpec = undefined;
    _ = try ok(sys(.timerfd_gettime, fd, @intFromPtr(&out), 0, 0));
    return out;
}

/// A read of the expiries since the last.
fn expiries(fd: usize) !u64 {
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 8), try ok(sys(.read, fd, @intFromPtr(&buf), buf.len, 0)));
    return std.mem.readInt(u64, &buf, .little);
}

fn timerfds(env: *Env) !void {
    _ = env;
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0)); // CLOCK_MONOTONIC
    defer close(t);

    // Once, 30 ms from now: a read waits for it, in virtual time.
    var before = try monotonicNs();
    _ = try ok(timerSet(t, 0, 0, 30 * ms_ns));
    try testing.expectEqual(@as(u64, 1), try expiries(t));
    try testing.expectEqual(30 * ms_ns, try monotonicNs() - before);
    try testing.expectEqual(spec(0, 0), try timerGet(t));

    // Every 10 ms: 35 ms later, three expiries, and 5 ms to the next.
    _ = try ok(timerSet(t, 0, 10 * ms_ns, 10 * ms_ns));
    sleepsMs(35);
    try testing.expectEqual(spec(10 * ms_ns, 5 * ms_ns), try timerGet(t));
    try testing.expectEqual(@as(u64, 3), try expiries(t));
    // `timerfd_settime` gives what was set, and a new setting forgets
    // the expiries not read.
    sleepsMs(12);
    var old: ItimerSpec = undefined;
    const off = spec(0, 0);
    _ = try ok(sys(.timerfd_settime, t, 0, @intFromPtr(&off), @intFromPtr(&old)));
    try testing.expectEqual(spec(10 * ms_ns, 3 * ms_ns), old);
    try testing.expectEqual(spec(0, 0), try timerGet(t));

    // Absolute times on the timer's clock: ahead, and overdue (what it
    // missed counts).
    const now = try monotonicNs();
    before = now;
    _ = try ok(timerSet(t, tfd_abstime, 0, now + 20 * ms_ns));
    try testing.expectEqual(@as(u64, 1), try expiries(t));
    try testing.expectEqual(20 * ms_ns, try monotonicNs() - before);
    const later = try monotonicNs();
    _ = try ok(timerSet(t, tfd_abstime, 10 * ms_ns, later - 25 * ms_ns));
    try testing.expectEqual(@as(u64, 3), try expiries(t));
    try testing.expectEqual(spec(10 * ms_ns, 5 * ms_ns), try timerGet(t));
    _ = try ok(timerSet(t, 0, 0, 0));

    // Not blocking: nothing yet.
    const quick = try ok(sys(.timerfd_create, 1, o_nonblock, 0, 0));
    defer close(quick);
    var buf: [8]u8 = undefined;
    try testing.expectEqual(errOf(.AGAIN), sys(.read, quick, @intFromPtr(&buf), buf.len, 0));

    // `poll` wakes when it expires.
    _ = try ok(timerSet(quick, 0, 0, 15 * ms_ns));
    var p: PollFd = .{ .fd = @intCast(quick), .events = pollin, .revents = 0 };
    before = try monotonicNs();
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&p), 1, @as(u32, @bitCast(@as(i32, -1))), 0));
    try testing.expectEqual(@as(i16, pollin), p.revents);
    try testing.expectEqual(15 * ms_ns, try monotonicNs() - before);
    try testing.expectEqual(@as(u64, 1), try expiries(quick));

    // `epoll`, edge-triggered, every 5 ms: one report for each expiry
    // read, each 5 ms after the last.
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close(ep);
    _ = try ok(epollAdd(ep, 1, quick, epollin | epollet, 7));
    _ = try ok(timerSet(quick, 0, 5 * ms_ns, 5 * ms_ns));
    var events: [4]EpollEvent = undefined;
    for (0..3) |_| {
        before = try monotonicNs();
        try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, -1));
        try testing.expectEqual(@as(u64, 7), events[0].data);
        try testing.expectEqual(5 * ms_ns, try monotonicNs() - before);
        try testing.expectEqual(@as(u64, 1), try expiries(quick));
    }
    _ = try ok(timerSet(quick, 0, 0, 0));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 20));

    // A duplicate is the same timer.
    const copy = try ok(sys(.dup, t, 0, 0, 0));
    defer close(copy);
    _ = try ok(timerSet(copy, 0, 0, 1 * ms_ns));
    try testing.expectEqual(@as(u64, 1), try expiries(t));

    // Linux's errors.
    try testing.expectEqual(errOf(.INVAL), sys(.timerfd_create, 3, 0, 0, 0)); // CLOCK_THREAD_CPUTIME_ID
    try testing.expectEqual(errOf(.PERM), sys(.timerfd_create, 9, 0, 0, 0)); // CLOCK_BOOTTIME_ALARM
    try testing.expectEqual(errOf(.INVAL), sys(.timerfd_create, 1, 1, 0, 0));
    const bad: ItimerSpec = .{ .interval = .{ .sec = 0, .nsec = 0 }, .value = .{ .sec = 0, .nsec = std.time.ns_per_s } };
    try testing.expectEqual(errOf(.INVAL), sys(.timerfd_settime, t, 0, @intFromPtr(&bad), 0));
    try testing.expectEqual(errOf(.INVAL), timerSet(t, 4, 0, ms_ns));
    try testing.expectEqual(errOf(.INVAL), sys(.read, t, @intFromPtr(&buf), 4, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.write, t, @intFromPtr(&buf), 8, 0));
    const efd = try ok(sys(.eventfd2, 0, 0, 0, 0));
    defer close(efd);
    try testing.expectEqual(errOf(.INVAL), timerSet(efd, 0, 0, ms_ns));
}

test "system-call mode: timerfd expires in virtual time, for read, poll and epoll" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timerfds, .{ .iterations = 20, .mode = .syscalls });
}

fn realtimeNs() !i128 {
    var ts: Timespec = undefined;
    if (sys(.clock_gettime, 0, @intFromPtr(&ts), 0, 0) != 0) return error.ClockFailed;
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn armsLater(fd: usize) void {
    sleepsMs(5);
    _ = timerSet(fd, 0, 0, 10 * ms_ns);
}

/// Other tasks, other clocks, and edges.
fn timerfdsTogether(env: *Env) !void {
    // A read waiting on a disarmed timer, which another task arms.
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    defer close(t);
    var arming = try env.io.concurrent(armsLater, .{t});
    var before = try monotonicNs();
    try testing.expectEqual(@as(u64, 1), try expiries(t));
    try testing.expectEqual(15 * ms_ns, try monotonicNs() - before);
    arming.await(env.io);

    // Edge-triggered and not read: reported once, not again.
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close(ep);
    _ = try ok(epollAdd(ep, 1, t, epollin | epollet, 1));
    _ = try ok(timerSet(t, 0, 0, 5 * ms_ns));
    var events: [4]EpollEvent = undefined;
    try testing.expectEqual(@as(usize, 1), try epollWait(ep, &events, -1));
    try testing.expectEqual(@as(usize, 0), try epollWait(ep, &events, 10));
    try testing.expectEqual(@as(u64, 1), try expiries(t));

    // `CLOCK_REALTIME`, an absolute time on it.
    const real = try ok(sys(.timerfd_create, 0, 0, 0, 0));
    defer close(real);
    const at: u64 = @intCast(try realtimeNs() + 10 * ms_ns);
    before = try monotonicNs();
    _ = try ok(timerSet(real, tfd_abstime, 0, at));
    try testing.expectEqual(@as(u64, 1), try expiries(real));
    try testing.expectEqual(10 * ms_ns, try monotonicNs() - before);

    // A timer call on a descriptor that is not a timer: a file, a closed
    // one.
    const file = try open("not-a-timer", o_creat | o_rdwr);
    try testing.expectEqual(errOf(.INVAL), timerSet(file, 0, 0, ms_ns));
    var out: ItimerSpec = undefined;
    try testing.expectEqual(errOf(.INVAL), sys(.timerfd_gettime, file, @intFromPtr(&out), 0, 0));
    close(file);
    try testing.expectEqual(errOf(.BADF), timerSet(file, 0, 0, ms_ns));
}

/// Under clock drift: a timer expires when its own clock says so, never
/// before.
fn timerfdUnderDrift(env: *Env) !void {
    _ = env;
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    defer close(t);
    const before = try monotonicNs();
    _ = try ok(timerSet(t, 0, 0, 30 * ms_ns));
    try testing.expectEqual(@as(u64, 1), try expiries(t));
    const took = try monotonicNs() - before;
    try testing.expect(took >= 30 * ms_ns and took < 30 * ms_ns + std.time.ns_per_us);
    const target = try monotonicNs() + 20 * ms_ns;
    _ = try ok(timerSet(t, tfd_abstime, 0, target));
    try testing.expectEqual(@as(u64, 1), try expiries(t));
    try testing.expect(try monotonicNs() >= target);
    // Every 7 ms, read after 50 ms of its clock: 7 expiries.
    _ = try ok(timerSet(t, 0, 7 * ms_ns, 7 * ms_ns));
    const start = try monotonicNs();
    sleepsMs(50);
    try testing.expect(try monotonicNs() - start >= 50 * ms_ns);
    try testing.expectEqual(@as(u64, 7), try expiries(t));
}

fn readsDisarmed(env: *Env) !void {
    _ = env;
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    defer close(t);
    _ = try expiries(t);
}

test "system-call mode: timerfd with other tasks, the real-time clock, clock drift, and a read that can never end" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timerfdsTogether, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, timerfdUnderDrift, .{ .iterations = 40, .mode = .syscalls, .swarm = false, .faults = .{ .clock_drift_ppm_max = 5000 } });
    try testing.expectError(error.Deadlock, tardis.check(gpa, readsDisarmed, .{ .iterations = 1, .mode = .syscalls, .report = false }));
}

// --- timeouts under clock drift ----------------------------------------------------

/// Runs `call`, whose timeout is `ms`, and checks that the node's own
/// clock moved that much, no less and no more than the rounding.
fn expectTimedOnOwnClock(ms: u64, expected: isize, call: anytype, args: anytype) !void {
    const before = try monotonicNs();
    try testing.expectEqual(expected, @call(.auto, call, args));
    const took = try monotonicNs() - before;
    try testing.expect(took >= ms * ms_ns and took < ms * ms_ns + std.time.ns_per_us);
}

fn timeoutsUnderDrift(env: *Env) !void {
    _ = env;
    var none: PollFd = .{ .fd = -1, .events = 0, .revents = 0 };
    try expectTimedOnOwnClock(50, 0, sys, .{ .poll, @intFromPtr(&none), 1, 50, 0 });
    const ts: Timespec = .{ .sec = 0, .nsec = 40 * ms_ns };
    try expectTimedOnOwnClock(40, 0, sys, .{ .ppoll, @intFromPtr(&none), 1, @intFromPtr(&ts), 0 });
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close(ep);
    var events: [1]EpollEvent = undefined;
    try expectTimedOnOwnClock(30, 0, sys, .{ .epoll_wait, ep, @intFromPtr(&events), 1, 30 });
    const pwait: Timespec = .{ .sec = 0, .nsec = 25 * ms_ns };
    try expectTimedOnOwnClock(25, 0, sys6, .{ .epoll_pwait2, ep, @intFromPtr(&events), 1, @intFromPtr(&pwait), 0, 8 });
    // A pair's read, and none at all with a timeout already over.
    const pair = try socketPair(0);
    defer for (pair) |fd| close(fd);
    _ = try ok(setTimeout(pair[0], so_rcvtimeo, 0, 15_000));
    var byte: [1]u8 = undefined;
    try expectTimedOnOwnClock(15, errOf(.AGAIN), sys, .{ .read, pair[0], @intFromPtr(&byte), 1, 0 });
    try expectTimedOnOwnClock(0, 0, sys, .{ .poll, @intFromPtr(&none), 1, 0, 0 });
    const u = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(u);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9400);
    _ = try ok(sys(.bind, u, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(setTimeout(u, so_rcvtimeo, 0, 20_000));
    var buf: [8]u8 = undefined;
    try expectTimedOnOwnClock(20, errOf(.AGAIN), sys, .{ .read, u, @intFromPtr(&buf), buf.len, 0 });
}

test "system-call mode: poll, ppoll, epoll_wait and a socket's timeout end by the node's own clock under drift" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timeoutsUnderDrift, .{ .iterations = 40, .mode = .syscalls, .swarm = false, .faults = .{ .clock_drift_ppm_max = 5000 } });
}

// --- named Unix-domain sockets -----------------------------------------------------

const SockaddrUn = extern struct { family: u16 = 1, path: [108]u8 = @splat(0) };

/// A path's address, and its length as a program passes it.
fn unixAddr(path: []const u8) struct { SockaddrUn, usize } {
    var a: SockaddrUn = .{};
    @memcpy(a.path[0..path.len], path);
    return .{ a, 2 + path.len + 1 };
}

/// An abstract name's address (`name` without its leading zero).
fn abstractAddr(name: []const u8) struct { SockaddrUn, usize } {
    var a: SockaddrUn = .{};
    @memcpy(a.path[1..][0..name.len], name);
    return .{ a, 2 + 1 + name.len };
}

fn unixSocket(flags: usize) !usize {
    return ok(sys(.socket, 1, 1 | flags, 0, 0)); // AF_UNIX, SOCK_STREAM
}

fn unixListening(path: []const u8) !usize {
    const fd = try unixSocket(0);
    const a, const len = unixAddr(path);
    _ = try ok(sys(.bind, fd, @intFromPtr(&a), len, 0));
    _ = try ok(sys(.listen, fd, 4, 0, 0));
    return fd;
}

fn unixConnected(path: []const u8) !usize {
    const fd = try unixSocket(0);
    const a, const len = unixAddr(path);
    _ = try ok(sys(.connect, fd, @intFromPtr(&a), len, 0));
    return fd;
}

/// The name `getsockname` or `getpeername` gives: what follows the family.
fn nameOf(call: linux.SYS, fd: usize, buf: *SockaddrUn) ![]const u8 {
    var len: u32 = @sizeOf(SockaddrUn);
    _ = try ok(sys(call, fd, @intFromPtr(buf), @intFromPtr(&len), 0));
    try testing.expectEqual(@as(u16, 1), buf.family);
    return buf.path[0 .. len - 2];
}

fn pingsServer() void {
    const c = unixConnected("/srv.sock") catch return;
    defer close(c);
    writeAll(c, "ping") catch return;
    var back: [4]u8 = undefined;
    readAll(c, &back) catch return;
}

fn unixSockets(env: *Env) !void {
    // A server on a path, a client in another task.
    const srv = try unixListening("/srv.sock");
    var name: SockaddrUn = undefined;
    try testing.expectEqualSlices(u8, "/srv.sock\x00", try nameOf(.getsockname, srv, &name));
    // Its file is there, and stays after the socket closes.
    var st: [144]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.newfstatat, cwd, @intFromPtr("/srv.sock"), @intFromPtr(&st), 0));
    // The name is taken.
    const again = try unixSocket(0);
    const srv_addr, const srv_len = unixAddr("/srv.sock");
    try testing.expectEqual(errOf(.ADDRINUSE), sys(.bind, again, @intFromPtr(&srv_addr), srv_len, 0));
    close(again);
    var client = try env.io.concurrent(pingsServer, .{});
    const conn = try ok(sys(.accept, srv, 0, 0, 0));
    var got: [4]u8 = undefined;
    try readAll(conn, &got);
    try testing.expectEqualStrings("ping", &got);
    try writeAll(conn, "pong");
    // The accepted socket has the listener's name; its client has none.
    try testing.expectEqualSlices(u8, "/srv.sock\x00", try nameOf(.getsockname, conn, &name));
    try testing.expectEqualSlices(u8, "", try nameOf(.getpeername, conn, &name));
    client.await(env.io);
    close(conn);

    // A client sees the server's name as its peer's.
    const c = try unixConnected("/srv.sock");
    try testing.expectEqualSlices(u8, "/srv.sock\x00", try nameOf(.getpeername, c, &name));
    const conn2 = try ok(sys(.accept4, srv, 0, 0, o_nonblock));
    // Nothing more to accept: a non-blocking listener says so.
    _ = try ok(sys(.fcntl, srv, 4, o_nonblock, 0)); // F_SETFL
    try testing.expectEqual(errOf(.AGAIN), sys(.accept, srv, 0, 0, 0));
    _ = try ok(sys(.fcntl, srv, 4, 0, 0));
    close(conn2);
    close(c);

    // `poll` on a listener: readable once a connection waits.
    var p: PollFd = .{ .fd = @intCast(srv), .events = pollin, .revents = 0 };
    try testing.expectEqual(@as(isize, 0), sys(.poll, @intFromPtr(&p), 1, 0, 0));
    const waiting = try unixConnected("/srv.sock");
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&p), 1, 0, 0));
    // Closed with that connection not accepted: its client reads a reset,
    // once, then the end.
    close(srv);
    var byte: [1]u8 = undefined;
    try testing.expectEqual(errOf(.CONNRESET), sys(.read, waiting, @intFromPtr(&byte), 1, 0));
    try testing.expectEqual(@as(isize, 0), sys(.read, waiting, @intFromPtr(&byte), 1, 0));
    close(waiting);
    // No listener at the path now.
    const late = try unixSocket(0);
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, late, @intFromPtr(&srv_addr), srv_len, 0));
    close(late);
    // Removed, the path is free for another.
    _ = try ok(sys(.unlink, @intFromPtr("/srv.sock"), 0, 0, 0));
    const fresh = try unixListening("/srv.sock");
    const c3 = try unixConnected("/srv.sock");
    close(try ok(sys(.accept, fresh, 0, 0, 0)));
    close(c3);
    // Its file removed under it: the listener cannot be reached by the
    // path, though another file is made there.
    _ = try ok(sys(.unlink, @intFromPtr("/srv.sock"), 0, 0, 0));
    close(try open("/srv.sock", o_creat | o_rdwr));
    const lost = try unixSocket(0);
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, lost, @intFromPtr(&srv_addr), srv_len, 0));
    close(lost);
    close(fresh);

    // An abstract name: no file, and taken while bound.
    const abs = try unixSocket(0);
    const abs_addr, const abs_len = abstractAddr("tardis-abs");
    _ = try ok(sys(.bind, abs, @intFromPtr(&abs_addr), abs_len, 0));
    _ = try ok(sys(.listen, abs, 4, 0, 0));
    try testing.expectEqualSlices(u8, "\x00tardis-abs", try nameOf(.getsockname, abs, &name));
    const twin = try unixSocket(0);
    try testing.expectEqual(errOf(.ADDRINUSE), sys(.bind, twin, @intFromPtr(&abs_addr), abs_len, 0));
    _ = try ok(sys(.connect, twin, @intFromPtr(&abs_addr), abs_len, 0));
    const abs_conn = try ok(sys(.accept, abs, 0, 0, 0));
    try writeAll(twin, "x");
    try readAll(abs_conn, &byte);
    close(abs_conn);
    close(twin);

    // The backlog: with 0, one connection waits and the next would wait
    // for room (a non-blocking one says so).
    _ = try ok(sys(.listen, abs, 0, 0, 0));
    const first = try unixSocket(0);
    _ = try ok(sys(.connect, first, @intFromPtr(&abs_addr), abs_len, 0));
    const second = try unixSocket(o_nonblock);
    try testing.expectEqual(errOf(.AGAIN), sys(.connect, second, @intFromPtr(&abs_addr), abs_len, 0));
    close(second);
    close(first);
    close(abs);

    // `bind` with the family alone: a name of five hex digits.
    const auto = try unixSocket(0);
    var family_only: SockaddrUn = .{};
    _ = try ok(sys(.bind, auto, @intFromPtr(&family_only), 2, 0));
    const given = try nameOf(.getsockname, auto, &name);
    try testing.expectEqual(@as(usize, 6), given.len);
    try testing.expectEqual(@as(u8, 0), given[0]);
    close(auto);

    // Linux's errors.
    const e = try unixSocket(0);
    defer close(e);
    const none_addr, const none_len = unixAddr("/nothing-here");
    try testing.expectEqual(errOf(.NOENT), sys(.connect, e, @intFromPtr(&none_addr), none_len, 0));
    close(try open("/plain", o_creat | o_rdwr));
    const plain_addr, const plain_len = unixAddr("/plain");
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, e, @intFromPtr(&plain_addr), plain_len, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.listen, e, 1, 0, 0)); // not bound
    try testing.expectEqual(errOf(.INVAL), sys(.accept, e, 0, 0, 0)); // not listening
    try testing.expectEqual(errOf(.INVAL), sys(.read, e, @intFromPtr(&byte), 1, 0));
    try testing.expectEqual(errOf(.NOTCONN), sys(.write, e, @intFromPtr(&byte), 1, 0));
    try testing.expectEqual(errOf(.NOTCONN), sys(.getpeername, e, @intFromPtr(&name), @intFromPtr(&name), 0));
    try testing.expectEqual(errOf(.INVAL), sys(.bind, e, @intFromPtr(&none_addr), 1, 0));
    var inet_family: SockaddrUn = .{ .family = 2 };
    try testing.expectEqual(errOf(.INVAL), sys(.bind, e, @intFromPtr(&inet_family), 4, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.bind, e, @intFromPtr(&unixAddr("/no/dir.sock")[0]), unixAddr("/no/dir.sock")[1], 0));
}

test "system-call mode: named Unix-domain stream sockets, on a path and abstract" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, unixSockets, .{ .iterations = 20, .mode = .syscalls });
}

var unix_result: isize = 0;

fn acceptsUnix(listener: usize) void {
    unix_result = sys(.accept, listener, 0, 0, 0);
}

fn connectsTo(path: []const u8) void {
    const fd = unixSocket(0) catch return;
    const a, const len = unixAddr(path);
    unix_result = sys(.connect, fd, @intFromPtr(&a), len, 0);
}

/// The cases a review found, and a few more.
fn unixSocketsMore(env: *Env) !void {
    var name: SockaddrUn = undefined;
    const srv = try unixListening("/more.sock");
    defer close(srv);

    // Connected already; a listener connecting.
    const c = try unixConnected("/more.sock");
    const srv_addr, const srv_len = unixAddr("/more.sock");
    try testing.expectEqual(errOf(.ISCONN), sys(.connect, c, @intFromPtr(&srv_addr), srv_len, 0));
    const none_addr, const none_len = unixAddr("/missing.sock");
    try testing.expectEqual(errOf(.NOENT), sys(.connect, srv, @intFromPtr(&none_addr), none_len, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.connect, srv, @intFromPtr(&srv_addr), srv_len, 0));
    // Who is at the other end: this process, of the one user.
    var cred: [3]u32 = undefined;
    var cred_len: u32 = @sizeOf([3]u32);
    _ = try ok(sys6(.getsockopt, c, 1, 17, @intFromPtr(&cred), @intFromPtr(&cred_len), 0)); // SO_PEERCRED
    try testing.expectEqual(@as(u32, 1000), cred[1]);
    try testing.expect(cred[0] != 0);
    const loose = try unixSocket(0);
    _ = try ok(sys6(.getsockopt, loose, 1, 17, @intFromPtr(&cred), @intFromPtr(&cred_len), 0));
    try testing.expectEqual([3]u32{ 0, std.math.maxInt(u32), std.math.maxInt(u32) }, cred);
    // `shutdown` of a socket that is not connected: 0, as Linux.
    _ = try ok(sys(.shutdown, loose, 2, 0, 0));
    close(loose);
    close(try ok(sys(.accept, srv, 0, 0, 0)));
    close(c);

    // A connect waiting for room, which an `accept` makes.
    _ = try ok(sys(.listen, srv, 0, 0, 0));
    const first = try unixConnected("/more.sock");
    unix_result = 1;
    var second = try env.io.concurrent(connectsTo, .{"/more.sock"});
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 1), unix_result); // still waiting
    close(try ok(sys(.accept, srv, 0, 0, 0)));
    second.await(env.io);
    try testing.expectEqual(@as(isize, 0), unix_result);
    close(try ok(sys(.accept, srv, 0, 0, 0)));
    close(first);

    // A listener shut down for reading: a waiting `accept` fails with
    // `EINVAL`, and a `connect` is refused.
    const stop = try unixListening("/stop.sock");
    defer close(stop);
    unix_result = 1;
    var waiter = try env.io.concurrent(acceptsUnix, .{stop});
    sleepsMs(5);
    _ = try ok(sys(.shutdown, stop, 2, 0, 0));
    waiter.await(env.io);
    try testing.expectEqual(errOf(.INVAL), unix_result);
    const stop_addr, const stop_len = unixAddr("/stop.sock");
    const refused = try unixSocket(0);
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, refused, @intFromPtr(&stop_addr), stop_len, 0));
    close(refused);

    // An abstract name is free again once its listener is closed, though
    // a connection it accepted is still open.
    const abs = try unixSocket(0);
    const abs_addr, const abs_len = abstractAddr("tardis-again");
    _ = try ok(sys(.bind, abs, @intFromPtr(&abs_addr), abs_len, 0));
    _ = try ok(sys(.listen, abs, 1, 0, 0));
    const client = try unixSocket(0);
    _ = try ok(sys(.connect, client, @intFromPtr(&abs_addr), abs_len, 0));
    const taken = try ok(sys(.accept, abs, 0, 0, 0));
    try testing.expectEqualSlices(u8, "\x00tardis-again", try nameOf(.getsockname, taken, &name));
    close(abs);
    const again = try unixSocket(0);
    _ = try ok(sys(.bind, again, @intFromPtr(&abs_addr), abs_len, 0));
    close(again);
    close(taken);
    close(client);

    // A file renamed over a socket's: the path names that file now, and
    // reaches no listener.
    const r = try unixListening("/r.sock");
    defer close(r);
    close(try open("/other", o_creat | o_rdwr));
    _ = try ok(sys(.rename, @intFromPtr("/other"), @intFromPtr("/r.sock"), 0, 0));
    const r_addr, const r_len = unixAddr("/r.sock");
    const late = try unixSocket(0);
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, late, @intFromPtr(&r_addr), r_len, 0));
    close(late);

    // A datagram or packet socket of the Unix domain is refused, as
    // `syslog` expects of a machine without one.
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.socket, 1, 2, 0, 0)); // SOCK_DGRAM
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.socket, 1, 5, 0, 0)); // SOCK_SEQPACKET
}

test "system-call mode: Unix-domain sockets: connect, shutdown, names and files in the cases Linux has" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, unixSocketsMore, .{ .iterations = 20, .mode = .syscalls });
}

// --- MSG_PEEK on IPv4 sockets ------------------------------------------------------

const msg_peek_flag = 0x2;
const msg_dontwait_flag = 0x40;

fn recvFlags(fd: usize, buf: []u8, flags: usize) isize {
    return sys6(.recvfrom, fd, @intFromPtr(buf.ptr), buf.len, flags, 0, 0);
}

var peek_conn: std.atomic.Value(usize) = .init(0);

fn acceptsAndWrites(listener: usize) void {
    const c = ok(sys(.accept, listener, 0, 0, 0)) catch return;
    peek_conn.store(c, .seq_cst);
    writeAll(c, "hello") catch return;
    sleepsMs(10);
    writeAll(c, "later") catch return;
}

fn peeks(env: *Env) !void {
    // A stream: a look leaves the bytes for the read.
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(listener);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7500);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    peek_conn.store(0, .seq_cst);
    var server = try env.io.concurrent(acceptsAndWrites, .{listener});
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(client);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    var buf: [16]u8 = undefined;
    // Blocking: it waits for the bytes.
    var n = try ok(recvFlags(client, buf[0..3], msg_peek_flag));
    try testing.expectEqualStrings("hel", buf[0..n]);
    // Another look sees the same bytes again, and perhaps more: a write
    // may arrive in pieces. (A look does not wait while bytes are there,
    // so a loop of looks for more would never let the rest arrive.)
    n = try ok(recvFlags(client, &buf, msg_peek_flag));
    try testing.expect(n >= 3 and n <= 5);
    try testing.expectEqualStrings("hello"[0..n], buf[0..n]);
    try readAll(client, buf[0..5]);
    try testing.expectEqualStrings("hello", buf[0..5]);
    // Nothing now: a look that does not wait says so; one that waits
    // waits for the next bytes, and leaves them too.
    try testing.expectEqual(errOf(.AGAIN), recvFlags(client, &buf, msg_peek_flag | msg_dontwait_flag));
    n = try ok(recvFlags(client, &buf, msg_peek_flag));
    try testing.expect(n > 0 and n <= 5);
    try testing.expectEqualStrings("later"[0..n], buf[0..n]);
    try readAll(client, buf[0..5]);
    try testing.expectEqualStrings("later", buf[0..5]);
    server.await(env.io);
    // The end: a look sees it, as a read does.
    close(peek_conn.load(.seq_cst));
    try testing.expectEqual(@as(isize, 0), recvFlags(client, &buf, msg_peek_flag));
    try testing.expectEqual(@as(isize, 0), sys(.read, client, @intFromPtr(&buf), buf.len, 0));

    // Datagrams: a look sees the first, with its sender, and leaves it.
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(a);
    const b = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(b);
    const b_at = sockaddr(.{ 127, 0, 0, 1 }, 9500);
    _ = try ok(sys(.bind, b, @intFromPtr(&b_at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys6(.sendto, a, @intFromPtr("one"), 3, 0, @intFromPtr(&b_at), @sizeOf(SockaddrIn)));
    var from: SockaddrIn = undefined;
    var from_len: u32 = @sizeOf(SockaddrIn);
    n = try ok(sys6(.recvfrom, b, @intFromPtr(&buf), buf.len, msg_peek_flag, @intFromPtr(&from), @intFromPtr(&from_len)));
    try testing.expectEqualStrings("one", buf[0..n]);
    var a_name: SockaddrIn = undefined;
    var a_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, a, @intFromPtr(&a_name), @intFromPtr(&a_len), 0));
    try testing.expectEqual(a_name.port_be, from.port_be);
    n = try ok(recvFlags(b, buf[0..2], msg_peek_flag)); // cut to the buffer
    try testing.expectEqualStrings("on", buf[0..n]);
    n = try ok(recvFlags(b, &buf, 0));
    try testing.expectEqualStrings("one", buf[0..n]);
    try testing.expectEqual(errOf(.AGAIN), recvFlags(b, &buf, msg_peek_flag | msg_dontwait_flag));

    // Connected to `a`: a datagram from elsewhere is passed over by a look
    // as by a read.
    var a_loop = a_name;
    a_loop.addr = .{ 127, 0, 0, 1 };
    _ = try ok(sys(.connect, b, @intFromPtr(&a_loop), @sizeOf(SockaddrIn), 0));
    const other = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(other);
    _ = try ok(sys6(.sendto, other, @intFromPtr("stray"), 5, 0, @intFromPtr(&b_at), @sizeOf(SockaddrIn)));
    _ = try ok(sys6(.sendto, a, @intFromPtr("two"), 3, 0, @intFromPtr(&b_at), @sizeOf(SockaddrIn)));
    n = try ok(recvFlags(b, &buf, msg_peek_flag));
    try testing.expectEqualStrings("two", buf[0..n]);
    n = try ok(recvFlags(b, &buf, 0));
    try testing.expectEqualStrings("two", buf[0..n]);
    // Nothing is left: the datagram from elsewhere is gone whichever came
    // first.
    try testing.expectEqual(errOf(.AGAIN), recvFlags(b, &buf, msg_peek_flag | msg_dontwait_flag));
}

test "system-call mode: MSG_PEEK on a TCP stream and on datagrams leaves what it sees to be read" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // Datagrams are neither lost nor doubled here: the test counts them.
    try tardis.check(gpa, peeks, .{ .iterations = 30, .mode = .syscalls, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
}

// --- system-call mode's own tables, named when full (revision 148) ------------------

const SimLimit = tardis.Sim.Limit;

fn limitNamed(env: *Env, l: SimLimit) bool {
    return env.sim.limits_hit & (@as(u32, 1) << @backingInt(l)) != 0;
}

/// Opens with `make` until it fails; checks the failure is `err`, and
/// closes what it opened. How many it opened.
fn fillTable(opened: []usize, err: linux.E, make: anytype, args: anytype) !usize {
    var n: usize = 0;
    defer for (opened[0..n]) |fd| close(fd);
    while (n < opened.len) {
        const rc = @call(.auto, make, args);
        if (rc < 0) {
            try testing.expectEqual(errOf(err), rc);
            return n;
        }
        opened[n] = @intCast(rc);
        n += 1;
    }
    return error.TableNeverFull;
}

fn socketpairOrError() isize {
    var fds: [2]i32 = undefined;
    const rc = sys(.socketpair, 1, 1, 0, @intFromPtr(&fds));
    if (rc < 0) return rc;
    // One number for both: the other end is closed here.
    _ = sys(.close, fdu(fds[1]), 0, 0, 0);
    return fds[0];
}

fn fillsTables(env: *Env) !void {
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
    var opened: [300]usize = undefined;

    // Descriptors of pipes, pairs, eventfds and the rest: 128.
    try testing.expectEqual(@as(usize, 128), try fillTable(&opened, .MFILE, sys, .{ .eventfd2, 0, 0, 0, 0 }));
    try testing.expect(limitNamed(env, .sys_descriptors));
    // Pipes, two to a pair: 32 pairs, each kept by one end.
    try testing.expectEqual(@as(usize, 32), try fillTable(&opened, .MFILE, socketpairOrError, .{}));
    try testing.expect(limitNamed(env, .sys_pipes));
    // Epoll sets: 8.
    try testing.expectEqual(@as(usize, 8), try fillTable(&opened, .MFILE, sys, .{ .epoll_create1, 0, 0, 0, 0 }));
    try testing.expect(limitNamed(env, .sys_epoll_sets));
    // Unix-domain sockets not connected: 16.
    try testing.expectEqual(@as(usize, 16), try fillTable(&opened, .MFILE, sys, .{ .socket, 1, 1, 0, 0 }));
    try testing.expect(limitNamed(env, .sys_unix_sockets));
    // IPv4 sockets: 256.
    try testing.expectEqual(@as(usize, 256), try fillTable(&opened, .MFILE, sys, .{ .socket, 2, 1, 0, 0 }));
    try testing.expect(limitNamed(env, .sys_sockets));
    // Duplicates of a file: 64.
    const f = try open("dups", o_creat | o_rdwr);
    defer close(f);
    try testing.expectEqual(@as(usize, 64), try fillTable(&opened, .MFILE, sys, .{ .dup, f, 0, 0, 0 }));
    try testing.expect(limitNamed(env, .sys_duplicates));
    // Locked ranges: 128, every other byte.
    var range: [32]u8 = @splat(0); // struct flock, F_RDLCK
    var locked: usize = 0;
    while (locked < 200) : (locked += 1) {
        std.mem.writeInt(i64, range[8..16], @intCast(2 * locked), .little); // l_start
        std.mem.writeInt(i64, range[16..24], 1, .little); // l_len
        const rc = sys(.fcntl, f, 37, @intFromPtr(&range), 0); // F_OFD_SETLK
        if (rc < 0) {
            try testing.expectEqual(errOf(.NOLCK), rc);
            break;
        }
    }
    try testing.expectEqual(@as(usize, 128), locked);
    try testing.expect(limitNamed(env, .sys_lock_ranges));
    // Nothing else.
    const filled = [_]SimLimit{ .sys_descriptors, .sys_pipes, .sys_epoll_sets, .sys_unix_sockets, .sys_sockets, .sys_duplicates, .sys_lock_ranges };
    var mask: u32 = 0;
    for (filled) |l| mask |= @as(u32, 1) << @backingInt(l);
    try testing.expectEqual(mask, env.sim.limits_hit);
}

test "system-call mode: a table of its own that is full is named as a fixed limit of the simulation" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, fillsTables, .{ .iterations = 3, .mode = .syscalls, .report = false });
}

var threads_go: std.atomic.Value(bool) = .init(false);

fn waitsToGo() void {
    while (!threads_go.load(.acquire)) sleepsMs(1);
}

/// Threads started until one cannot be: with `tasks_max` above the
/// thread table, it is the table that runs out, and is named.
fn fillsThreads(env: *Env) !void {
    threads_go.store(false, .release);
    var started: [100]std.Thread = undefined;
    var n: usize = 0;
    defer {
        threads_go.store(true, .release);
        for (started[0..n]) |t| t.join();
    }
    while (n < started.len) : (n += 1) {
        started[n] = std.Thread.spawn(.{}, waitsToGo, .{}) catch break;
    }
    try testing.expectEqual(@as(usize, 64), n);
    try testing.expect(limitNamed(env, .sys_threads));
}

test "system-call mode: a full table of threads is named" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    var limits: tardis.Limits = .{};
    limits.tasks_max = 200;
    try tardis.check(gpa, fillsThreads, .{ .iterations = 2, .mode = .syscalls, .report = false, .limits = limits });
}

// --- MSG_WAITALL, sendmmsg and recvmmsg (revision 149) -----------------------------

const msg_waitall_flag = 0x100;
const msg_waitforone_flag = 0x10000;

const Mmsghdr = extern struct { hdr: Msghdr = .{}, len: u32 = 0 };

comptime {
    std.debug.assert(@sizeOf(Msghdr) == 56 and @sizeOf(Mmsghdr) == 64);
}

fn receiveTimeout(fd: usize, ms: i64) !void {
    const t: Timeval = .{ .sec = @divTrunc(ms, 1000), .usec = @rem(ms, 1000) * 1000 };
    _ = try ok(sys6(.setsockopt, fd, 1, 20, @intFromPtr(&t), @sizeOf(Timeval), 0)); // SOL_SOCKET, SO_RCVTIMEO
}

/// Writes each piece, a few milliseconds apart; then "xy", a pause longer
/// than the reader's timeout, "end", and closes.
fn writesPieces(fd: usize, pieces: []const []const u8) void {
    for (pieces) |piece| {
        writeAll(fd, piece) catch return;
        sleepsMs(5);
    }
    writeAll(fd, "xy") catch return;
    sleepsMs(200);
    writeAll(fd, "end") catch return;
    close(fd);
}

fn acceptsAndWritesPieces(listener: usize, pieces: []const []const u8) void {
    const c = ok(sys(.accept, listener, 0, 0, 0)) catch return;
    writesPieces(c, pieces);
}

const pieces_written = [_][]const u8{ "wait", "ing f", "or a", "ll", "abc", "defgh" };

/// The reader's side of `pieces_written`, the same on a TCP stream and
/// on a pair.
fn readsPieces(fd: usize) !void {
    var buf: [32]u8 = @splat('.');
    // One call, every piece: the read waits for all 15 bytes.
    try testing.expectEqual(@as(isize, 15), recvFlags(fd, buf[0..15], msg_waitall_flag));
    try testing.expectEqualStrings("waiting for all", buf[0..15]);
    // A message's every buffer is filled.
    buf = @splat('.');
    const into = [_]Iovec2{ vec(buf[0..3]), vec(buf[3..3]), vec(buf[3..8]) };
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = into.len };
    try testing.expectEqual(@as(isize, 8), sys(.recvmsg, fd, @intFromPtr(&msg), msg_waitall_flag, 0));
    try testing.expectEqualStrings("abcdefgh.", buf[0..9]);
    // The timeout ends the wait with what came: "xy" of ten.
    try receiveTimeout(fd, 50);
    try testing.expectEqual(@as(isize, 2), recvFlags(fd, buf[0..10], msg_waitall_flag));
    try testing.expectEqualStrings("xy", buf[0..2]);
    // With nothing at all, it fails as a read would.
    try testing.expectEqual(errOf(.AGAIN), recvFlags(fd, buf[0..10], msg_waitall_flag));
    // Not waiting, it is a read of what is there.
    try testing.expectEqual(errOf(.AGAIN), recvFlags(fd, buf[0..10], msg_waitall_flag | msg_dontwait_flag));
    // Without the timeout, the end stops it short.
    try receiveTimeout(fd, 0);
    try testing.expectEqual(@as(isize, 3), recvFlags(fd, buf[0..10], msg_waitall_flag));
    try testing.expectEqualStrings("end", buf[0..3]);
    try testing.expectEqual(@as(isize, 0), recvFlags(fd, buf[0..10], msg_waitall_flag));
}

fn waitsForAll(env: *Env) !void {
    // A TCP stream, whose reads the simulation also cuts short at random.
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(listener);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7600);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    var server = try env.io.concurrent(acceptsAndWritesPieces, .{ listener, @as([]const []const u8, &pieces_written) });
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(client);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    try readsPieces(client);
    server.await(env.io);

    // A pair of sockets.
    const pair = try socketPair(0);
    defer close(pair[0]);
    var writer = try env.io.concurrent(writesPieces, .{ pair[1], @as([]const []const u8, &pieces_written) });
    try readsPieces(pair[0]);
    writer.await(env.io);

    // A datagram socket ignores it: one datagram, however short.
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(a);
    const b = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(b);
    const b_at = sockaddr(.{ 127, 0, 0, 1 }, 9600);
    _ = try ok(sys(.bind, b, @intFromPtr(&b_at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys6(.sendto, a, @intFromPtr("one"), 3, 0, @intFromPtr(&b_at), @sizeOf(SockaddrIn)));
    var buf: [16]u8 = undefined;
    try testing.expectEqual(@as(isize, 3), recvFlags(b, &buf, msg_waitall_flag));
}

fn writesLate(fd: usize) void {
    sleepsMs(30);
    writeAll(fd, "ab") catch return;
    sleepsMs(30);
    writeAll(fd, "cd") catch return;
}

/// Found by review: one timeout for every buffer, and a wait for all that
/// is told not to wait.
fn waitsForAllOnce(env: *Env) !void {
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    var buf: [16]u8 = @splat('.');
    // Not waiting: what is there, a look included.
    try writeAll(pair[1], "xyz");
    try testing.expectEqual(@as(isize, 3), recvFlags(pair[0], buf[0..3], msg_peek_flag | msg_waitall_flag | msg_dontwait_flag));
    try testing.expectEqual(@as(isize, 3), recvFlags(pair[0], buf[0..10], msg_waitall_flag | msg_dontwait_flag));
    try testing.expectEqualStrings("xyz", buf[0..3]);
    // "ab" at 30 ms fills the first buffer; the second waits until the
    // one timeout of 50 ms ends, before "cd" at 60 ms (a timeout begun
    // again for it would last until 80 ms and take "cd").
    try receiveTimeout(pair[0], 50);
    var writer = try env.io.concurrent(writesLate, .{pair[1]});
    const into = [_]Iovec2{ vec(buf[0..2]), vec(buf[2..12]) };
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = into.len };
    try testing.expectEqual(@as(isize, 2), sys(.recvmsg, pair[0], @intFromPtr(&msg), msg_waitall_flag, 0));
    try testing.expectEqualStrings("ab", buf[0..2]);
    writer.await(env.io);
    try testing.expectEqual(@as(isize, 2), recvFlags(pair[0], buf[0..2], msg_waitall_flag));
    try testing.expectEqualStrings("cd", buf[0..2]);
}

test "system-call mode: MSG_WAITALL waits for the whole buffer on a stream, until the end or the timeout" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, waitsForAll, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
    try tardis.check(gpa, waitsForAllOnce, .{ .iterations = 30, .mode = .syscalls });
}

fn isWord(words: []const []const u8, got: []const u8) bool {
    for (words) |w| {
        if (std.mem.eql(u8, w, got)) return true;
    }
    return false;
}

fn batches(env: *Env) !void {
    _ = env;
    const a = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(a);
    const b = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(b);
    const b_at = sockaddr(.{ 127, 0, 0, 1 }, 9700);
    _ = try ok(sys(.bind, b, @intFromPtr(&b_at), @sizeOf(SockaddrIn), 0));
    var a_name: SockaddrIn = undefined;
    var a_len: u32 = @sizeOf(SockaddrIn);

    // Three datagrams in one call, each with its length.
    const words = [_][]const u8{ "one", "three", "seven!!" };
    var outs: [3][1]Iovec2 = undefined;
    var send: [3]Mmsghdr = undefined;
    for (words, 0..) |w, i| {
        outs[i] = .{vec(w)};
        send[i] = .{ .hdr = .{ .name = @intFromPtr(&b_at), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&outs[i]), .iovlen = 1 } };
    }
    try testing.expectEqual(@as(isize, 3), sys(.sendmmsg, a, @intFromPtr(&send), 3, 0));
    for (words, send) |w, m| try testing.expectEqual(@as(u32, @intCast(w.len)), m.len);
    _ = try ok(sys(.getsockname, a, @intFromPtr(&a_name), @intFromPtr(&a_len), 0));

    // Received in one call, waiting for each.
    var bufs: [4][8]u8 = undefined;
    var froms: [4]SockaddrIn = undefined;
    var ins: [4][1]Iovec2 = undefined;
    var recv: [4]Mmsghdr = undefined;
    const reset = struct {
        fn f(r: *[4]Mmsghdr, i: *[4][1]Iovec2, bs: *[4][8]u8, fs: *[4]SockaddrIn) void {
            for (r, i, bs, fs) |*m, *v, *buf, *from| {
                v.* = .{vec(buf)};
                m.* = .{ .hdr = .{ .name = @intFromPtr(from), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(v), .iovlen = 1 } };
            }
        }
    }.f;
    reset(&recv, &ins, &bufs, &froms);
    try testing.expectEqual(@as(isize, 3), sys6(.recvmmsg, b, @intFromPtr(&recv), 3, 0, 0, 0));
    // In whatever order they came (datagrams may pass each other).
    var lengths: usize = 0;
    for (recv[0..3], bufs[0..3], froms[0..3]) |m, buf, from| {
        try testing.expect(isWord(&words, buf[0..m.len]));
        lengths += m.len;
        try testing.expectEqual(a_name.port_be, from.port_be);
        try testing.expectEqual(@as(u32, @sizeOf(SockaddrIn)), m.hdr.namelen);
    }
    try testing.expectEqual(@as(usize, 15), lengths); // each word once
    // Waiting for the first and not after it: one there, one received.
    _ = try ok(sys(.sendmmsg, a, @intFromPtr(&send), 1, 0));
    reset(&recv, &ins, &bufs, &froms);
    try testing.expectEqual(@as(isize, 1), sys6(.recvmmsg, b, @intFromPtr(&recv), 4, msg_waitforone_flag, 0, 0));
    try testing.expectEqualStrings("one", bufs[0][0..recv[0].len]);
    // Nothing there, and asked not to wait.
    try testing.expectEqual(errOf(.AGAIN), sys6(.recvmmsg, b, @intFromPtr(&recv), 4, msg_dontwait_flag, 0, 0));

    // A timeout that has run out by the first: one message, and 0 left.
    _ = try ok(sys(.sendmmsg, a, @intFromPtr(&send), 2, 0));
    var timeout: [2]i64 = .{ 0, 0 };
    reset(&recv, &ins, &bufs, &froms);
    try testing.expectEqual(@as(isize, 1), sys6(.recvmmsg, b, @intFromPtr(&recv), 4, 0, @intFromPtr(&timeout), 0));
    try testing.expectEqual([2]i64{ 0, 0 }, timeout);
    const first_len = recv[0].len;
    try testing.expect(isWord(words[0..2], bufs[0][0..first_len]));
    // One with time left: the rest, and what is left of it written back.
    timeout = .{ 5, 0 };
    try testing.expectEqual(@as(isize, 1), sys6(.recvmmsg, b, @intFromPtr(&recv), 1, 0, @intFromPtr(&timeout), 0));
    try testing.expect(isWord(words[0..2], bufs[0][0..recv[0].len]));
    try testing.expectEqual(@as(u32, 8), first_len + recv[0].len); // the other one
    try testing.expect(timeout[0] <= 5 and timeout[0] >= 0 and timeout[1] >= 0 and timeout[1] < std.time.ns_per_s);
    try testing.expect(timeout[0] >= 4);
    // A timeout that is no time is refused.
    timeout = .{ 0, std.time.ns_per_s };
    try testing.expectEqual(errOf(.INVAL), sys6(.recvmmsg, b, @intFromPtr(&recv), 1, 0, @intFromPtr(&timeout), 0));
    timeout = .{ -1, 0 };
    try testing.expectEqual(errOf(.INVAL), sys6(.recvmmsg, b, @intFromPtr(&recv), 1, 0, @intFromPtr(&timeout), 0));

    // None asked: none done; nowhere to put them: a fault.
    try testing.expectEqual(@as(isize, 0), sys(.sendmmsg, a, @intFromPtr(&send), 0, 0));
    try testing.expectEqual(@as(isize, 0), sys6(.recvmmsg, b, @intFromPtr(&recv), 0, 0, 0, 0));
    try testing.expectEqual(errOf(.FAULT), sys(.sendmmsg, a, 0, 1, 0));
    try testing.expectEqual(errOf(.FAULT), sys6(.recvmmsg, b, 0, 1, 0, 0, 0));

    // A later message's error ends the call with those done before it.
    var unix = b_at;
    unix.family = 1;
    send[1].hdr.name = @intFromPtr(&unix);
    try testing.expectEqual(@as(isize, 1), sys(.sendmmsg, a, @intFromPtr(&send), 3, 0));
    // The first's error is the call's.
    try testing.expectEqual(errOf(.AFNOSUPPORT), sys(.sendmmsg, a, @intFromPtr(&send[1]), 2, 0));
    reset(&recv, &ins, &bufs, &froms);
    try testing.expectEqual(@as(isize, 1), sys6(.recvmmsg, b, @intFromPtr(&recv), 4, msg_waitforone_flag, 0, 0));
    try testing.expectEqualStrings("one", bufs[0][0..recv[0].len]);

    // A pair: each message a stream's read of what is there.
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    for (&send, 0..) |*m, i| m.hdr = .{ .iov = @intFromPtr(&outs[i]), .iovlen = 1 };
    try testing.expectEqual(@as(isize, 2), sys(.sendmmsg, pair[0], @intFromPtr(&send), 2, 0));
    try testing.expectEqual(@as(u32, 5), send[1].len);
    reset(&recv, &ins, &bufs, &froms);
    try testing.expectEqual(@as(isize, 1), sys6(.recvmmsg, pair[1], @intFromPtr(&recv), 4, msg_waitforone_flag, 0, 0));
    try testing.expectEqualStrings("onethree", bufs[0][0..recv[0].len]);

    // A pipe and a file are not sockets.
    var fds: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    defer close(fdu(fds[0]));
    defer close(fdu(fds[1]));
    try testing.expectEqual(errOf(.NOTSOCK), sys(.sendmmsg, fdu(fds[1]), @intFromPtr(&send), 1, 0));
    try testing.expectEqual(errOf(.NOTSOCK), sys6(.recvmmsg, fdu(fds[0]), @intFromPtr(&recv), 1, 0, 0, 0));
    const f = try open("batch", o_creat | o_rdwr);
    defer close(f);
    try testing.expectEqual(errOf(.NOTSOCK), sys(.sendmmsg, f, @intFromPtr(&send), 1, 0));
}

test "system-call mode: sendmmsg and recvmmsg are sendmsg and recvmsg message by message, as Linux has them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, batches, .{ .iterations = 30, .mode = .syscalls, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
}

fn peeksForAll(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    var buf: [4]u8 = undefined;
    _ = recvFlags(pair[0], &buf, msg_peek_flag | msg_waitall_flag);
}

test "system-call mode: a look that waits for all is still a stray call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, peeksForAll, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- select as a sleep, and sysinfo (revision 151) ---------------------------------

const FdSet = [16]u64; // 1024 bits

fn selectsAndSleeps(env: *Env) !void {
    _ = env;
    // `select(0, NULL, NULL, NULL, &tv)`: a sleep in virtual time, and
    // the time left written back.
    var tv: [2]i64 = .{ 0, 50_000 };
    var before = try monotonicNs();
    try testing.expectEqual(@as(isize, 0), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    try testing.expect(try monotonicNs() - before >= 50 * std.time.ns_per_ms);
    try testing.expectEqual([2]i64{ 0, 0 }, tv);
    // More than a second of microseconds is taken as it is.
    tv = .{ 0, 1_500_000 };
    before = try monotonicNs();
    try testing.expectEqual(@as(isize, 0), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    try testing.expect(try monotonicNs() - before >= 1500 * std.time.ns_per_ms);
    // Empty sets, however many descriptors they span, come back empty.
    var r: FdSet = @splat(0);
    var e: FdSet = @splat(0);
    tv = .{ 0, 1000 };
    try testing.expectEqual(@as(isize, 0), sys6(.select, 1024, @intFromPtr(&r), 0, @intFromPtr(&e), @intFromPtr(&tv), 0));
    try testing.expectEqual(@as(FdSet, @splat(0)), r);
    try testing.expectEqual(@as(FdSet, @splat(0)), e);
    // A bit past `nfds` is not looked at, and is cleared with its long.
    r[0] = 1 << 5;
    tv = .{ 0, 1000 };
    try testing.expectEqual(@as(isize, 0), sys6(.select, 3, @intFromPtr(&r), 0, 0, @intFromPtr(&tv), 0));
    try testing.expectEqual(@as(u64, 0), r[0]);
    // `pselect6`, as glibc's `select` makes it: a timespec, no mask.
    var ts: [2]i64 = .{ 0, 20 * std.time.ns_per_ms };
    const no_mask: [2]u64 = .{ 0, 8 };
    before = try monotonicNs();
    try testing.expectEqual(@as(isize, 0), sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), @intFromPtr(&no_mask)));
    try testing.expect(try monotonicNs() - before >= 20 * std.time.ns_per_ms);
    try testing.expectEqual([2]i64{ 0, 0 }, ts);
    ts = .{ 0, 0 };
    try testing.expectEqual(@as(isize, 0), sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), 0));
    // Microseconds are carried into the seconds first, as Linux carries
    // them (C's division): two seconds less a million microseconds is one
    // second; one less half a million leaves a part below zero, refused.
    tv = .{ 2, -1_000_000 };
    before = try monotonicNs();
    try testing.expectEqual(@as(isize, 0), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    const slept = try monotonicNs() - before;
    try testing.expect(slept >= 1000 * std.time.ns_per_ms and slept < 1100 * std.time.ns_per_ms);
    tv = .{ 1, -500_000 };
    try testing.expectEqual(errOf(.INVAL), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    // A mask that is none: no mask, whatever its length says.
    const none_any: [2]u64 = .{ 0, 12345 };
    ts = .{ 0, 1000 };
    try testing.expectEqual(@as(isize, 0), sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), @intFromPtr(&none_any)));
    // Times that are none, and a count below zero.
    tv = .{ -1, 0 };
    try testing.expectEqual(errOf(.INVAL), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    tv = .{ 0, -1 };
    try testing.expectEqual(errOf(.INVAL), sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    ts = .{ 0, std.time.ns_per_s };
    try testing.expectEqual(errOf(.INVAL), sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), 0));
    tv = .{ 0, 0 };
    try testing.expectEqual(errOf(.INVAL), sys6(.select, @as(usize, @bitCast(@as(isize, -1))), 0, 0, 0, @intFromPtr(&tv), 0));

    // `sysinfo`: the node's uptime, fixed memory, one process.
    var info: [112]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.sysinfo, @intFromPtr(&info), 0, 0, 0));
    const up = std.mem.readInt(i64, info[0..8], .little);
    try testing.expectEqual(@as(u64, 8 << 30), std.mem.readInt(u64, info[32..40], .little) * std.mem.readInt(u32, info[104..108], .little));
    try testing.expectEqual(std.mem.readInt(u64, info[32..40], .little), std.mem.readInt(u64, info[40..48], .little));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, info[64..72], .little)); // no swap
    try testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, info[80..82], .little));
    tv = .{ 3, 0 };
    _ = try ok(sys6(.select, 0, 0, 0, 0, @intFromPtr(&tv), 0));
    _ = try ok(sys(.sysinfo, @intFromPtr(&info), 0, 0, 0));
    try testing.expect(std.mem.readInt(i64, info[0..8], .little) - up >= 3);
    try testing.expectEqual(errOf(.FAULT), sys(.sysinfo, 0, 0, 0, 0));
}

test "system-call mode: select with no descriptor is a sleep in virtual time, and sysinfo answers the same machine everywhere" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, selectsAndSleeps, .{ .iterations = 10, .mode = .syscalls });
}

fn selectsDescriptor(env: *Env) !void {
    _ = env;
    var r: FdSet = @splat(0);
    r[0] = 1; // standard input
    var tv: [2]i64 = .{ 0, 1000 };
    _ = sys6(.select, 1, @intFromPtr(&r), 0, 0, @intFromPtr(&tv), 0);
}

fn selectsForever(env: *Env) !void {
    _ = env;
    _ = sys6(.select, 0, 0, 0, 0, 0, 0);
}

fn pselectsUnderMask(env: *Env) !void {
    _ = env;
    const mask: u64 = 0;
    const data: [2]u64 = .{ @intFromPtr(&mask), 8 };
    var ts: [2]i64 = .{ 0, 1000 };
    try testing.expectEqual(@as(isize, 0), sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), @intFromPtr(&data)));
}

/// A set the program sized for more than `FD_SETSIZE`: Linux looks no
/// further than its table reaches (64 numbers here), and writes back no
/// further (revision 157; until then a stray).
fn selectsPastSetSize(env: *Env) !void {
    _ = env;
    var big: [32]u64 = @splat(0); // 2048 bits
    big[20] = 1; // descriptor 1280
    var tv: [2]i64 = .{ 0, 1000 };
    try testing.expectEqual(@as(isize, 0), sys6(.select, 2048, @intFromPtr(&big), 0, 0, @intFromPtr(&tv), 0));
    try testing.expectEqual(@as(u64, 1), big[20]);
}

test "system-call mode: a select past the process's table does not look past it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, selectsPastSetSize, .{ .iterations = 1, .mode = .syscalls });
}

test "system-call mode: a select on the test's standard input is still a stray call; one that waits for a signal alone waits" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    inline for (.{ selectsDescriptor, selectsForever }, .{ error.StraySyscall, error.Deadlock }) |body, err| {
        try testing.expectError(err, tardis.check(gpa, body, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
    }
    try tardis.check(gpa, pselectsUnderMask, .{ .iterations = 1, .mode = .syscalls });
}

// --- slow links and slow nodes (revision 210) ---------------------------------------

fn listensFar(env: *Env) !void {
    var server = try env.address(1, 7700).listen(env.io, .{});
    defer server.deinit(env.io);
    while (true) (try server.accept(env.io)).close(env.io);
}

fn connectsOverSlowLink(env: *Env) !void {
    const ms = std.time.ns_per_ms;
    try env.spawnOn(1, listensFar, .{env});
    try env.io.sleep(.fromMilliseconds(1), .awake);
    const far = sockaddr(.{ 10, 0, 0, 2 }, 7700);
    env.slowLink(null, null, 5_000 * ms);
    // Non-blocking: in progress at once, and connected when the handshake
    // has gone over the link.
    for ([_]bool{ false, true }) |bound| {
        const a = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
        defer close(a);
        const here = sockaddr(.{ 0, 0, 0, 0 }, 7702);
        if (bound) _ = try ok(sys(.bind, a, @intFromPtr(&here), @sizeOf(SockaddrIn), 0));
        const before = try monotonicNs();
        try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, a, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
        try testing.expect(try monotonicNs() - before < ms);
        try testing.expect(try waitFor(a, pollout) & pollout != 0);
        const waited = try monotonicNs() - before;
        // Past the model's own ten seconds there is no connection.
        try testing.expect(waited >= 10_000 * ms and waited < 10_010 * ms);
        try testing.expectEqual(@as(i32, @backingInt(linux.E.TIMEDOUT)), try socketError(a));
        env.slowLink(null, null, 2_000 * ms);
        const b = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
        defer close(b);
        const from = try monotonicNs();
        try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, b, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
        try testing.expect(try waitFor(b, pollout) & pollout != 0);
        try testing.expectEqual(@as(i32, 0), try socketError(b));
        try testing.expect(try monotonicNs() - from >= 4_000 * ms);
        env.slowLink(null, null, 5_000 * ms);
    }
    // Blocking, with a time to give up after.
    const c = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(c);
    _ = try ok(setTimeout(c, 21, 0, 100_000)); // SO_SNDTIMEO, 100 ms
    const before = try monotonicNs();
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, c, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    const waited = try monotonicNs() - before;
    try testing.expect(waited >= 100 * ms and waited < 110 * ms);
}

test "system-call mode: a connect over a slow link does not hold up its caller" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, connectsOverSlowLink, .{ .iterations = 20, .nodes = 2, .mode = .syscalls });
}

fn waitsOnSlowNode(env: *Env) !void {
    env.slowNode(0, std.time.ns_per_ms);
    // A wait without a timeout ends for a wake or for nothing (0), and the
    // word is another (EAGAIN): it never times out.
    var word: u32 = 0;
    for (0..20) |_| {
        const rc = sys(.futex, @intFromPtr(&word), 128, 0, 0);
        try testing.expectEqual(@as(isize, 0), rc);
    }
}

test "system-call mode: a wait on a futex of a slow node does not time out by itself" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, waitsOnSlowNode, .{ .iterations = 5, .mode = .syscalls, .swarm = false, .faults = .{ .spurious_wakeup_ppm = 1_000_000 } });
}

// --- connect and SO_SNDTIMEO (revision 153) ----------------------------------------

fn socketError(fd: usize) !i32 {
    var value: i32 = -1;
    var len: u32 = @sizeOf(i32);
    _ = try ok(sys6(.getsockopt, fd, 1, 4, @intFromPtr(&value), @intFromPtr(&len), 0)); // SO_ERROR
    return value;
}

fn connectsWithTimeout(env: *Env) !void {
    // Node 1 cannot be reached: its SYNs go unanswered.
    env.partition(0, 1);
    const far = sockaddr(.{ 10, 0, 0, 2 }, 7700);

    // A blocking connect gives up when `SO_SNDTIMEO` runs out: in progress,
    // as Linux says it, and the attempt's end is `ETIMEDOUT`.
    const a = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(a);
    _ = try ok(setTimeout(a, 21, 0, 100_000)); // SO_SNDTIMEO, 100 ms
    var before = try monotonicNs();
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, a, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    var waited = try monotonicNs() - before;
    try testing.expect(waited >= 100 * std.time.ns_per_ms and waited < 200 * std.time.ns_per_ms);
    var pfd: [1]extern struct { fd: i32, events: i16, revents: i16 } = .{.{ .fd = @intCast(a), .events = 4, .revents = 0 }}; // POLLOUT
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&pfd), 1, 0, 0));
    try testing.expect(pfd[0].revents & 8 != 0); // POLLERR
    try testing.expectEqual(@as(i32, @backingInt(linux.E.TIMEDOUT)), try socketError(a));
    try testing.expectEqual(@as(i32, 0), try socketError(a));
    // It chose no port: none is shown (found by review).
    var name: SockaddrIn = undefined;
    var name_len: u32 = @sizeOf(SockaddrIn);
    _ = try ok(sys(.getsockname, a, @intFromPtr(&name), @intFromPtr(&name_len), 0));
    try testing.expectEqual(@as(u16, 0), name.port_be);

    // Bound first, the same.
    const b = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(b);
    const here = sockaddr(.{ 0, 0, 0, 0 }, 7701);
    _ = try ok(sys(.bind, b, @intFromPtr(&here), @sizeOf(SockaddrIn), 0));
    _ = try ok(setTimeout(b, 21, 0, 50_000));
    before = try monotonicNs();
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, b, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    waited = try monotonicNs() - before;
    try testing.expect(waited >= 50 * std.time.ns_per_ms and waited < 150 * std.time.ns_per_ms);
    try testing.expectEqual(@as(i32, @backingInt(linux.E.TIMEDOUT)), try socketError(b));

    // A timeout longer than the attempt's own: the attempt's end, at its
    // own time, as without one.
    const c = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(c);
    _ = try ok(setTimeout(c, 21, 60, 0));
    before = try monotonicNs();
    try testing.expectEqual(errOf(.TIMEDOUT), sys(.connect, c, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    waited = try monotonicNs() - before;
    try testing.expect(waited >= 10 * std.time.ns_per_s and waited < 11 * std.time.ns_per_s);

    // Where the way is open, a timeout changes nothing: refused, at once.
    env.healAll();
    const d = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(d);
    _ = try ok(setTimeout(d, 21, 0, 100_000));
    try testing.expectEqual(errOf(.CONNREFUSED), sys(.connect, d, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    // A timeout set below zero is none at all (found by review): the
    // attempt is a non-blocking one, in progress, its refusal left for
    // `SO_ERROR`.
    const f = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(f);
    _ = try ok(setTimeout(f, 21, -1, 0));
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, f, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(@as(i32, @backingInt(linux.E.CONNREFUSED)), try socketError(f));
}

test "system-call mode: SO_SNDTIMEO ends a blocking connect that is not answered, as Linux does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, connectsWithTimeout, .{ .iterations = 10, .mode = .syscalls, .nodes = 2 });
}

// --- flock beyond files, FUTEX_WAKE_OP, TFD_IOC_SET_TICKS, MSG_MORE (revision 155) -----

fn locksPipeEndLater(fd: usize) void {
    _ = flock(fd, lock_ex);
    sleepsMs(10);
    _ = flock(fd, lock_un);
}

/// `flock` of what is not a file, as Linux has it: the lock is on the
/// inode, which a pipe's two ends share, and every eventfd, timerfd and
/// epoll set shares; a socket's is its own.
fn flocksObjects(env: *Env) !void {
    const p = try pipe2(0);
    const r = fdu(p[0]);
    const w = fdu(p[1]);
    _ = try ok(flock(r, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(w, lock_sh | lock_nb));
    // A duplicate is the same open file: no conflict, a change of kind.
    const d = try ok(sys(.dup, r, 0, 0, 0));
    _ = try ok(flock(d, lock_sh | lock_nb));
    _ = try ok(flock(w, lock_sh | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(r, lock_ex | lock_nb));
    // The write end's lock goes with its last descriptor.
    close(w);
    _ = try ok(flock(d, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.BADF), flock(w, lock_sh));
    try testing.expectEqual(errOf(.INVAL), flock(r, 0));
    close(d);
    close(r);

    // A wait in virtual time, until the other end lets go.
    const q = try pipe2(0);
    var holder = try env.io.concurrent(locksPipeEndLater, .{fdu(q[1])});
    sleepsMs(1);
    const before = try monotonicNs();
    _ = try ok(flock(fdu(q[0]), lock_sh));
    try testing.expectEqual(9 * std.time.ns_per_ms, try monotonicNs() - before);
    holder.await(env.io);
    close(fdu(q[0]));
    close(fdu(q[1]));

    // An eventfd, a timerfd and an epoll set share one inode.
    const e = try ok(sys(.eventfd2, 0, 0, 0, 0));
    defer close(e);
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    defer close(t);
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close(ep);
    _ = try ok(flock(e, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(t, lock_sh | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(ep, lock_ex | lock_nb));
    _ = try ok(flock(e, lock_un));
    _ = try ok(flock(t, lock_sh | lock_nb));
    _ = try ok(flock(ep, lock_sh | lock_nb));

    // A socket's inode is its own: the two ends of a pair, and an IPv4
    // socket, are never in each other's way. The random device is one
    // open file here. The root descriptor locks the root directory, in
    // the way of `/` opened, and its `close` gives the lock up (found by
    // review).
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    _ = try ok(flock(pair[0], lock_ex | lock_nb));
    _ = try ok(flock(pair[1], lock_ex | lock_nb));
    const sock = try ok(sys(.socket, 2, 1, 0, 0));
    _ = try ok(flock(sock, lock_ex | lock_nb));
    _ = try ok(flock(sock, lock_un));
    close(sock);
    try testing.expectEqual(errOf(.BADF), flock(sock, lock_ex));
    const root = try open("/", o_rdonly | o_directory);
    defer close(root);
    const root_fd: usize = @intCast(tardis.syscall_root_fd);
    _ = try ok(flock(root_fd, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(root, lock_sh | lock_nb));
    close(root_fd);
    _ = try ok(flock(root, lock_ex | lock_nb));
    try testing.expectEqual(errOf(.AGAIN), flock(root_fd, lock_sh | lock_nb));
    _ = try ok(flock(root, lock_un));
    const random = try open("/dev/urandom", o_rdonly);
    defer close(random);
    _ = try ok(flock(random, lock_sh));
    try testing.expectEqual(errOf(.INVAL), flock(random, lock_sh | lock_ex));
}

var waited_lock: isize = -1;

fn waitsForPipeLock(fd: usize) void {
    waited_lock = flock(fd, lock_ex);
}

/// Found by review: a call that waits through a descriptor closed meanwhile
/// takes the lock for its open file, which a duplicate keeps.
fn flocksThroughClosedDescriptor(env: *Env) !void {
    const p = try pipe2(0);
    const r = fdu(p[0]);
    const w = fdu(p[1]);
    defer close(w);
    const d = try ok(sys(.dup, r, 0, 0, 0));
    _ = try ok(flock(w, lock_ex));
    waited_lock = -1;
    var waiter = try env.io.concurrent(waitsForPipeLock, .{r});
    sleepsMs(1);
    close(r);
    _ = try ok(flock(w, lock_un));
    waiter.await(env.io);
    try testing.expectEqual(@as(isize, 0), waited_lock);
    try testing.expectEqual(errOf(.AGAIN), flock(w, lock_sh | lock_nb));
    close(d);
    _ = try ok(flock(w, lock_sh | lock_nb));
}

test "system-call mode: flock of a pipe, a socket, an eventfd, a timerfd, an epoll set, the root and the random device, as Linux locks their inodes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, flocksObjects, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, flocksThroughClosedDescriptor, .{ .iterations = 20, .mode = .syscalls });
}

const futex_wait_private = 128;
const futex_wake_op_private = 5 | 128;

fn futexOp(op: u32, cmp: u32, oparg: u32, cmparg: u32) usize {
    return (op << 28) | (cmp << 24) | ((oparg & 0xfff) << 12) | (cmparg & 0xfff);
}

var woke: u32 = 0;

fn waitsOnWord(word: *u32, val: u32) void {
    if (sys6(.futex, @intFromPtr(word), futex_wait_private, val, 0, 0, 0) == 0) woke += 1;
}

fn wakeOp(one: *u32, two: *u32, encoded: usize) isize {
    return sys6(.futex, @intFromPtr(one), futex_wake_op_private, 1, 1, @intFromPtr(two), encoded);
}

fn wakesOp(env: *Env) !void {
    var one: u32 = 0;
    var two: u32 = 5;
    // With no waiters: the second word changes, no one is woken.
    try testing.expectEqual(@as(isize, 0), wakeOp(&one, &two, futexOp(0, 0, 7, 5)));
    try testing.expectEqual(@as(u32, 7), two);
    // Each operation, and the shift.
    _ = try ok(wakeOp(&one, &two, futexOp(1, 0, 3, 0))); // ADD
    try testing.expectEqual(@as(u32, 10), two);
    _ = try ok(wakeOp(&one, &two, futexOp(2, 0, 0x21, 0))); // OR
    try testing.expectEqual(@as(u32, 0x2B), two);
    _ = try ok(wakeOp(&one, &two, futexOp(3, 0, 0x3, 0))); // ANDN
    try testing.expectEqual(@as(u32, 0x28), two);
    _ = try ok(wakeOp(&one, &two, futexOp(4, 0, 0xFF, 0))); // XOR
    try testing.expectEqual(@as(u32, 0xD7), two);
    _ = try ok(wakeOp(&one, &two, futexOp(8, 0, 4, 0))); // SET, shifted: 1 << 4
    try testing.expectEqual(@as(u32, 16), two);
    // A negative argument, sign-extended: ADD -1.
    _ = try ok(wakeOp(&one, &two, futexOp(1, 0, 0xFFF, 0)));
    try testing.expectEqual(@as(u32, 15), two);

    // Waiters on both words: the second's are woken when its old value
    // passes the comparison, not otherwise.
    woke = 0;
    var a = try env.io.concurrent(waitsOnWord, .{ &one, 0 });
    var b = try env.io.concurrent(waitsOnWord, .{ &two, 15 });
    sleepsMs(1);
    // Old value 15 > 20 fails: only the first word's waiter.
    try testing.expectEqual(@as(isize, 1), wakeOp(&one, &two, futexOp(0, 4, 15, 20)));
    a.await(env.io);
    try testing.expectEqual(@as(u32, 1), woke);
    // Old value 15 < 20 passes.
    try testing.expectEqual(@as(isize, 1), wakeOp(&one, &two, futexOp(0, 2, 15, 20)));
    b.await(env.io);
    try testing.expectEqual(@as(u32, 2), woke);
    // Waiters on both, woken by one call.
    woke = 0;
    one = 0;
    two = 3;
    a = try env.io.concurrent(waitsOnWord, .{ &one, 0 });
    b = try env.io.concurrent(waitsOnWord, .{ &two, 3 });
    sleepsMs(1);
    try testing.expectEqual(@as(isize, 2), wakeOp(&one, &two, futexOp(0, 0, 4, 3)));
    a.await(env.io);
    b.await(env.io);
    try testing.expectEqual(@as(u32, 2), woke);
    // A count of 0 wakes one, as Linux's counting does (found by review).
    woke = 0;
    a = try env.io.concurrent(waitsOnWord, .{ &one, 0 });
    sleepsMs(1);
    try testing.expectEqual(@as(isize, 1), sys6(.futex, @intFromPtr(&one), 1 | 128, 0, 0, 0, 0)); // FUTEX_WAKE, 0
    a.await(env.io);
    try testing.expectEqual(@as(u32, 1), woke);
    // The real-time clock is for a wait only.
    try testing.expectEqual(errOf(.NOSYS), sys6(.futex, @intFromPtr(&one), futex_wake_op_private | 256, 1, 1, @intFromPtr(&two), futexOp(0, 0, 0, 0)));

    // Linux's errors: an unknown operation leaves the word, an unknown
    // comparison has changed it; a second word out of line.
    two = 1;
    try testing.expectEqual(errOf(.NOSYS), wakeOp(&one, &two, futexOp(5, 0, 9, 0)));
    try testing.expectEqual(@as(u32, 1), two);
    try testing.expectEqual(errOf(.NOSYS), wakeOp(&one, &two, futexOp(0, 6, 9, 0)));
    try testing.expectEqual(@as(u32, 9), two);
    try testing.expectEqual(errOf(.INVAL), sys6(.futex, @intFromPtr(&one), futex_wake_op_private, 1, 1, @intFromPtr(&two) + 1, futexOp(0, 0, 9, 0)));
}

test "system-call mode: FUTEX_WAKE_OP changes the second word and wakes on both as its comparison says" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // The counts woken are what is tested: no spurious wakeups.
    try tardis.check(gpa, wakesOp, .{ .iterations = 20, .mode = .syscalls, .faults = .{ .spurious_wakeup_ppm = 0 } });
}

fn setsTicksLater(fd: usize) void {
    sleepsMs(5);
    const ticks: u64 = 4;
    _ = sys(.ioctl, fd, 0x40085400, @intFromPtr(&ticks), 0);
}

fn setsTicks(env: *Env) !void {
    const t = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    defer close(t);
    var ticks: u64 = 3;
    _ = try ok(sys(.ioctl, t, 0x40085400, @intFromPtr(&ticks), 0)); // TFD_IOC_SET_TICKS
    var got: u64 = 0;
    try testing.expectEqual(@as(isize, 8), sys(.read, t, @intFromPtr(&got), 8, 0));
    try testing.expectEqual(@as(u64, 3), got);
    ticks = 0;
    try testing.expectEqual(errOf(.INVAL), sys(.ioctl, t, 0x40085400, @intFromPtr(&ticks), 0));
    try testing.expectEqual(errOf(.FAULT), sys(.ioctl, t, 0x40085400, 0, 0));
    // A reader of a disarmed timer waits until the count is set.
    var setter = try env.io.concurrent(setsTicksLater, .{t});
    try testing.expectEqual(@as(isize, 8), sys(.read, t, @intFromPtr(&got), 8, 0));
    try testing.expectEqual(@as(u64, 4), got);
    setter.await(env.io);
    // A periodic timer five periods past: the count set replaces the
    // first expiry, and the read adds the four after it, as Linux's
    // (found by review).
    const every = spec(10 * ms_ns, 10 * ms_ns);
    _ = try ok(sys(.timerfd_settime, t, 0, @intFromPtr(&every), 0));
    sleepsMs(55);
    ticks = 4;
    _ = try ok(sys(.ioctl, t, 0x40085400, @intFromPtr(&ticks), 0));
    try testing.expectEqual(@as(isize, 8), sys(.read, t, @intFromPtr(&got), 8, 0));
    try testing.expectEqual(@as(u64, 8), got);
}

test "system-call mode: TFD_IOC_SET_TICKS sets a timer's count of expiries and wakes its reader" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, setsTicks, .{ .iterations = 10, .mode = .syscalls });
}

fn sendsMoreOnStreams(env: *Env) !void {
    _ = env;
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(listener);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9555);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(client);
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    const server = try ok(sys(.accept, listener, 0, 0, 0));
    defer close(server);
    // MSG_MORE: the bytes still arrive, in order, whole.
    try testing.expectEqual(@as(isize, 2), sys6(.sendto, client, @intFromPtr("ab"), 2, 0x8000, 0, 0));
    const out = [_]Iovec2{vec("cd")};
    const msg: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = 1 };
    try testing.expectEqual(@as(isize, 2), sys(.sendmsg, client, @intFromPtr(&msg), 0x8000, 0));
    try testing.expectEqual(@as(isize, 2), sys6(.sendto, client, @intFromPtr("ef"), 2, 0, 0, 0));
    var buf: [6]u8 = undefined;
    try testing.expectEqual(@as(isize, 6), sys6(.recvfrom, server, @intFromPtr(&buf), 6, 0x100, 0, 0)); // MSG_WAITALL
    try testing.expectEqualStrings("abcdef", &buf);
    // And on a pair, where it changes nothing.
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    try testing.expectEqual(@as(isize, 2), sys6(.sendto, pair[0], @intFromPtr("gh"), 2, 0x8000, 0, 0));
    try testing.expectEqual(@as(isize, 2), sys(.sendmsg, pair[0], @intFromPtr(&msg), 0x8000, 0));
    var two: [4]u8 = undefined;
    try testing.expectEqual(@as(isize, 4), sys6(.recvfrom, pair[1], @intFromPtr(&two), 4, 0x100, 0, 0));
    try testing.expectEqualStrings("ghcd", &two);
}

test "system-call mode: MSG_MORE on a stream sends at once, the same bytes in the same order" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, sendsMoreOnStreams, .{ .iterations = 20, .mode = .syscalls });
}

// --- descriptor numbers as Linux gives them, dup2, dup3, close_range (revision 156) -----

const o_cloexec = 0o2000000;

fn readBack(fd: usize, buf: []u8) ![]u8 {
    _ = try ok(sys(.lseek, fd, 0, 0, 0));
    // A read may be short: until the end.
    var n: usize = 0;
    while (n < buf.len) {
        const got = try ok(sys(.read, fd, @intFromPtr(buf.ptr) + n, buf.len - n, 0));
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

fn numbersAsLinux(env: *Env) !void {
    _ = env;
    // The lowest free number, from 3, whatever the descriptor is.
    const a = try open("a", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 3), a);
    const b = try open("b", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 4), b);
    const p = try pipe2(0);
    try testing.expectEqual([2]i32{ 5, 6 }, p);
    const sock = try ok(sys(.socket, 2, 1, 0, 0));
    try testing.expectEqual(@as(usize, 7), sock);
    close(a);
    const e = try ok(sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(@as(usize, 3), e);
    // `F_DUPFD`'s minimum, and Linux's limit on it.
    const high = try ok(sys(.fcntl, b, 0, 20, 0)); // F_DUPFD
    try testing.expectEqual(@as(usize, 20), high);
    try testing.expectEqual(errOf(.INVAL), sys(.fcntl, b, 1030, 1024, 0)); // F_DUPFD_CLOEXEC
    // A closed number is `EBADF`, in a socket call and as a directory.
    close(sock);
    var buf: [8]u8 = undefined;
    try testing.expectEqual(errOf(.BADF), sys6(.recvfrom, sock, @intFromPtr(&buf), 8, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), openAt(sock, "x", o_rdonly));
    // A path given in full does not look at the directory.
    const c = try ok(openAt(sock, "/b", o_rdonly));
    try testing.expectEqual(@as(usize, 7), c);
    // `poll` of a closed number: `POLLNVAL`.
    close(c);
    var pfd: [1]extern struct { fd: i32, events: i16, revents: i16 } = .{.{ .fd = 7, .events = 1, .revents = 0 }};
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&pfd), 1, 0, 0));
    try testing.expectEqual(@as(i16, 0x20), pfd[0].revents);
    // `/proc/self/fd/N` by the program's number.
    var name: [64]u8 = undefined;
    const n = try ok(sys(.readlink, @intFromPtr("/proc/self/fd/4"), @intFromPtr(&name), name.len, 0));
    try testing.expectEqualStrings("/b", name[0..n]);
    // A number never given is not open, as on Linux (found by review): a
    // daemon's loop closing every number, a probe with `F_GETFD`.
    try testing.expectEqual(errOf(.BADF), sys(.close, 50, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.fcntl, 60, 1, 0, 0)); // F_GETFD
    try testing.expectEqual(errOf(.BADF), sys(.close, @bitCast(@as(isize, -1)), 0, 0, 0));
    try testing.expectEqual(errOf(.NOENT), sys(.readlink, @intFromPtr("/proc/self/fd/50"), @intFromPtr(&name), name.len, 0));
    for (3..numbers_max) |fd| _ = sys(.close, fd, 0, 0, 0);
    try testing.expectEqual(@as(usize, 3), try open("b", o_rdonly));
    close(3);
    return;
}

const numbers_max = 1024;

test "system-call mode: a new descriptor takes the lowest free number, as on Linux" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, numbersAsLinux, .{ .iterations = 5, .mode = .syscalls });
}

fn duplicatesTo(env: *Env) !void {
    _ = env;
    const f = try open("f", o_creat | o_rdwr);
    const g = try open("g", o_creat | o_rdwr);
    // `dup2` to a number never given, and to one open: that one is
    // closed first. Both share `f`'s position.
    try testing.expectEqual(@as(isize, 10), sys(.dup2, f, 10, 0, 0));
    try writeAll(10, "ab");
    try testing.expectEqual(@as(isize, 4), sys(.dup2, f, g, 0, 0));
    try writeAll(g, "cd");
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("abcd", try readBack(f, &buf));
    // `g`'s own file was closed: nothing was written to it.
    const g2 = try open("g", o_rdonly);
    try testing.expectEqual(@as(isize, 0), sys(.read, g2, @intFromPtr(&buf), 8, 0));
    close(g2);
    // `dup2` to itself gives it back; `dup3` refuses it; flags.
    try testing.expectEqual(@as(isize, 10), sys(.dup2, 10, 10, 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.dup3, 10, 10, 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.dup3, f, 11, 1, 0));
    try testing.expectEqual(@as(isize, 11), sys(.dup3, f, 11, o_cloexec, 0));
    // Past the limit, and from a closed number.
    try testing.expectEqual(errOf(.BADF), sys(.dup2, f, 1024, 0, 0));
    close(11);
    try testing.expectEqual(errOf(.BADF), sys(.dup2, 11, 12, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.dup2, 11, 11, 0, 0));
    // A pipe end; onto a socket, and onto an epoll set.
    const p = try pipe2(0);
    try testing.expectEqual(@as(isize, 30), sys(.dup2, fdu(p[1]), 30, 0, 0));
    try writeAll(30, "x");
    try testing.expectEqual(@as(isize, 1), sys(.read, fdu(p[0]), @intFromPtr(&buf), 8, 0));
    const sock = try ok(sys(.socket, 2, 1, 0, 0));
    try testing.expectEqual(@as(isize, @intCast(sock)), sys(.dup2, fdu(p[1]), sock, 0, 0));
    try writeAll(sock, "s"); // the pipe now, not a socket
    try testing.expectEqual(@as(isize, 1), sys(.read, fdu(p[0]), @intFromPtr(&buf), 8, 0));
    // A number in an epoll set replaced: the set forgets the descriptor
    // it was, as Linux's does once that descriptor's last number closes.
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    const q = try pipe2(0);
    var ev: extern struct { events: u32 align(1), data: u64 align(1) } = .{ .events = 1, .data = 7 };
    _ = try ok(sys(.epoll_ctl, ep, 1, fdu(q[0]), @intFromPtr(&ev)));
    try writeAll(fdu(q[1]), "e");
    try testing.expectEqual(@as(isize, 1), sys(.epoll_wait, ep, @intFromPtr(&ev), 1, 0));
    try testing.expectEqual(@as(isize, @intCast(q[0])), sys(.dup2, f, fdu(q[0]), 0, 0));
    try testing.expectEqual(@as(isize, 0), sys(.epoll_wait, ep, @intFromPtr(&ev), 1, 0));
    try testing.expectEqual(@as(isize, @intCast(ep)), sys(.dup2, f, ep, 0, 0));
    // `close_range`: its checks, the flag that only marks, then all.
    try testing.expectEqual(errOf(.INVAL), sys(.close_range, 5, 4, 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.close_range, 3, 100, 1, 0));
    try testing.expectEqual(@as(isize, 0), sys(.close_range, 3, ~@as(u32, 0), 4, 0)); // CLOSE_RANGE_CLOEXEC
    try writeAll(30, "y");
    try testing.expectEqual(@as(isize, 0), sys(.close_range, 3, ~@as(u32, 0), 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, 30, @intFromPtr("z"), 1, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, f, @intFromPtr("z"), 1, 0));
    try testing.expectEqual(@as(usize, 3), try open("f", o_rdonly));
    close(3);
}

test "system-call mode: dup2, dup3 and close_range, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, duplicatesTo, .{ .iterations = 5, .mode = .syscalls });
}

/// A program that closes or replaces a standard descriptor has it closed
/// or replaced for itself: a daemon's `/dev/null`, a log in place of
/// standard error.
fn replacesStandard(env: *Env) !void {
    _ = env;
    // The test's own at the start of every run: `fstat` reaches the host.
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, 1, @intFromPtr(&st), 0, 0));
    _ = try ok(sys(.fstat, 0, @intFromPtr(&st), 0, 0));
    const log = try open("log", o_creat | o_rdwr);
    try testing.expectEqual(@as(isize, 1), sys(.dup2, log, 1, 0, 0));
    try writeAll(1, "to the log");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("to the log", try readBack(log, &buf));
    // Its `fstat` is the file's now.
    _ = try ok(sys(.fstat, 1, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u32, 0o100000), std.mem.readInt(u32, st[24..28], .little) & 0o170000); // S_IFREG
    // Closed by the program, and then the lowest free number.
    close(0);
    try testing.expectEqual(errOf(.BADF), sys(.read, 0, @intFromPtr(&buf), 1, 0));
    const next = try open("next", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 0), next);
    try writeAll(0, "in");
    try testing.expectEqualStrings("in", try readBack(next, &buf));
    // `close_range` over input and output closes them for it.
    try testing.expectEqual(@as(isize, 0), sys(.close_range, 0, 1, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, 1, @intFromPtr("x"), 1, 0));
    try testing.expectEqual(@as(usize, 0), try open("log", o_rdonly));
    close(0);
    close(log);
}

test "system-call mode: standard input or output the program closes or replaces is closed or replaced for it, for the run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // Each run begins with the test's own again (its first `fstat`).
    try tardis.check(gpa, replacesStandard, .{ .iterations = 3, .mode = .syscalls });
}

fn replacesStandardError(env: *Env) !void {
    _ = env;
    const f = try open("f", o_creat | o_rdwr);
    _ = sys(.dup2, f, 2, 0, 0);
}

fn closesStandardError(env: *Env) !void {
    _ = env;
    _ = sys(.close_range, 0, 10, 0, 0);
}

/// Found by review: a call the emulator does not answer, on a standard
/// descriptor the program replaced, would have reached the test's own.
fn asksReplacedStandard(env: *Env) !void {
    _ = env;
    const sock = try ok(sys(.socket, 2, 1, 0, 0));
    _ = try ok(sys(.dup2, sock, 1, 0, 0));
    var termios: [64]u8 = undefined;
    _ = sys(.ioctl, 1, 0x5401, @intFromPtr(&termios), 0); // TCGETS: isatty
}

test "system-call mode: standard error stays the test's, and a call not answered on a replaced standard descriptor is a stray" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    inline for (.{ replacesStandardError, closesStandardError, asksReplacedStandard }) |body| {
        try testing.expectError(error.StraySyscall, tardis.check(gpa, body, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
    }
}

/// Found by review: a call that makes a descriptor, with every number
/// taken, fails with `EMFILE` before it does anything, as Linux's.
fn fillsTheTable(env: *Env) !void {
    _ = env;
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9810);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 4, 0, 0));
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    const f = try open("f", o_creat | o_rdwr);
    var last: usize = f;
    while (last < numbers_max - 1) last = try open("f", o_rdonly);
    try testing.expectEqual(errOf(.MFILE), openAt(cwd, "new", o_creat | o_rdwr | o_excl));
    try testing.expectEqual(errOf(.NOENT), sys(.access, @intFromPtr("new"), 0, 0, 0)); // nothing made
    var fds: [2]i32 = .{ -7, -7 };
    try testing.expectEqual(errOf(.MFILE), sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    try testing.expectEqual([2]i32{ -7, -7 }, fds); // untouched
    try testing.expectEqual(errOf(.MFILE), sys(.accept, listener, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.fcntl, f, 0, 0, 0)); // F_DUPFD
    // A number freed: the connection is still there to accept.
    close(last);
    try testing.expectEqual(@as(isize, @intCast(last)), sys(.accept, listener, 0, 0, 0));
    for (3..numbers_max) |fd| _ = sys(.close, fd, 0, 0, 0);
}

test "system-call mode: with every number taken a call that makes a descriptor fails with EMFILE and does nothing" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var limits: tardis.Limits = .{};
    limits.vfs.handles_max = 1100;
    try tardis.check(gpa, fillsTheTable, .{ .iterations = 2, .mode = .syscalls, .limits = limits });
}

/// A crash closes what the node's process had open: a number kept is
/// `EBADF`, and numbers start again from 3.
fn numbersAcrossCrash(env: *Env) !void {
    const fd = try open("kept", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 3), fd);
    _ = try open("kept", o_rdonly);
    try env.crashAndReboot(.process_crash);
    try testing.expectEqual(errOf(.BADF), sys(.write, 4, @intFromPtr("x"), 1, 0));
    try testing.expectEqual(@as(usize, 3), try open("kept", o_rdonly));
    close(3);
}

test "system-call mode: a crash closes the node's numbers, and they start again from 3" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, numbersAcrossCrash, .{ .iterations = 3, .mode = .syscalls });
}

/// Each node's process numbers its own.
fn numbersPerNode(env: *Env) !void {
    const fd = try open("here", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 3), fd);
    node_one_fd = 0;
    try env.spawnOn(1, opensOnOtherNode, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(usize, 3), node_one_fd);
    close(fd);
}

var node_one_fd: usize = 0;

fn opensOnOtherNode() void {
    node_one_fd = open("there", o_creat | o_rdwr) catch 0;
    if (node_one_fd != 0) close(node_one_fd);
}

test "system-call mode: each node's process has its own numbers" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, numbersPerNode, .{ .iterations = 3, .mode = .syscalls, .nodes = 2 });
}

fn duplicatesStandard(env: *Env) !void {
    _ = env;
    _ = sys(.dup2, 1, 5, 0, 0);
}

test "system-call mode: a duplicate of the test's own standard descriptor is a stray call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, duplicatesStandard, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- select waiting on descriptors (revision 157) ------------------------------------

const FdSet1 = [16]u64;

fn fdSet(fds: []const usize) FdSet1 {
    var set: FdSet1 = @splat(0);
    for (fds) |fd| set[fd / 64] |= @as(u64, 1) << @intCast(fd % 64);
    return set;
}

fn isSet(set: *const FdSet1, fd: usize) bool {
    return set[fd / 64] & (@as(u64, 1) << @intCast(fd % 64)) != 0;
}

fn writesPipeLater(fd: usize) void {
    sleepsMs(7);
    _ = sys(.write, fd, @intFromPtr("!"), 1, 0);
}

fn closesLater(fd: usize) void {
    sleepsMs(5);
    close(fd);
}

fn selectsDescriptors(env: *Env) !void {
    const p = try pipe2(0);
    const r = fdu(p[0]);
    const w = fdu(p[1]);
    // The write end is writable at once; the read end is not readable.
    var rs = fdSet(&.{r});
    var ws = fdSet(&.{w});
    var tv: [2]i64 = .{ 1, 0 };
    try testing.expectEqual(@as(isize, 1), sys6(.select, w + 1, @intFromPtr(&rs), @intFromPtr(&ws), 0, @intFromPtr(&tv), 0));
    try testing.expect(!isSet(&rs, r));
    try testing.expect(isSet(&ws, w));
    try testing.expectEqual([2]i64{ 1, 0 }, tv); // no time passed
    // A wait in virtual time, until another task writes: the time left
    // is written back.
    var writer = try env.io.concurrent(writesPipeLater, .{w});
    rs = fdSet(&.{r});
    tv = .{ 1, 0 };
    const before = try monotonicNs();
    try testing.expectEqual(@as(isize, 1), sys6(.select, r + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    try testing.expectEqual(7 * std.time.ns_per_ms, try monotonicNs() - before);
    try testing.expect(isSet(&rs, r));
    try testing.expectEqual([2]i64{ 0, 993_000 }, tv);
    writer.await(env.io);
    // The time running out: nothing ready, the sets empty.
    var buf: [4]u8 = undefined;
    _ = try ok(sys(.read, r, @intFromPtr(&buf), 4, 0));
    rs = fdSet(&.{r});
    var es = fdSet(&.{ r, w });
    var ts: [2]i64 = .{ 0, 3_000_000 };
    try testing.expectEqual(@as(isize, 0), sys6(.pselect6, w + 1, @intFromPtr(&rs), 0, @intFromPtr(&es), @intFromPtr(&ts), 0));
    try testing.expectEqual(@as(FdSet1, @splat(0)), rs);
    try testing.expectEqual(@as(FdSet1, @splat(0)), es);
    try testing.expectEqual([2]i64{ 0, 0 }, ts);
    // No timeout: waits as long as it takes.
    writer = try env.io.concurrent(writesPipeLater, .{w});
    rs = fdSet(&.{r});
    try testing.expectEqual(@as(isize, 1), sys6(.select, r + 1, @intFromPtr(&rs), 0, 0, 0, 0));
    writer.await(env.io);
    // A descriptor closed while the call waits is not ready: the wait
    // goes on to its time (found by review).
    const q = try pipe2(0);
    var closer = try env.io.concurrent(closesLater, .{fdu(q[0])});
    rs = fdSet(&.{fdu(q[0])});
    tv = .{ 0, 20_000 };
    try testing.expectEqual(@as(isize, 0), sys6(.select, fdu(q[0]) + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    closer.await(env.io);
    close(fdu(q[1]));
    // The other end gone: readable, at the end.
    close(w);
    rs = fdSet(&.{r});
    tv = .{ 0, 0 };
    try testing.expectEqual(@as(isize, 1), sys6(.select, r + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    // A closed descriptor: `EBADF`, and the time left written back in
    // the form it was carried to (found by review).
    rs = fdSet(&.{ r, w });
    tv = .{ 0, 1_500_000 };
    try testing.expectEqual(errOf(.BADF), sys6(.select, w + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    try testing.expectEqual([2]i64{ 1, 500_000 }, tv);
    // A time of none is not written back, in whatever form it came.
    tv = .{ 1, -1_000_000 };
    rs = fdSet(&.{r});
    try testing.expectEqual(@as(isize, 1), sys6(.select, r + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    try testing.expectEqual([2]i64{ 1, -1_000_000 }, tv);
    tv = .{ 0, 0 };
    // A bit at or past `n` is not looked at.
    rs = fdSet(&.{ r, w });
    try testing.expectEqual(@as(isize, 1), sys6(.select, r + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    close(r);
    // A file is always ready; a socket with a datagram waiting is readable.
    const f = try open("f", o_creat | o_rdwr);
    defer close(f);
    const u = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(u);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 9707);
    _ = try ok(sys(.bind, u, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys6(.sendto, u, @intFromPtr("d"), 1, 0, @intFromPtr(&at), @sizeOf(SockaddrIn)));
    // The datagram takes the network's time to arrive: waited for alone.
    rs = fdSet(&.{u});
    tv = .{ 1, 0 };
    try testing.expectEqual(@as(isize, 1), sys6(.select, u + 1, @intFromPtr(&rs), 0, 0, @intFromPtr(&tv), 0));
    rs = fdSet(&.{ f, u });
    ws = fdSet(&.{f});
    tv = .{ 1, 0 };
    try testing.expectEqual(@as(isize, 3), sys6(.select, @max(f, u) + 1, @intFromPtr(&rs), @intFromPtr(&ws), 0, @intFromPtr(&tv), 0));
    try testing.expect(isSet(&rs, f) and isSet(&rs, u) and isSet(&ws, f));
}

test "system-call mode: select and pselect6 wait on descriptors in virtual time, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, selectsDescriptors, .{ .iterations = 10, .mode = .syscalls });
}

// --- descriptors passed through a Unix-domain socket (revision 158) ---------------------

const Rights2 = extern struct { len: usize, level: i32, kind: i32, fds: [4]i32 };

fn sendFds(sock: usize, data: []const u8, fds: []const i32) isize {
    var control: Rights2 = .{ .len = 16 + 4 * fds.len, .level = 1, .kind = 1, .fds = @splat(-1) };
    @memcpy(control.fds[0..fds.len], fds);
    const out = [_]Iovec2{vec(data)};
    const msg: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&control), .controllen = (16 + 4 * fds.len + 7) & ~@as(usize, 7) };
    return sys(.sendmsg, sock, @intFromPtr(&msg), 0, 0);
}

const Received = struct { n: isize, data: [32]u8, control: Rights2, controllen: usize, flags: u32 };

fn recvFds(sock: usize, room: usize) Received {
    var r: Received = .{ .n = 0, .data = undefined, .control = .{ .len = 0, .level = 0, .kind = 0, .fds = @splat(-1) }, .controllen = 0, .flags = 0 };
    const into = [_]Iovec2{vec(&r.data)};
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = 1, .control = @intFromPtr(&r.control), .controllen = room };
    r.n = sys(.recvmsg, sock, @intFromPtr(&msg), 0, 0);
    r.controllen = msg.controllen;
    r.flags = msg.flags;
    return r;
}

fn passesDescriptors(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    // A file passed, and closed by the sender at once: what was passed
    // stays open, and the receiver gets the lowest number free.
    const f = try open("passed", o_creat | o_rdwr);
    try writeAll(f, "file!");
    try testing.expectEqual(@as(isize, 3), sys6(.sendto, pair[0], @intFromPtr("abc"), 3, 0, 0, 0));
    try testing.expectEqual(@as(isize, 2), sendFds(pair[0], "de", &.{@intCast(f)}));
    close(f);
    try testing.expectEqual(@as(isize, 3), sys6(.sendto, pair[0], @intFromPtr("fgh"), 3, 0, 0, 0));
    // The read takes the bytes before the message and the message's own,
    // and stops there.
    var r = recvFds(pair[1], 24);
    try testing.expectEqual(@as(isize, 5), r.n);
    try testing.expectEqualStrings("abcde", r.data[0..5]);
    try testing.expectEqual(@as(usize, 20), r.control.len);
    try testing.expectEqual(@as(usize, 24), r.controllen);
    try testing.expectEqual(@as(u32, 0), r.flags);
    const got: usize = @intCast(r.control.fds[0]);
    try testing.expectEqual(f, got); // the lowest free: the one closed
    var buf: [8]u8 = undefined;
    try testing.expectEqualStrings("file!", try readBack(got, &buf));
    close(got);
    // The rest, with nothing ancillary.
    r = recvFds(pair[1], 24);
    try testing.expectEqual(@as(isize, 3), r.n);
    try testing.expectEqual(@as(usize, 0), r.controllen);

    // Several, of several kinds, in one message; a buffer with room for
    // two: two given, the third closed, `MSG_CTRUNC`.
    const p = try pipe2(0);
    const e = try ok(sys(.eventfd2, 7, 0, 0, 0));
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "x", &.{ p[1], @intCast(e), p[0] }));
    r = recvFds(pair[1], 16 + 8);
    try testing.expectEqual(@as(isize, 1), r.n);
    try testing.expectEqual(@as(u32, 0x8), r.flags);
    try testing.expectEqual(@as(usize, 24), r.control.len);
    const w2: usize = @intCast(r.control.fds[0]);
    const e2: usize = @intCast(r.control.fds[1]);
    try writeAll(w2, "!");
    try testing.expectEqual(@as(isize, 1), sys(.read, fdu(p[0]), @intFromPtr(&buf), 8, 0));
    var count: u64 = 0;
    try testing.expectEqual(@as(isize, 8), sys(.read, e2, @intFromPtr(&count), 8, 0));
    try testing.expectEqual(@as(u64, 7), count);
    for ([_]usize{ w2, e2, fdu(p[0]), fdu(p[1]), e }) |fd| close(fd);

    // A plain read closes what it reaches; no room at all, the same.
    const g = try open("passed", o_rdonly);
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "y", &.{@intCast(g)}));
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "z", &.{@intCast(g)}));
    close(g);
    try testing.expectEqual(@as(isize, 1), sys(.read, pair[1], @intFromPtr(&buf), 8, 0));
    r = recvFds(pair[1], 0);
    try testing.expectEqual(@as(isize, 1), r.n);
    try testing.expectEqual(@as(u32, 0x8), r.flags);
    try testing.expectEqual(@as(usize, 0), r.controllen);

    // Linux's errors: a number not open, a malformed message, too many.
    try testing.expectEqual(errOf(.BADF), sendFds(pair[0], "q", &.{40}));
    var bad: Rights2 = .{ .len = 8, .level = 1, .kind = 1, .fds = @splat(0) };
    const out = [_]Iovec2{vec("q")};
    var msg: Msghdr = .{ .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&bad), .controllen = 24 };
    try testing.expectEqual(errOf(.INVAL), sys(.sendmsg, pair[0], @intFromPtr(&msg), 0, 0));
    bad = .{ .len = 20, .level = 1, .kind = 99, .fds = @splat(0) };
    try testing.expectEqual(errOf(.INVAL), sys(.sendmsg, pair[0], @intFromPtr(&msg), 0, 0));
    // Another level is passed over.
    bad = .{ .len = 20, .level = 0, .kind = 1, .fds = @splat(0) };
    try testing.expectEqual(@as(isize, 1), sys(.sendmsg, pair[0], @intFromPtr(&msg), 0, 0));
    try testing.expectEqual(@as(isize, 1), sys(.read, pair[1], @intFromPtr(&buf), 8, 0));
    // A message of no bytes passes nothing.
    const h = try open("passed", o_rdonly);
    try testing.expectEqual(@as(isize, 0), sendFds(pair[0], "", &.{@intCast(h)}));
    close(h);
}

/// What a message holds when its reading end closes unread is closed: the
/// file is not left open (the run would fail with a leak).
fn dropsUnreadDescriptors(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    const f = try open("dropped", o_creat | o_rdwr);
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "x", &.{@intCast(f)}));
    close(f);
    close(pair[1]);
    close(pair[0]);
}

/// Through a named Unix-domain socket's connection, as a server hands a
/// client a descriptor.
fn passesThroughConnection(env: *Env) !void {
    const l = try ok(sys(.socket, 1, 1, 0, 0));
    defer close(l);
    var addr: extern struct { family: u16 = 1, path: [108]u8 = @splat(0) } = .{};
    @memcpy(addr.path[0..5], "/sock");
    _ = try ok(sys(.bind, l, @intFromPtr(&addr), @sizeOf(@TypeOf(addr)), 0));
    _ = try ok(sys(.listen, l, 4, 0, 0));
    var server = try env.io.concurrent(handsOverFile, .{l});
    const c = try ok(sys(.socket, 1, 1, 0, 0));
    defer close(c);
    _ = try ok(sys(.connect, c, @intFromPtr(&addr), @sizeOf(@TypeOf(addr)), 0));
    const r = recvFds(c, 24);
    server.await(env.io);
    try testing.expectEqual(@as(isize, 4), r.n);
    const fd: usize = @intCast(r.control.fds[0]);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("from the server", try readBack(fd, &buf));
    close(fd);
}

fn handsOverFile(l: usize) void {
    const conn = ok(sys(.accept, l, 0, 0, 0)) catch return;
    defer close(conn);
    const f = open("handed", o_creat | o_rdwr) catch return;
    writeAll(f, "from the server") catch {};
    _ = sendFds(conn, "here", &.{@intCast(f)});
    close(f);
}

/// The sender: a process that hands over its file and waits to be killed.
fn processPasses() void {
    const f = open("handed", o_creat | o_rdwr) catch return;
    const c = ok(sys(.socket, 1, 1, 0, 0)) catch return;
    var addr: extern struct { family: u16 = 1, path: [108]u8 = @splat(0) } = .{};
    @memcpy(addr.path[0..5], "/sock");
    if (sys(.connect, c, @intFromPtr(&addr), @sizeOf(@TypeOf(addr)), 0) != 0) return;
    const u = ok(sys(.socket, 2, 1, 0, 0)) catch return;
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7300);
    if (sys(.bind, u, @intFromPtr(&at), @sizeOf(SockaddrIn), 0) != 0) return;
    if (sys(.listen, u, 4, 0, 0) != 0) return;
    const conn = ok(sys(.socket, 2, 1, 0, 0)) catch return;
    if (sys(.connect, conn, @intFromPtr(&at), @sizeOf(SockaddrIn), 0) != 0) return;
    _ = sendFds(c, "here", &.{ @intCast(f), @intCast(u), @intCast(conn) });
    while (true) sleepsMs(500);
}

/// A descriptor passed to another process outlives the one that opened
/// it (revision 203: a file `std.Io` opened does not).
fn passedOutlivesSender(env: *Env) !void {
    const l = try ok(sys(.socket, 1, 1, 0, 0));
    defer close(l);
    var addr: extern struct { family: u16 = 1, path: [108]u8 = @splat(0) } = .{};
    @memcpy(addr.path[0..5], "/sock");
    _ = try ok(sys(.bind, l, @intFromPtr(&addr), @sizeOf(@TypeOf(addr)), 0));
    _ = try ok(sys(.listen, l, 4, 0, 0));
    const p = try env.spawnProcess(0, processPasses, .{});
    const conn = try ok(sys(.accept, l, 0, 0, 0));
    defer close(conn);
    const r = recvFds(conn, 32);
    try testing.expectEqual(@as(isize, 4), r.n);
    env.killProcess(p);
    sleepsMs(50);
    try testing.expect(!env.processAlive(p));
    const fd: usize = @intCast(r.control.fds[0]);
    defer close(fd);
    try writeAll(fd, "still open");
    // The listener and the connection to it too.
    const passed: usize = @intCast(r.control.fds[1]);
    defer close(passed);
    const joined: usize = @intCast(r.control.fds[2]);
    defer close(joined);
    const other = try ok(sys(.accept, passed, 0, 0, 0));
    defer close(other);
    try writeAll(joined, "h");
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), sys(.read, other, @intFromPtr(&buf), buf.len, 0));
    const c = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(c);
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7300);
    _ = try ok(sys(.connect, c, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
}

test "system-call mode: a descriptor passed to another process outlives the process that opened it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, passedOutlivesSender, .{ .iterations = 20, .mode = .syscalls });
}

/// Connects over and over, to be killed in the middle of a `connect`.
fn processConnectsMuch() void {
    const l = ok(sys(.socket, 2, 1, 0, 0)) catch return;
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7200);
    if (sys(.bind, l, @intFromPtr(&at), @sizeOf(SockaddrIn), 0) != 0) return;
    if (sys(.listen, l, 8, 0, 0) != 0) return;
    while (true) {
        const c = ok(sys(.socket, 2, 1, 0, 0)) catch return;
        if (sys(.connect, c, @intFromPtr(&at), @sizeOf(SockaddrIn), 0) != 0) return;
        const s = ok(sys(.accept, l, 0, 0, 0)) catch return;
        close(s);
        close(c);
    }
}

/// Found by review of revision 203: a socket whose `connect` a kill cut
/// off had no descriptor yet, and stayed open.
fn killedInConnect(env: *Env) !void {
    const p = try env.spawnProcess(0, processConnectsMuch, .{});
    try env.io.sleep(.fromMicroseconds(@as(i64, try env.fuzz(u16))), .awake);
    env.killProcess(p);
    sleepsMs(50);
    try testing.expect(!env.processAlive(p));
}

test "system-call mode: a process killed inside a connect leaves no socket open" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, killedInConnect, .{ .iterations = 300, .mode = .syscalls });
}

/// Found by review: `readv` stops at a message with descriptors, as one
/// `recvmsg` does; `MSG_CMSG_CLOEXEC` is reported back.
fn readsVectorsToMessage(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    const f = try open("v", o_creat | o_rdwr);
    try testing.expectEqual(@as(isize, 5), sendFds(pair[0], "abcde", &.{@intCast(f)}));
    try testing.expectEqual(@as(isize, 3), sys6(.sendto, pair[0], @intFromPtr("fgh"), 3, 0, 0, 0));
    var one: [5]u8 = undefined;
    var two: [8]u8 = undefined;
    const into = [_]Iovec2{ vec(&one), vec(&two) };
    try testing.expectEqual(@as(isize, 5), sys(.readv, pair[1], @intFromPtr(&into), 2, 0));
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "i", &.{@intCast(f)}));
    close(f);
    var r: Received = .{ .n = 0, .data = undefined, .control = .{ .len = 0, .level = 0, .kind = 0, .fds = @splat(-1) }, .controllen = 0, .flags = 0 };
    const vecs = [_]Iovec2{vec(&r.data)};
    var msg: Msghdr = .{ .iov = @intFromPtr(&vecs), .iovlen = 1, .control = @intFromPtr(&r.control), .controllen = 24 };
    try testing.expectEqual(@as(isize, 4), sys(.recvmsg, pair[1], @intFromPtr(&msg), 0x4000_0000, 0)); // "fghi"
    try testing.expectEqual(@as(u32, 0x4000_0000), msg.flags);
    close(@intCast(r.control.fds[0]));
}

var sent_with_wait: isize = 0;

fn sendsWhenRoom(sock: usize, fd: i32) void {
    sent_with_wait = sendFds(sock, "A", &.{fd});
}

/// Found by review: a sender waiting for room is not overtaken by another
/// writer's bytes: its descriptors come with its own byte.
fn sendsDescriptorsAfterWait(env: *Env) !void {
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    const f = try open("w", o_creat | o_rdwr);
    const filler: [4096]u8 = @splat('.');
    for (0..16) |_| try writeAll(pair[0], &filler); // 64 KiB: full
    var sender = try env.io.concurrent(sendsWhenRoom, .{ pair[0], @as(i32, @intCast(f)) });
    sleepsMs(1);
    var big: [65536]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), sys(.read, pair[1], @intFromPtr(&big), 1, 0));
    // The waiting sender may have taken the byte freed first: then "B"
    // finds no room.
    const b_rc = sys6(.sendto, pair[0], @intFromPtr("B"), 1, 0x40, 0, 0); // MSG_DONTWAIT
    try testing.expect(b_rc == 1 or b_rc == errOf(.AGAIN));
    const expected: usize = if (b_rc == 1) 2 else 1;
    var got: usize = 0;
    while (got < 65535) got += try ok(sys(.read, pair[1], @intFromPtr(&big), 65535 - got, 0));
    sender.await(env.io);
    try testing.expectEqual(@as(isize, 1), sent_with_wait);
    close(f);
    // "B" and "A" in either order (who wrote first was the scheduler's
    // choice); the descriptor comes with the read that takes "A", which
    // may take a "B" before it, and no read goes past "A".
    var seen: usize = 0;
    while (seen < expected) {
        const r = recvFds(pair[1], 24);
        const n: usize = @intCast(r.n);
        const bytes = r.data[0..n];
        seen += n;
        if (std.mem.indexOfScalar(u8, bytes, 'A')) |i| {
            try testing.expectEqual(n - 1, i);
            try testing.expectEqual(@as(usize, 20), r.control.len);
            close(@intCast(r.control.fds[0]));
        } else {
            try testing.expectEqualStrings("B", bytes);
            try testing.expectEqual(@as(usize, 0), r.controllen);
        }
    }
}

/// Found by review: a socket passed through itself, with a file, and
/// every number closed: no one can read it, and the file is closed (the
/// run would fail with a leak).
fn collectsCycle(env: *Env) !void {
    _ = env;
    const pair = try socketPair(0);
    const f = try open("cycle", o_creat | o_rdwr);
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "c", &.{ @intCast(pair[1]), @intCast(f) }));
    close(f);
    close(pair[1]);
    close(pair[0]);
}

test "system-call mode: descriptors passed through a Unix-domain socket, as Linux's SCM_RIGHTS" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, passesDescriptors, .{ .iterations = 10, .mode = .syscalls });
    try tardis.check(gpa, dropsUnreadDescriptors, .{ .iterations = 3, .mode = .syscalls });
    try tardis.check(gpa, passesThroughConnection, .{ .iterations = 10, .mode = .syscalls });
    try tardis.check(gpa, readsVectorsToMessage, .{ .iterations = 5, .mode = .syscalls });
    try tardis.check(gpa, sendsDescriptorsAfterWait, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, collectsCycle, .{ .iterations = 3, .mode = .syscalls });
}

// --- priority-inheritance futexes (revision 159) -------------------------------------

const futex_lock_pi = 6 | 128;
const futex_unlock_pi = 7 | 128;
const futex_trylock_pi = 8 | 128;
const futex_lock_pi2 = 13 | 128;
const futex_waiters_bit: u32 = 0x8000_0000;
const futex_owner_died_bit: u32 = 0x4000_0000;

fn lockPi(word: *u32) isize {
    return sys6(.futex, @intFromPtr(word), futex_lock_pi, 0, 0, 0, 0);
}

fn unlockPi(word: *u32) isize {
    return sys6(.futex, @intFromPtr(word), futex_unlock_pi, 0, 0, 0, 0);
}

fn gettid() u32 {
    return @intCast(sys(.gettid, 0, 0, 0, 0));
}

const PiShared = struct {
    word: u32 = 0,
    other: u32 = 0,
    order: [2]u32 = .{ 0, 0 },
    /// The word as each found it once handed the lock.
    word_then: [2]u32 = .{ 0, 0 },
    got: usize = 0,
    tid: [2]u32 = .{ 0, 0 },
    trylock: [2]isize = .{ 0, 0 },
    timed: isize = 0,
};

fn piWaiter(shared: *PiShared, i: usize) void {
    shared.tid[i] = gettid();
    shared.trylock[i] = sys6(.futex, @intFromPtr(&shared.word), futex_trylock_pi, 0, 0, 0, 0);
    if (lockPi(&shared.word) != 0) return;
    shared.word_then[shared.got] = shared.word;
    shared.order[shared.got] = shared.tid[i];
    shared.got += 1;
    sleepsMs(1);
    _ = unlockPi(&shared.word);
}

fn piTimesOut(shared: *PiShared) void {
    var deadline: Timespec = undefined;
    _ = sys(.clock_gettime, 1, @intFromPtr(&deadline), 0, 0);
    deadline.nsec += 5 * std.time.ns_per_ms;
    if (deadline.nsec >= std.time.ns_per_s) {
        deadline.sec += 1;
        deadline.nsec -= std.time.ns_per_s;
    }
    shared.timed = sys6(.futex, @intFromPtr(&shared.word), futex_lock_pi2, 0, @intFromPtr(&deadline), 0, 0);
}

fn piTimesOutReal(shared: *PiShared) void {
    var deadline: Timespec = undefined;
    _ = sys(.clock_gettime, 0, @intFromPtr(&deadline), 0, 0);
    deadline.sec += 1;
    shared.timed = sys6(.futex, @intFromPtr(&shared.word), futex_lock_pi, 0, @intFromPtr(&deadline), 0, 0);
}

fn piExitsHolding(shared: *PiShared) void {
    _ = lockPi(&shared.word);
    sleepsMs(5);
    // Exits holding it.
}

fn piHoldsOtherThenWants(shared: *PiShared) void {
    _ = lockPi(&shared.other);
    shared.tid[0] = gettid();
    _ = lockPi(&shared.word); // waits for the body, which wants `other`
    _ = unlockPi(&shared.word);
    _ = unlockPi(&shared.other);
}

fn locksPi(env: *Env) !void {
    _ = env;
    var shared: PiShared = .{};
    const me = gettid();
    // Free: taken. Own: `EDEADLK`. Not owned: `EPERM`.
    try testing.expectEqual(@as(isize, 0), lockPi(&shared.word));
    try testing.expectEqual(me, shared.word);
    try testing.expectEqual(errOf(.DEADLK), lockPi(&shared.word));
    var free: u32 = 0;
    try testing.expectEqual(errOf(.PERM), unlockPi(&free));
    // Two threads wait, each trying first (`EAGAIN`), and are handed the
    // lock in the order they came, the word marked while others wait.
    var a = try std.Thread.spawn(.{}, piWaiter, .{ &shared, 0 });
    sleepsMs(1);
    var b = try std.Thread.spawn(.{}, piWaiter, .{ &shared, 1 });
    sleepsMs(1);
    try testing.expectEqual([2]isize{ errOf(.AGAIN), errOf(.AGAIN) }, shared.trylock);
    try testing.expectEqual(me | futex_waiters_bit, shared.word);
    try testing.expectEqual(@as(isize, 0), unlockPi(&shared.word));
    a.join();
    b.join();
    try testing.expectEqual(@as(usize, 2), shared.got);
    try testing.expectEqual(shared.tid[0], shared.order[0]);
    try testing.expectEqual(shared.tid[1], shared.order[1]);
    // Handed over, the word is marked, the last time too (found by
    // review: Linux's `wake_futex_pi` always keeps the mark).
    try testing.expectEqual(shared.tid[0] | futex_waiters_bit, shared.word_then[0]);
    try testing.expectEqual(shared.tid[1] | futex_waiters_bit, shared.word_then[1]);
    try testing.expectEqual(@as(u32, 0), shared.word);
    // A time on the monotonic clock (LOCK_PI2): `ETIMEDOUT`.
    _ = try ok(lockPi(&shared.word));
    var t = try std.Thread.spawn(.{}, piTimesOut, .{&shared});
    t.join();
    try testing.expectEqual(errOf(.TIMEDOUT), shared.timed);
    _ = try ok(unlockPi(&shared.word));
    // An owner that is gone: `ESRCH`. One that died with the word marked
    // so (the robust list's work): taken, the mark kept.
    var gone: u32 = 0x1234;
    try testing.expectEqual(errOf(.SRCH), lockPi(&gone));
    try testing.expectEqual(@as(u32, 0x1234) | futex_waiters_bit, gone); // marked first, as Linux's
    // A time that is none: `EINVAL`, before a word at 0 is read.
    var bad: Timespec = .{ .sec = 0, .nsec = -1 };
    try testing.expectEqual(errOf(.INVAL), sys6(.futex, 0, futex_lock_pi2, 0, @intFromPtr(&bad), 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys6(.futex, @intFromPtr(&gone), futex_lock_pi, 0, @intFromPtr(&bad), 0, 0));
    // LOCK_PI's time is on the real clock, absolute.
    _ = try ok(lockPi(&shared.word));
    var r = try std.Thread.spawn(.{}, piTimesOutReal, .{&shared});
    r.join();
    try testing.expectEqual(errOf(.TIMEDOUT), shared.timed);
    _ = try ok(unlockPi(&shared.word));
    // A thread that exits holding a lock: its first waiter is handed it.
    shared.word = 0;
    var holder = try std.Thread.spawn(.{}, piExitsHolding, .{&shared});
    sleepsMs(1);
    try testing.expectEqual(@as(isize, 0), lockPi(&shared.word));
    holder.join();
    try testing.expectEqual(me | futex_waiters_bit, shared.word);
    _ = try ok(unlockPi(&shared.word));
    var died: u32 = futex_owner_died_bit;
    try testing.expectEqual(@as(isize, 0), lockPi(&died));
    try testing.expectEqual(futex_owner_died_bit | me, died);
    // A chain of owners back to this thread: `EDEADLK`.
    _ = try ok(lockPi(&shared.word));
    var c = try std.Thread.spawn(.{}, piHoldsOtherThenWants, .{&shared});
    sleepsMs(2);
    try testing.expectEqual(errOf(.DEADLK), lockPi(&shared.other));
    _ = try ok(unlockPi(&shared.word));
    c.join();
    try testing.expectEqual(@as(u32, 0), shared.other);
}

test "system-call mode: priority-inheritance futexes, as Linux's FUTEX_LOCK_PI and FUTEX_UNLOCK_PI" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    // With spurious wakeups, as every futex wait may have them.
    try tardis.check(gpa, locksPi, .{ .iterations = 20, .mode = .syscalls });
}

// --- /proc files answered from the simulation (revision 160) ------------------------------

fn readProc(path: [*:0]const u8, buf: []u8) ![]u8 {
    const fd = try open(path, o_rdonly);
    defer close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = try ok(sys(.read, fd, @intFromPtr(buf.ptr) + n, buf.len - n, 0));
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

fn readsProc(env: *Env) !void {
    var buf: [4096]u8 = undefined;
    // Memory as `sysinfo` says it: 8 GiB, all free, no swap.
    const mem = try readProc("/proc/meminfo", &buf);
    try testing.expect(std.mem.startsWith(u8, mem, "MemTotal:        8388608 kB\nMemFree:         8388608 kB\n"));
    try testing.expect(std.mem.indexOf(u8, mem, "\nSwapTotal:             0 kB\n") != null);
    try testing.expect(std.mem.indexOf(u8, mem, "\nHugepagesize:       2048 kB\n") != null);
    // Uptime from the node's boot clock, moving with a sleep.
    var up_text: [64]u8 = undefined;
    const up_before = try std.fmt.parseFloat(f64, std.mem.sliceTo(try readProc("/proc/uptime", &up_text), ' '));
    sleepsMs(900);
    const up_after = try std.fmt.parseFloat(f64, std.mem.sliceTo(try readProc("/proc/uptime", &up_text), ' '));
    try testing.expect(up_after - up_before >= 0.89 and up_after - up_before < 0.95);
    // The processors the check says.
    const cpu = try readProc("/proc/cpuinfo", &buf);
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, cpu, "processor\t:"));
    // `uname`'s name and release.
    try testing.expectEqualStrings("6.1.0\n", try readProc("/proc/sys/kernel/osrelease", &buf));
    try testing.expectEqualStrings("Linux\n", try readProc("/proc/sys/kernel/ostype", &buf));
    try testing.expectEqualStrings("tardis\n", try readProc("/proc/sys/kernel/hostname", &buf));
    try testing.expect(std.mem.startsWith(u8, try readProc("/proc/version", &buf), "Linux version 6.1.0 "));
    try testing.expectEqualStrings("0.00 0.00 0.00 1/1 1\n", try readProc("/proc/loadavg", &buf));
    // A new UUID at each read, of version 4; one boot id per boot.
    var one: [64]u8 = undefined;
    var two: [64]u8 = undefined;
    const uuid_a = try readProc("/proc/sys/kernel/random/uuid", &one);
    const uuid_b = try readProc("/proc/sys/kernel/random/uuid", &two);
    try testing.expectEqual(@as(usize, 37), uuid_a.len);
    try testing.expectEqual(@as(u8, '4'), uuid_a[14]);
    try testing.expect(!std.mem.eql(u8, uuid_a, uuid_b));
    const b1 = try readProc("/proc/sys/kernel/random/boot_id", &one);
    const b2 = try readProc("/proc/sys/kernel/random/boot_id", &two);
    try testing.expectEqualStrings(b1, b2);
    // `/proc/self/exe`: a fixed path.
    var link: [64]u8 = undefined;
    const n = try ok(sys(.readlink, @intFromPtr("/proc/self/exe"), @intFromPtr(&link), link.len, 0));
    try testing.expectEqualStrings("/bin/program", link[0..n]);
    // A regular file of no size; read whole, then from the start again;
    // from the end is `EINVAL`, as procfs's; not for writing; no epoll.
    const fd = try open("/proc/loadavg", o_rdonly);
    defer close(fd);
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, fd, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u32, 0o100444), std.mem.readInt(u32, st[24..28], .little));
    try testing.expectEqual(@as(isize, 21), sys(.read, fd, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(@as(isize, 0), sys(.read, fd, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(@as(isize, 5), sys(.lseek, fd, 5, 0, 0));
    try testing.expectEqual(@as(isize, 4), sys6(.pread64, fd, @intFromPtr(&buf), 4, 0, 0, 0));
    try testing.expectEqualStrings("0.00", buf[0..4]);
    try testing.expectEqual(@as(isize, 16), sys(.read, fd, @intFromPtr(&buf), buf.len, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.lseek, fd, 0, 2, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, fd, @intFromPtr("x"), 1, 0));
    try testing.expectEqual(errOf(.NOTTY), sys(.ioctl, fd, 0x5401, @intFromPtr(&buf), 0));
    // procfs's files have a `poll`: an epoll set takes one, always ready
    // (found by review).
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close(ep);
    var ev: extern struct { events: u32 align(1), data: u64 align(1) } = .{ .events = 1, .data = 0 };
    try testing.expectEqual(@as(isize, 0), sys(.epoll_ctl, ep, 1, fd, @intFromPtr(&ev)));
    try testing.expectEqual(@as(isize, 1), sys(.epoll_wait, ep, @intFromPtr(&ev), 1, 0));
    // Its own path, by its descriptor.
    var fdlink: [64]u8 = undefined;
    var fdpath: [32]u8 = undefined;
    const fdn = try ok(sys(.readlink, @intFromPtr((try std.mem.printSentinel(&fdpath, "/proc/self/fd/{d}", .{fd}, 0)).ptr), @intFromPtr(&fdlink), fdlink.len, 0));
    try testing.expectEqualStrings("/proc/loadavg", fdlink[0..fdn]);
    // What is left to read.
    _ = try ok(sys(.lseek, fd, 15, 0, 0));
    var left: i32 = -1;
    _ = try ok(sys(.ioctl, fd, 0x541B, @intFromPtr(&left), 0));
    try testing.expectEqual(@as(i32, 6), left);
    // Kept open and read from the start again, it is made anew (found by
    // review): a monitor's uptime moves.
    const upfd = try open("/proc/uptime", o_rdonly);
    defer close(upfd);
    _ = try ok(sys6(.pread64, upfd, @intFromPtr(&up_text), up_text.len, 0, 0, 0));
    const first = try std.fmt.parseFloat(f64, std.mem.sliceTo(&up_text, ' '));
    sleepsMs(500);
    _ = try ok(sys6(.pread64, upfd, @intFromPtr(&up_text), up_text.len, 0, 0, 0));
    const second = try std.fmt.parseFloat(f64, std.mem.sliceTo(&up_text, ' '));
    try testing.expect(second - first >= 0.49);
    // A `/proc/sys` file: sought from a size of 0, and writable by mode.
    const host = try open("/proc/sys/kernel/hostname", o_rdonly);
    defer close(host);
    try testing.expectEqual(@as(isize, 3), sys(.lseek, host, 3, 2, 0));
    _ = try ok(sys(.fstat, host, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(u32, 0o100644), std.mem.readInt(u32, st[24..28], .little));
    try testing.expectEqual(errOf(.NOTDIR), openAt(cwd, "/proc/meminfo", o_rdonly | o_directory));
    // A new boot, a new boot id.
    try env.crashAndReboot(.process_crash);
    const b3 = try readProc("/proc/sys/kernel/random/boot_id", &two);
    try testing.expect(!std.mem.eql(u8, b1, b3));
}

test "system-call mode: /proc files a runtime reads are answered from the simulation" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, readsProc, .{ .iterations = 5, .mode = .syscalls, .processors = 3 });
}

fn writesProc(env: *Env) !void {
    _ = env;
    _ = openAt(cwd, "/proc/sys/kernel/hostname", 1); // O_WRONLY
}

fn opensProcSelfMaps(env: *Env) !void {
    _ = env;
    _ = openAt(cwd, "/proc/self/maps", o_rdonly);
}

test "system-call mode: a /proc file written to, or one about the real process, is still a stray call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    inline for (.{ writesProc, opensProcSelfMaps }) |body| {
        try testing.expectError(error.StraySyscall, tardis.check(gpa, body, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
    }
}

// --- a non-blocking connect into a partition goes on in the background (revision 161) ----

var accepted_on_one: u32 = 0;

fn acceptsOnNodeOne() void {
    const l = ok(sys(.socket, 2, 1, 0, 0)) catch return;
    const at = sockaddr(.{ 0, 0, 0, 0 }, 7900);
    _ = ok(sys(.bind, l, @intFromPtr(&at), @sizeOf(SockaddrIn), 0)) catch return;
    _ = ok(sys(.listen, l, 4, 0, 0)) catch return;
    while (true) {
        const c = ok(sys(.accept, l, 0, 0, 0)) catch return;
        accepted_on_one += 1;
        _ = sys(.write, c, @intFromPtr("hi"), 2, 0);
    }
}

const pollout_bit = 4;

fn pollOne(fd: usize, events: i16) !i16 {
    var pfd: [1]extern struct { fd: i32, events: i16, revents: i16 } = .{.{ .fd = @intCast(fd), .events = events, .revents = 0 }};
    _ = try ok(sys(.poll, @intFromPtr(&pfd), 1, 0, 0));
    return pfd[0].revents;
}

fn connectsInBackground(env: *Env) !void {
    accepted_on_one = 0;
    try env.spawnOn(1, acceptsOnNodeOne, .{});
    sleepsMs(1);
    env.partition(0, 1);
    const far = sockaddr(.{ 10, 0, 0, 2 }, 7900);
    const c = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0)); // SOCK_NONBLOCK
    defer close(c);
    // In progress at once: no virtual time passes in the call.
    var before = try monotonicNs();
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, c, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(@as(u64, 0), try monotonicNs() - before);
    // Linux's `SYN_SENT`: nothing to poll, no error, not connected.
    try testing.expectEqual(@as(i16, 0), try pollOne(c, pollout_bit | 1));
    try testing.expectEqual(@as(i32, 0), try socketError(c));
    try testing.expectEqual(errOf(.ALREADY), sys(.connect, c, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(errOf(.AGAIN), sys6(.sendto, c, @intFromPtr("x"), 1, 0, 0, 0));
    var buf: [4]u8 = undefined;
    try testing.expectEqual(errOf(.AGAIN), sys(.read, c, @intFromPtr(&buf), 4, 0));
    var peer: SockaddrIn = undefined;
    var peer_len: u32 = @sizeOf(SockaddrIn);
    try testing.expectEqual(errOf(.NOTCONN), sys(.getpeername, c, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
    const here = sockaddr(.{ 0, 0, 0, 0 }, 7901);
    try testing.expectEqual(errOf(.INVAL), sys(.bind, c, @intFromPtr(&here), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(errOf(.INVAL), sys(.listen, c, 1, 0, 0));
    // The way opens before the attempt's own timeout: it connects, as
    // Linux's retransmitted SYN does.
    sleepsMs(500);
    env.healAll();
    var pfd: [1]extern struct { fd: i32, events: i16, revents: i16 } = .{.{ .fd = @intCast(c), .events = pollout_bit, .revents = 0 }};
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&pfd), 1, 5000, 0));
    try testing.expectEqual(@as(i32, 0), try socketError(c));
    _ = try ok(sys(.getpeername, c, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
    try testing.expectEqual(@as(u16, 7900), std.mem.bigToNative(u16, peer.port_be));
    // A blocking read waits for the server's greeting.
    _ = try ok(sys(.fcntl, c, 4, 0, 0));
    try testing.expectEqual(@as(isize, 2), sys(.read, c, @intFromPtr(&buf), 4, 0));

    // Cut for good: the attempt ends at its own timeout, its error left for
    // `SO_ERROR` and `poll`.
    env.partition(0, 1);
    const d = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
    defer close(d);
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, d, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    before = try monotonicNs();
    pfd = .{.{ .fd = @intCast(d), .events = pollout_bit, .revents = 0 }};
    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&pfd), 1, 60_000, 0));
    const waited = try monotonicNs() - before;
    try testing.expect(waited >= 9 * std.time.ns_per_s and waited <= 11 * std.time.ns_per_s);
    try testing.expect(pfd[0].revents & 8 != 0); // POLLERR
    try testing.expectEqual(@as(i32, @backingInt(linux.E.TIMEDOUT)), try socketError(d));

    // A blocking `connect` on a socket whose attempt goes on waits for its
    // end, as Linux's does.
    const e = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
    defer close(e);
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, e, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.fcntl, e, 4, 0, 0));
    var healer = try env.io.concurrent(healsLater, .{env});
    try testing.expectEqual(@as(isize, 0), sys(.connect, e, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    healer.await(env.io);

    // Closed while its attempt goes on: the attempt ends there, and the
    // server sees nothing of it when the way opens (found by review).
    env.partition(0, 1);
    sleepsMs(10);
    const seen = accepted_on_one;
    const f = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, f, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    close(f);
    // Shut down while it goes on: ended too, as Linux's `inet_shutdown`
    // disconnects it; the socket is not connected after.
    const g = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
    defer close(g);
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, g, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(@as(isize, 0), sys(.shutdown, g, 2, 0, 0));
    // A blocking read with `SO_RCVTIMEO` on a socket whose attempt goes on
    // gives up at its timeout (found by review).
    const h = try ok(sys(.socket, 2, 1 | 0o4000, 0, 0));
    defer close(h);
    try testing.expectEqual(errOf(.INPROGRESS), sys(.connect, h, @intFromPtr(&far), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.fcntl, h, 4, 0, 0));
    _ = try ok(setTimeout(h, 20, 0, 200_000)); // SO_RCVTIMEO, 200 ms
    before = try monotonicNs();
    try testing.expectEqual(errOf(.AGAIN), sys(.read, h, @intFromPtr(&buf), 4, 0));
    try testing.expectEqual(200 * std.time.ns_per_ms, try monotonicNs() - before);
    try testing.expectEqual(errOf(.INVAL), sys(.shutdown, h, 7, 0, 0));
    try testing.expectEqual(@as(isize, 0), sys(.shutdown, h, 2, 0, 0));
    env.healAll();
    sleepsMs(100);
    try testing.expectEqual(seen, accepted_on_one);
    try testing.expectEqual(errOf(.NOTCONN), sys(.getpeername, g, @intFromPtr(&peer), @intFromPtr(&peer_len), 0));
}

fn healsLater(env: *Env) void {
    sleepsMs(300);
    env.healAll();
}

test "system-call mode: a non-blocking connect into a partition is in progress at once and ends in the background, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, connectsInBackground, .{ .iterations = 10, .mode = .syscalls, .nodes = 2 });
}

// --- open flags: O_NOFOLLOW, O_SYNC, O_DSYNC, O_DIRECT, O_PATH (revision 163) -----------

const o_nofollow = 0o400000;
const o_dsync = 0o10000;
const o_sync = 0o4010000;
const o_direct = 0o40000;
const o_path = 0o10000000;

fn opensWithFlags(env: *Env) !void {
    const io = env.io;
    // O_NOFOLLOW: a symbolic link as the last component is refused; one
    // on the way is followed; O_CREAT|O_EXCL says EEXIST first.
    const t = try open("target", o_creat | o_rdwr);
    close(t);
    try env.dir.createDir(io, "d", .default_dir);
    try env.dir.symLink(io, "target", "link", .{});
    try env.dir.symLink(io, "d", "dlink", .{ .is_directory = true });
    try testing.expectEqual(errOf(.LOOP), openAt(cwd, "link", o_rdonly | o_nofollow));
    try testing.expectEqual(errOf(.EXIST), openAt(cwd, "link", o_creat | o_excl | o_rdwr | o_nofollow));
    close(try ok(openAt(cwd, "target", o_rdonly | o_nofollow)));
    close(try ok(openAt(cwd, "dlink/new", o_creat | o_rdwr | o_nofollow)));
    // O_SYNC and O_DSYNC: shown by F_GETFL, and not changed by F_SETFL.
    const s1 = try open("synced", o_creat | o_rdwr | o_sync);
    defer close(s1);
    try testing.expectEqual(@as(usize, o_sync), try ok(sys(.fcntl, s1, 3, 0, 0)) & o_sync);
    _ = try ok(sys(.fcntl, s1, 4, 0, 0));
    try testing.expectEqual(@as(usize, o_sync), try ok(sys(.fcntl, s1, 3, 0, 0)) & o_sync);
    const s2 = try open("dsynced", o_creat | o_rdwr | o_dsync);
    defer close(s2);
    try testing.expectEqual(@as(usize, o_dsync), try ok(sys(.fcntl, s2, 3, 0, 0)) & o_sync);
    // O_DIRECT: buffer, length and offset on 512 bytes, or EINVAL.
    const dfd = try open("direct", o_creat | o_rdwr | o_direct);
    defer close(dfd);
    var block: [1024]u8 align(512) = @splat('d');
    try testing.expectEqual(errOf(.INVAL), sys(.write, dfd, @intFromPtr(&block) + 1, 512, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.write, dfd, @intFromPtr(&block), 100, 0));
    try testing.expectEqual(errOf(.INVAL), sys6(.pwrite64, dfd, @intFromPtr(&block), 512, 3, 0, 0));
    try testing.expectEqual(@as(isize, 512), sys(.write, dfd, @intFromPtr(&block), 512, 0));
    try testing.expectEqual(@as(isize, 512), sys6(.pread64, dfd, @intFromPtr(&block) + 512, 512, 0, 0, 0));
    try testing.expectEqual(@as(usize, o_direct), try ok(sys(.fcntl, dfd, 3, 0, 0)) & o_direct);
    _ = try ok(sys(.fcntl, dfd, 4, 0, 0)); // F_SETFL clears it
    try testing.expectEqual(@as(isize, 3), sys(.write, dfd, @intFromPtr("abc"), 3, 0));
    // O_PATH: names the file; no reading or writing; fstat and being
    // relative to work.
    const p = try open("target", o_path);
    defer close(p);
    var buf: [4]u8 = undefined;
    try testing.expectEqual(errOf(.BADF), sys(.read, p, @intFromPtr(&buf), 4, 0));
    try testing.expectEqual(errOf(.BADF), sys(.write, p, @intFromPtr("x"), 1, 0));
    var st: [144]u8 = undefined;
    _ = try ok(sys(.fstat, p, @intFromPtr(&st), 0, 0));
    try testing.expectEqual(@as(usize, o_path), try ok(sys(.fcntl, p, 3, 0, 0)) & o_path);
    const pd = try open("d", o_path | o_directory);
    defer close(pd);
    close(try ok(openAt(pd, "new", o_rdonly)));
    // Without O_NOFOLLOW it follows a link, as Linux's (found by review).
    const pl = try open("link", o_path);
    close(pl);
    const pdl = try open("dlink", o_path | o_directory);
    close(pdl);
    // Every call but these few refuses it (found by review).
    try testing.expectEqual(errOf(.BADF), sys(.fsync, p, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.lseek, p, 0, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.flock, p, 1, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.fchmod, p, 0o600, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.ftruncate, p, 0, 0, 0));
    var dents: [256]u8 = undefined;
    try testing.expectEqual(errOf(.BADF), sys(.getdents64, pd, @intFromPtr(&dents), dents.len, 0));
    try testing.expectEqual(@as(usize, o_path), try ok(sys(.fcntl, p, 3, 0, 0)));
    // O_DIRECT|O_APPEND: the offset that counts is the end (found by
    // review); a read at the end returns 0 unchecked.
    const ap = try open("appended", o_creat | o_rdwr);
    const hundred: [100]u8 = @splat('x');
    try writeAll(ap, &hundred);
    close(ap);
    const da = try open("appended", o_wronly | o_append | o_direct);
    defer close(da);
    try testing.expectEqual(errOf(.INVAL), sys(.write, da, @intFromPtr(&block), 512, 0));
    const dr = try open("appended", o_rdonly | o_direct);
    defer close(dr);
    try testing.expectEqual(@as(isize, 0), sys6(.pread64, dr, @intFromPtr(&block) + 1, 3, 4096, 0, 0));
}

test "system-call mode: O_NOFOLLOW, O_SYNC, O_DSYNC, O_DIRECT and O_PATH, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // Alignment is what is tested: no short transfers.
    try tardis.check(gpa, opensWithFlags, .{ .iterations = 5, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 } });
}

/// O_SYNC: what a write returned is kept by a power loss with no `fsync`,
/// and without it, it may not be.
var unsynced_lost: u32 = 0;

fn writesSynced(env: *Env) !void {
    const io = env.io;
    // The file and its name are durable before the writes.
    const f0 = try open("log", o_creat | o_rdwr);
    try fsync(f0);
    close(f0);
    const root = try open(".", o_rdonly | o_directory);
    try fsync(root);
    close(root);
    const synced = try open("log", o_wronly | o_sync);
    try writeAll(synced, "kept");
    close(synced);
    try env.crashAndReboot(.power_loss);
    var content: [16]u8 = undefined;
    try testing.expectEqualStrings("kept", try env.dir.readFile(io, "log", &content));
    // Without it: may be lost.
    const plain = try open("log", o_wronly | o_trunc);
    try writeAll(plain, "maybe");
    close(plain);
    try env.crashAndReboot(.power_loss);
    const later = env.dir.readFile(io, "log", &content) catch "";
    if (!std.mem.eql(u8, later, "maybe")) unsynced_lost += 1;
}

test "system-call mode: a write with O_SYNC is kept by a power loss, as an fsync after it would keep it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    unsynced_lost = 0;
    try tardis.check(gpa, writesSynced, .{ .iterations = 50, .mode = .syscalls, .personas = &.{.linux_ext4} });
    try testing.expect(unsynced_lost > 0);
}

// --- POSIX record locks against open-file-description locks (revision 164) ------------

const f_getlk = 5;
const f_setlk = 6;
const f_setlkw = 7;

fn getLock(fd: usize, cmd: usize, kind: i16, start: i64, len: i64) !Flock {
    var fl: Flock = .{ .type = kind, .start = start, .len = len };
    _ = try ok(sys(.fcntl, fd, cmd, @intFromPtr(&fl), 0));
    return fl;
}

var posix_wait_result: isize = 1;

fn posixWaits(fd: usize) void {
    posix_wait_result = lockRange(fd, f_setlkw, f_wrlck, 40, 5);
}

fn posixLocks(env: *Env) !void {
    const a = try open("posix", o_creat | o_rdwr);
    defer close(a);
    try writeAll(a, "0123456789abcdefghij");
    const b = try open("posix", o_rdwr);
    const c = try open("posix", o_rdwr);
    defer close(c);
    // The process's own never conflict, through whichever open file.
    _ = try ok(lockRange(a, f_setlk, f_wrlck, 0, 10));
    _ = try ok(lockRange(b, f_setlk, f_wrlck, 0, 10));
    try testing.expectEqual(@as(i16, f_unlck), (try getLock(b, f_getlk, f_wrlck, 0, 10)).type);
    // An open file's lock meets them: refused, and told of them, with the
    // process's number.
    try testing.expectEqual(errOf(.AGAIN), lockRange(c, f_ofd_setlk, f_rdlck, 5, 1));
    const seen = try getLock(c, f_ofd_getlk, f_rdlck, 5, 1);
    try testing.expectEqual(@as(i16, f_wrlck), seen.type);
    try testing.expectEqual(@as(i64, 0), seen.start);
    try testing.expectEqual(@as(i64, 10), seen.len);
    try testing.expectEqual(@as(i32, @intCast(sys(.getpid, 0, 0, 0, 0))), seen.pid);
    // And the other way: an open file's lock refuses the process's, and
    // `F_GETLK` tells of it with no process (-1).
    _ = try ok(lockRange(c, f_ofd_setlk, f_rdlck, 20, 10));
    try testing.expectEqual(errOf(.AGAIN), lockRange(a, f_setlk, f_wrlck, 25, 1));
    const other = try getLock(a, f_getlk, f_wrlck, 25, 1);
    try testing.expectEqual(@as(i16, f_rdlck), other.type);
    try testing.expectEqual(@as(i32, -1), other.pid);
    _ = try ok(lockRange(a, f_setlk, f_rdlck, 25, 1)); // reading with reading
    // Closing any descriptor of the file gives the process's locks up, as
    // POSIX has it: those taken through `a` too.
    close(b);
    _ = try ok(lockRange(c, f_ofd_setlk, f_wrlck, 0, 10));
    _ = try ok(lockRange(c, f_ofd_setlk, f_unlck, 0, 0));
    // `F_SETLKW` waits, in virtual time, for an open file's lock to go.
    _ = try ok(lockRange(c, f_ofd_setlk, f_wrlck, 40, 5));
    posix_wait_result = 1;
    var waiter = try env.io.concurrent(posixWaits, .{a});
    sleepsMs(10);
    try testing.expectEqual(@as(isize, 1), posix_wait_result);
    _ = try ok(lockRange(c, f_ofd_setlk, f_unlck, 40, 5));
    waiter.await(env.io);
    try testing.expectEqual(@as(isize, 0), posix_wait_result);
    // Linux's errors, as the open files' calls have them, but `l_pid`,
    // which a POSIX lock ignores.
    var fl: Flock = .{ .type = f_wrlck, .start = 0, .len = 1, .pid = 1234 };
    _ = try ok(sys(.fcntl, a, f_setlk, @intFromPtr(&fl), 0));
    try testing.expectEqual(errOf(.INVAL), lockRange(a, f_getlk, f_unlck, 0, 1));
    try testing.expectEqual(errOf(.FAULT), sys(.fcntl, a, f_setlk, 0, 0));
}

var posix_closed_result: isize = 1;

fn posixWaitsThrough(fd: usize) void {
    posix_closed_result = lockRange(fd, f_setlkw, f_wrlck, 60, 1);
}

/// Found by review: a POSIX lock that waits through a number closed
/// meanwhile says `EBADF` once it would be granted, and holds nothing, as
/// Linux's `fcntl_setlk`; a passed descriptor dropped unreceived is not
/// the process's close, and its locks stay.
fn posixLockEdges(env: *Env) !void {
    const a = try open("edges", o_creat | o_rdwr);
    defer close(a);
    const c = try open("edges", o_rdwr);
    defer close(c);
    // Through a number closed, a duplicate keeping the file.
    const b = try open("edges", o_rdwr);
    const d = try ok(sys(.dup, b, 0, 0, 0));
    defer close(d);
    _ = try ok(lockRange(c, f_ofd_setlk, f_wrlck, 60, 1));
    posix_closed_result = 1;
    var waiter = try env.io.concurrent(posixWaitsThrough, .{b});
    sleepsMs(5);
    close(b);
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 1), posix_closed_result); // still waiting
    _ = try ok(lockRange(c, f_ofd_setlk, f_unlck, 60, 1));
    waiter.await(env.io);
    try testing.expectEqual(errOf(.BADF), posix_closed_result);
    _ = try ok(lockRange(c, f_ofd_setlk, f_wrlck, 60, 1)); // nothing held
    _ = try ok(lockRange(c, f_ofd_setlk, f_unlck, 60, 1));
    // A passed descriptor dropped: the lock stays.
    _ = try ok(lockRange(a, f_setlk, f_wrlck, 0, 10));
    const pair = try socketPair(0);
    defer close(pair[0]);
    defer close(pair[1]);
    try testing.expectEqual(errOf(.BADF), sendFds(pair[0], "x", &.{ @intCast(a), 999 }));
    try testing.expectEqual(errOf(.AGAIN), lockRange(c, f_ofd_setlk, f_wrlck, 0, 1));
    // The root descriptor: read-locked, not write-locked.
    const root: usize = @intCast(tardis.syscall_root_fd);
    _ = try ok(lockRange(root, f_setlk, f_rdlck, 0, 0));
    try testing.expectEqual(errOf(.BADF), lockRange(root, f_setlk, f_wrlck, 0, 0));
}

test "system-call mode: POSIX record locks are the process's, and meet open-file-description locks as on Linux" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, posixLocks, .{ .iterations = 10, .mode = .syscalls });
    try tardis.check(gpa, posixLockEdges, .{ .iterations = 10, .mode = .syscalls });
}

// --- several processes on one node, and the death of one (revision 170) ------------------

var proc_a_fd: usize = 0;
var proc_a_pid: i32 = 0;
var proc_b_result: isize = 1;

/// Process A: its own numbers and pid, a POSIX lock, a write it never
/// syncs, a pipe (whose close is a scheduling point), then a wait for
/// ever (until it is killed).
fn processHolds() void {
    proc_a_fd = open("db", o_creat | o_rdwr) catch return;
    proc_a_pid = @intCast(sys(.getpid, 0, 0, 0, 0));
    _ = lockRange(proc_a_fd, f_setlk, f_wrlck, 0, 10);
    writeAll(proc_a_fd, "hot journal") catch return;
    var fds: [2]i32 = undefined;
    _ = sys(.pipe2, @intFromPtr(&fds), 0, 0, 0);
    while (true) sleepsMs(500);
}

/// Process B: waits for the lock A holds.
fn processWaits() void {
    const fd = open("db", o_rdwr) catch return;
    proc_b_result = lockRange(fd, f_setlkw, f_wrlck, 0, 10);
    close(fd);
}

fn processesOnOneNode(env: *Env) !void {
    // The body's own number 3, which A's numbers do not see.
    const mine = try open("mine", o_creat | o_rdwr);
    try testing.expectEqual(@as(usize, 3), mine);
    proc_a_fd = 0;
    proc_a_pid = 0;
    proc_b_result = 1;
    const a = try env.spawnProcess(0, processHolds, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(usize, 3), proc_a_fd);
    try testing.expectEqual(a.pid(), proc_a_pid);
    try testing.expect(proc_a_pid != @as(i32, @intCast(sys(.getpid, 0, 0, 0, 0))));
    // A's POSIX lock is another process's for the body: refused, and
    // `F_GETLK` names A.
    const db = try open("db", o_rdwr);
    try testing.expectEqual(errOf(.AGAIN), lockRange(db, f_setlk, f_wrlck, 5, 1));
    const seen = try getLock(db, f_getlk, f_wrlck, 5, 1);
    try testing.expectEqual(@as(i16, f_wrlck), seen.type);
    try testing.expectEqual(a.pid(), seen.pid);
    // B waits for it, in virtual time.
    const b = try env.spawnProcess(0, processWaits, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 1), proc_b_result);
    try testing.expect(env.processAlive(a));
    // A dies: once its exit has run its descriptors are closed, its lock
    // is gone, and B has it; what A wrote is in the page cache; the node
    // did not reboot.
    env.killProcess(a);
    sleepsMs(5);
    try testing.expect(!env.processAlive(a));
    try testing.expectEqual(@as(isize, 0), proc_b_result);
    try testing.expect(!env.processAlive(b));
    var content: [32]u8 = undefined;
    const got = try ok(sys(.pread64, db, @intFromPtr(&content), content.len, 0));
    try testing.expectEqualStrings("hot journal", content[0..got]);
    try testing.expectEqual(@as(usize, 0), env.crashCount());
    // The body's own number is as it was.
    try writeAll(mine, "still mine");
    close(db);
    close(mine);
}

var proc_first_fd: usize = 0;

/// Waits for ever (until it is killed or its node crashes).
fn processSleeps() void {
    while (true) sleepsMs(500);
}

var proc_try_result: isize = 1;

/// Takes a POSIX write lock on "shared" and returns without closing or
/// unlocking: its exit must give them up.
fn processLocksAndReturns() void {
    const fd = open("shared", o_creat | o_rdwr) catch return;
    _ = lockRange(fd, f_setlk, f_wrlck, 0, 1);
}

/// Holds a POSIX write lock on "shared", then waits for ever.
fn processLocksAndSleeps() void {
    const fd = open("shared", o_creat | o_rdwr) catch return;
    _ = lockRange(fd, f_setlk, f_wrlck, 0, 1);
    while (true) sleepsMs(500);
}

/// Tries the lock on "shared" once.
fn processTriesLock() void {
    const fd = open("shared", o_creat | o_rdwr) catch return;
    proc_try_result = lockRange(fd, f_setlk, f_wrlck, 0, 1);
    close(fd);
}

/// Connects to the body's listener on port 7100, and waits for ever.
fn processConnects() void {
    const c = ok(sys(.socket, 2, 1, 0, 0)) catch return;
    const to = sockaddr(.{ 127, 0, 0, 1 }, 7100);
    if (sys(.connect, c, @intFromPtr(&to), @sizeOf(SockaddrIn), 0) == 0) proc_connected = true;
    while (true) sleepsMs(500);
}

var proc_connected = false;

/// Found by review (no test said so): a killed process's peer sees its
/// connection close.
fn processPeerSeesClose(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    defer close(listener);
    const bound = sockaddr(.{ 0, 0, 0, 0 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&bound), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    proc_connected = false;
    const p = try env.spawnProcess(0, processConnects, .{});
    const conn = try ok(sys(.accept, listener, 0, 0, 0));
    defer close(conn);
    // Killed once its connect has returned (a socket killed half way
    // through its handshake is another matter).
    while (!proc_connected) sleepsMs(1);
    env.killProcess(p);
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.read, conn, @intFromPtr(&buf), buf.len, 0));
    try testing.expect(!env.processAlive(p));
}

test "system-call mode: the peer of a killed process sees its connection close" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processPeerSeesClose, .{ .iterations = 10, .mode = .syscalls });
}

/// Found by review: a process killed from another node had the killer's
/// node's files closed in its place; and a process that returned kept
/// what it had open.
fn processesExitAndKillAcross(env: *Env) !void {
    // The body's own file on node 0, in the slot node 1's first file
    // takes there.
    const mine = try open("mine", o_creat | o_rdwr);
    defer close(mine);
    // On node 1: a process that returns holding a lock, then one that
    // tries it.
    _ = try env.spawnProcess(1, processLocksAndReturns, .{});
    sleepsMs(5);
    proc_try_result = 1;
    _ = try env.spawnProcess(1, processTriesLock, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 0), proc_try_result);
    // A process on node 1 holding the lock, killed from node 0.
    const holder = try env.spawnProcess(1, processLocksAndSleeps, .{});
    sleepsMs(5);
    proc_try_result = 1;
    _ = try env.spawnProcess(1, processTriesLock, .{});
    sleepsMs(5);
    try testing.expectEqual(errOf(.AGAIN), proc_try_result);
    env.killProcess(holder);
    sleepsMs(5);
    try testing.expect(!env.processAlive(holder));
    proc_try_result = 1;
    _ = try env.spawnProcess(1, processTriesLock, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 0), proc_try_result);
    // The body's own file on node 0 is open still.
    try writeAll(mine, "still open");
}

test "system-call mode: a process that returns gives up what it held, and one killed from another node is closed on its own" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processesExitAndKillAcross, .{ .iterations = 5, .mode = .syscalls, .nodes = 2 });
}

/// A new process: the first number it is given.
fn processFirstNumber() void {
    proc_first_fd = open("fresh", o_creat | o_rdwr) catch 0;
    if (proc_first_fd != 0) close(proc_first_fd);
}

fn processesEnd(env: *Env) !void {
    // Killing a process that holds a file leaves the body's own numbers
    // (a pipe here) as they were.
    var fds: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    const holder = try env.spawnProcess(0, processHolds, .{});
    sleepsMs(5);
    env.killProcess(holder);
    env.killProcess(holder); // a process already gone is left alone
    // The body's pipe works as before.
    try writeAll(@intCast(fds[1]), "x");
    var byte: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 1), sys(.read, @intCast(fds[0]), @intFromPtr(&byte), 1, 0));
    close(@intCast(fds[0]));
    close(@intCast(fds[1]));
    // A new process gets 3 first, whatever the killed one had.
    proc_first_fd = 0;
    const fresh = try env.spawnProcess(0, processFirstNumber, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(usize, 3), proc_first_fd);
    try testing.expect(!env.processAlive(fresh));
    try testing.expectEqual(@as(u8, 2), fresh.number);
    // A crash of the node ends every process on it.
    const waiter = try env.spawnProcess(1, processSleeps, .{});
    sleepsMs(5);
    try testing.expect(env.processAlive(waiter));
    env.crashNode(1, .process_crash);
    try testing.expect(!env.processAlive(waiter));
    // Fifteen processes a node in a run, then no more.
    var n: usize = 0;
    while (n < 15 - 1) : (n += 1) _ = try env.spawnProcess(1, processFirstNumber, .{});
    try testing.expectError(error.TooManyProcesses, env.spawnProcess(1, processFirstNumber, .{}));
    sleepsMs(5);
}

test "system-call mode: a killed process is gone for good, its numbers with it; a node crash ends every process on it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processesEnd, .{ .iterations = 5, .mode = .syscalls, .nodes = 2 });
}

test "system-call mode: processes on one node have their own numbers, pids and POSIX locks, and one can be killed alone" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processesOnOneNode, .{ .iterations = 10, .mode = .syscalls });
}

// --- a crash of one process at a file operation (revision 171) ----------------------------

var crash_writes: usize = 0;
var crash_other_writes: usize = 0;

/// Holds a POSIX lock on "shared", then appends to "journal" a byte at a
/// time, counting each write that came back, and waits for ever.
fn processJournals() void {
    const lock = open("shared", o_creat | o_rdwr) catch return;
    _ = lockRange(lock, f_setlk, f_wrlck, 0, 1);
    const fd = open("journal", o_creat | o_rdwr) catch return;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        writeAll(fd, "j") catch return;
        crash_writes += 1;
    }
    while (true) sleepsMs(500);
}

/// Another process of the same node: its file operations are not the
/// crashing process's.
fn processWritesOther() void {
    const fd = open("other", o_creat | o_rdwr) catch return;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        writeAll(fd, "o") catch return;
        crash_other_writes += 1;
    }
    close(fd);
}

fn processCrashesAt(env: *Env, at: ?u32, writes: ?usize) !void {
    crash_writes = 0;
    crash_other_writes = 0;
    proc_try_result = 1;
    const other = try env.spawnProcess(0, processWritesOther, .{});
    const p = try env.spawnProcess(0, processJournals, .{});
    env.crashAt(.{ .process = p, .after_file_ops = at, .within = 8 });
    try testing.expect(env.crashArmed());
    sleepsMs(5);
    // It died at one of its own operations, the other process ran on to
    // its end, and the node did not crash.
    try testing.expect(!env.crashArmed());
    try testing.expect(!env.processAlive(p));
    try testing.expect(!env.processAlive(other));
    try testing.expectEqual(@as(usize, 20), crash_other_writes);
    try testing.expect(crash_writes < 8);
    if (writes) |n| try testing.expectEqual(n, crash_writes);
    try testing.expectEqual(@as(usize, 0), env.crashCount());
    // Its exit gave its lock up.
    _ = try env.spawnProcess(0, processTriesLock, .{});
    sleepsMs(5);
    try testing.expectEqual(@as(isize, 0), proc_try_result);
    // What it wrote before it died is there, unsynced, in the page cache.
    const fd = open("journal", o_rdwr) catch {
        // It died before it made the journal.
        try testing.expectEqual(@as(usize, 0), crash_writes);
        return;
    };
    defer close(fd);
    var content: [16]u8 = undefined;
    const got = try ok(sys(.pread64, fd, @intFromPtr(&content), content.len, 0));
    try testing.expectEqual(crash_writes, got);
}

fn processCrashesAtDrawn(env: *Env) !void {
    try processCrashesAt(env, null, null);
}

/// Its operations: open "shared", open "journal", then a write each: the
/// fourth (after three) is the second write, so one came back. The lock
/// is no file operation.
fn processCrashesAtThird(env: *Env) !void {
    try processCrashesAt(env, 3, 1);
}

/// Truncates "trunc" for ever (a handle the call opens for itself, with
/// no number, across the operation it crashes at).
fn processTruncates() void {
    const fd = open("trunc", o_creat | o_rdwr) catch return;
    close(fd);
    while (true) _ = sys(.truncate, @intFromPtr("trunc"), 0, 0, 0);
}

/// Found by review: a process crashed inside `truncate` left the handle
/// the call had opened open for the rest of the run (a leak).
fn processCrashesInTruncate(env: *Env) !void {
    const p = try env.spawnProcess(0, processTruncates, .{});
    env.crashAt(.{ .process = p, .after_file_ops = 4 });
    sleepsMs(5);
    try testing.expect(!env.crashArmed());
    try testing.expect(!env.processAlive(p));
}

test "system-call mode: crashAt .process kills one process at one of its own file operations, and the node runs on" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processCrashesAtDrawn, .{ .iterations = 20, .mode = .syscalls });
    try tardis.check(gpa, processCrashesAtThird, .{ .iterations = 5, .mode = .syscalls });
    try tardis.check(gpa, processCrashesInTruncate, .{ .iterations = 5, .mode = .syscalls });
}

// --- system-call mode on several workers and under guided exploration (revision 165) -----

/// A bug that needs a crash between a write and its sync, and a size the
/// run chooses: found on some seeds.
fn loseUnsynced(env: *Env) !void {
    const n = 1 + (try env.fuzz(u8)) % 64;
    const f = try open("w", o_creat | o_rdwr);
    var block: [64]u8 = @splat('w');
    try writeAll(f, block[0..n]);
    if (n > 32) try fsync(f);
    close(f);
    const root = try open(".", o_rdonly | o_directory);
    try fsync(root);
    close(root);
    try env.crashAndReboot(.power_loss);
    var back: [64]u8 = undefined;
    const got = env.dir.readFile(env.io, "w", &back) catch &.{};
    try env.always("what was written is there", got.len == n);
}

test "system-call mode: on several workers, the lowest failing iteration and its shrink match one thread" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var one: tardis.ShrinkReport = .{};
    var many: tardis.ShrinkReport = .{};
    const base: tardis.Options = .{ .iterations = 200, .mode = .syscalls, .report = false, .personas = &.{.linux_ext4} };
    var o1 = base;
    o1.shrink_report = &one;
    var o4 = base;
    o4.shrink_report = &many;
    o4.workers = 4;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, loseUnsynced, o1));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, loseUnsynced, o4));
    try testing.expectEqualStrings(one.token(), many.token());
}

test "system-call mode: a TCP echo, a pipe and a thread pass on several workers" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, tcpEcho, .{ .iterations = 40, .mode = .syscalls, .workers = 4 });
    try tardis.check(gpa, selectsDescriptors, .{ .iterations = 20, .mode = .syscalls, .workers = 3 });
    if (tardis.syscallThreadsAvailable()) try tardis.check(gpa, locksPi, .{ .iterations = 20, .mode = .syscalls, .workers = 3 });
}

fn addsOne(n: *u32) void {
    sleepsMs(1);
    n.* += 1;
}

fn startsThreads(env: *Env) !void {
    _ = env;
    var n: u32 = 0;
    for (0..3) |_| {
        var two: [2]std.Thread = undefined;
        for (&two) |*t| t.* = try std.Thread.spawn(.{}, addsOne, .{&n});
        for (two) |t| t.join();
    }
    try testing.expectEqual(@as(u32, 6), n);
}

test "system-call mode: a body that starts threads passes on several workers, with a C library too" {
    // With libc (`-Dlibc`) the workers' simulators shared its list of
    // threads and the list's lock: `NonDeterministic` each time.
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, startsThreads, .{ .iterations = 200, .mode = .syscalls, .workers = 4 });
    try tardis.check(gpa, startsThreads, .{ .iterations = 200, .mode = .syscalls, .workers = 4, .explore = .guided });
}

/// Crashes, each of which rebuilds the file system's state with the
/// simulator's allocator, on the code under test's fiber.
fn crashesOften(env: *Env) !void {
    var block: [256]u8 = @splat('c');
    for (0..8) |i| {
        const f = try open("c", o_creat | o_rdwr);
        try writeAll(f, block[0 .. 16 + 16 * i]);
        try fsync(f);
        close(f);
        try env.crashAndReboot(.power_loss);
    }
}

test "system-call mode: crashes on four workers at once pass, and do not hang" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // The testing allocator takes `std.debug`'s lock at every allocation
    // and free. Trapped, its futex calls were emulated in one worker's
    // simulation, and a waiter on another worker hung (revision 169): a
    // regression shows as a hang, which the run's timeout catches.
    try tardis.check(gpa, crashesOften, .{ .iterations = 100, .mode = .syscalls, .workers = 4 });
}

/// Guided exploration on a body whose system calls go further as its input
/// opens a four-digit lock, a 1-in-16 choice at each step (one run in
/// 65,536 at random): each step reached is a coverage point, and the
/// corpus keeps the runs that reach further (found by review: a one-byte
/// input, random seeds find as soon).
fn branchesOnInput(env: *Env) !void {
    const code = [_]u8{ 7, 2, 13, 5 };
    const f = try open("g", o_creat | o_rdwr);
    defer close(f);
    var depth: u64 = 0;
    for (code) |digit| {
        const d = (try env.fuzz(u8)) % 16;
        if (d != digit) break;
        depth += 1;
        env.cover("depth", depth);
    }
    // What it reached, by system call (the steps draw nothing else, or
    // the faults' decisions would outnumber the digits').
    try writeAll(f, &.{@intCast(depth)});
    try env.always("the lock stays shut", depth < code.len);
}

test "system-call mode: guided exploration finds what random seeds do not, and alike on two workers and on four" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var report: tardis.ExploreReport = .{};
    var two: tardis.ShrinkReport = .{};
    var four: tardis.ShrinkReport = .{};
    const base: tardis.Options = .{ .iterations = 6000, .mode = .syscalls, .explore = .guided, .report = false };
    var o1 = base;
    o1.explore_report = &report;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, branchesOnInput, o1));
    try testing.expect(report.corpus > 0);
    // The same budget of random seeds: not found.
    var random = base;
    random.explore = .random;
    try tardis.check(gpa, branchesOnInput, random);
    var o2 = base;
    o2.workers = 2;
    o2.shrink_report = &two;
    var o4 = base;
    o4.workers = 4;
    o4.shrink_report = &four;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, branchesOnInput, o2));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, branchesOnInput, o4));
    try testing.expectEqualStrings(two.token(), four.token());
}

// --- IP_PKTINFO on IPv4 datagram sockets (revision 167) -----------------------------

const Pktinfo = extern struct { len: usize, level: i32, kind: i32, ifindex: i32, spec_dst: [4]u8, addr: [4]u8, pad: [4]u8 };

fn sendsFromNodeOne() void {
    const u = ok(sys(.socket, 2, 2, 0, 0)) catch return;
    defer close(u);
    const to = sockaddr(.{ 10, 0, 0, 1 }, 9800);
    _ = sys6(.sendto, u, @intFromPtr("far"), 3, 0, @intFromPtr(&to), @sizeOf(SockaddrIn));
}

fn receivePktinfo(fd: usize, info: *Pktinfo, room: usize, wants_name: bool) !struct { n: usize, flags: u32, controllen: usize, from: SockaddrIn } {
    var buf: [16]u8 = undefined;
    var from: SockaddrIn = undefined;
    const into = [_]Iovec2{vec(&buf)};
    var msg: Msghdr = .{ .iov = @intFromPtr(&into), .iovlen = 1, .control = @intFromPtr(info), .controllen = room };
    if (wants_name) {
        msg.name = @intFromPtr(&from);
        msg.namelen = @sizeOf(SockaddrIn);
    }
    const n = try ok(sys(.recvmsg, fd, @intFromPtr(&msg), 0, 0));
    return .{ .n = n, .flags = msg.flags, .controllen = msg.controllen, .from = from };
}

fn receivesPktinfo(env: *Env) !void {
    const u = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(u);
    const here = sockaddr(.{ 0, 0, 0, 0 }, 9800);
    _ = try ok(sys(.bind, u, @intFromPtr(&here), @sizeOf(SockaddrIn), 0));
    const one: i32 = 1;
    _ = try ok(sys6(.setsockopt, u, 0, 8, @intFromPtr(&one), 4, 0)); // IP_PKTINFO
    var value: i32 = -1;
    var value_len: u32 = 4;
    _ = try ok(sys6(.getsockopt, u, 0, 8, @intFromPtr(&value), @intFromPtr(&value_len), 0));
    try testing.expectEqual(@as(i32, 1), value);
    // Over loopback: interface 1, 127.0.0.1; the sender still named.
    const c = try ok(sys(.socket, 2, 2, 0, 0));
    defer close(c);
    const to = sockaddr(.{ 127, 0, 0, 1 }, 9800);
    _ = try ok(sys6(.sendto, c, @intFromPtr("near"), 4, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    var info: Pktinfo = undefined;
    var r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), true);
    try testing.expectEqual(@as(usize, 4), r.n);
    try testing.expectEqual(@as(usize, 32), r.controllen);
    try testing.expectEqual(@as(usize, 28), info.len);
    try testing.expectEqual(@as(i32, 0), info.level);
    try testing.expectEqual(@as(i32, 8), info.kind);
    try testing.expectEqual(@as(i32, 1), info.ifindex);
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, info.addr);
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, info.spec_dst);
    try testing.expectEqual([4]u8{ 127, 0, 0, 1 }, r.from.addr);
    // From another node, to this node's address: interface 2, that address;
    // with no name asked for.
    try env.spawnOn(1, sendsFromNodeOne, .{});
    sleepsMs(50);
    r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), false);
    try testing.expectEqual(@as(usize, 3), r.n);
    try testing.expectEqual(@as(i32, 2), info.ifindex);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, info.addr);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, info.spec_dst);
    // From this node to its own address: over loopback, but it is the
    // address's own interface that is named (measured, revision 214).
    const self_to = sockaddr(.{ 10, 0, 0, 1 }, 9800);
    _ = try ok(sys6(.sendto, c, @intFromPtr("self"), 4, 0, @intFromPtr(&self_to), @sizeOf(SockaddrIn)));
    r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), true);
    try testing.expectEqual(@as(i32, 2), info.ifindex);
    try testing.expectEqual([4]u8{ 10, 0, 0, 1 }, info.addr);
    // Room for the header and part of it: cut there, as `put_cmsg` cuts
    // (found by review).
    _ = try ok(sys6(.sendto, c, @intFromPtr("cut"), 3, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    info = std.mem.zeroes(Pktinfo);
    r = try receivePktinfo(u, &info, 20, true);
    try testing.expectEqual(@as(usize, 3), r.n);
    try testing.expectEqual(@as(u32, 0x8), r.flags & 0x8);
    try testing.expectEqual(@as(usize, 20), r.controllen);
    try testing.expectEqual(@as(usize, 20), info.len);
    try testing.expectEqual(@as(i32, 1), info.ifindex);
    // No room: the datagram, and `MSG_CTRUNC`.
    _ = try ok(sys6(.sendto, c, @intFromPtr("tight"), 5, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    r = try receivePktinfo(u, &info, 0, true);
    try testing.expectEqual(@as(usize, 5), r.n);
    try testing.expectEqual(@as(u32, 0x8), r.flags & 0x8);
    try testing.expectEqual(@as(usize, 0), r.controllen);
    // A one-byte buffer gets one byte (found by review).
    var byte: [4]u8 = .{ 9, 9, 9, 9 };
    var byte_len: u32 = 1;
    _ = try ok(sys6(.getsockopt, u, 0, 8, @intFromPtr(&byte), @intFromPtr(&byte_len), 0));
    try testing.expectEqual(@as(u32, 1), byte_len);
    try testing.expectEqual([4]u8{ 1, 9, 9, 9 }, byte);
    // Off again, by a length of 0, as Linux reads it (found by review):
    // nothing ancillary.
    _ = try ok(sys6(.setsockopt, u, 0, 8, 0, 0, 0));
    _ = try ok(sys6(.sendto, c, @intFromPtr("off"), 3, 0, @intFromPtr(&to), @sizeOf(SockaddrIn)));
    r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), true);
    try testing.expectEqual(@as(usize, 0), r.controllen);
    // `sendmsg` with the source the model uses anyway: the wildcard, and
    // the loopback address toward loopback.
    for ([_][4]u8{ .{ 0, 0, 0, 0 }, .{ 127, 0, 0, 1 } }) |source| {
        var src: Pktinfo = .{ .len = 28, .level = 0, .kind = 8, .ifindex = 0, .spec_dst = source, .addr = @splat(0), .pad = @splat(0) };
        const out = [_]Iovec2{vec("src")};
        const msg: Msghdr = .{ .name = @intFromPtr(&to), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&src), .controllen = 32 };
        try testing.expectEqual(@as(isize, 3), sys(.sendmsg, c, @intFromPtr(&msg), 0, 0));
        r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), true);
        try testing.expectEqual(@as(usize, 3), r.n);
    }
    // Another level is passed over; `SCM_RIGHTS` on an IPv4 socket is
    // `EINVAL`, as Linux's `ip_cmsg_send` (found by review).
    var other: Pktinfo = .{ .len = 28, .level = 41, .kind = 8, .ifindex = 0, .spec_dst = @splat(0), .addr = @splat(0), .pad = @splat(0) };
    const out = [_]Iovec2{vec("lvl")};
    var msg: Msghdr = .{ .name = @intFromPtr(&to), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&other), .controllen = 32 };
    try testing.expectEqual(@as(isize, 3), sys(.sendmsg, c, @intFromPtr(&msg), 0, 0));
    r = try receivePktinfo(u, &info, @sizeOf(Pktinfo), true);
    other = .{ .len = 20, .level = 1, .kind = 1, .ifindex = @intCast(c), .spec_dst = @splat(0), .addr = @splat(0), .pad = @splat(0) };
    try testing.expectEqual(errOf(.INVAL), sys(.sendmsg, c, @intFromPtr(&msg), 0, 0));
    // With no destination, that is said first.
    msg.name = 0;
    msg.namelen = 0;
    try testing.expectEqual(errOf(.DESTADDRREQ), sys(.sendmsg, c, @intFromPtr(&msg), 0, 0));
}

test "system-call mode: IP_PKTINFO says where a datagram was sent, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, receivesPktinfo, .{ .iterations = 10, .mode = .syscalls, .nodes = 2 });
}

fn sendsFromOtherSource(env: *Env) !void {
    _ = env;
    const c = try ok(sys(.socket, 2, 2, 0, 0));
    const to = sockaddr(.{ 127, 0, 0, 1 }, 9801);
    var src: Pktinfo = .{ .len = 28, .level = 0, .kind = 8, .ifindex = 0, .spec_dst = .{ 10, 9, 9, 9 }, .addr = @splat(0), .pad = @splat(0) };
    const out = [_]Iovec2{vec("x")};
    const msg: Msghdr = .{ .name = @intFromPtr(&to), .namelen = @sizeOf(SockaddrIn), .iov = @intFromPtr(&out), .iovlen = 1, .control = @intFromPtr(&src), .controllen = 32 };
    _ = sys(.sendmsg, c, @intFromPtr(&msg), 0, 0);
    close(c);
}

test "system-call mode: a datagram sent from a source address the model does not give is a stray call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try testing.expectError(error.StraySyscall, tardis.check(gpa, sendsFromOtherSource, .{ .iterations = 1, .mode = .syscalls, .report = false, .shrink = false }));
}

// --- FICLONE, and two devices (revision 187) -------------------------------------

const ficlone: usize = 0x40049409;

fn ficloneCalls(env: *Env) !void {
    try env.mountDevice("mnt", .{});
    const src = try open("src", o_creat | o_rdwr);
    defer close(src);
    try writeAll(src, "cloned bytes");
    const dst = try open("dst", o_creat | o_rdwr);
    defer close(dst);

    if (env.persona.reflinks()) {
        _ = try ok(sys(.ioctl, dst, ficlone, src, 0));
        var buf: [12]u8 = undefined;
        try preadAll(dst, &buf, 0);
        try testing.expectEqualStrings("cloned bytes", &buf);
        // The clone is its own file from there on.
        try testing.expectEqual(@as(isize, 1), sys(.pwrite64, dst, @intFromPtr("C"), 1, 0));
        try preadAll(src, &buf, 0);
        try testing.expectEqualStrings("cloned bytes", &buf);
    } else {
        try testing.expectEqual(errOf(.OPNOTSUPP), sys(.ioctl, dst, ficlone, src, 0));
    }

    // The access modes are checked first, as the kernel does.
    const ro = try open("src", o_rdonly);
    defer close(ro);
    const wo = try open("dst", o_wronly);
    defer close(wo);
    try testing.expectEqual(errOf(.BADF), sys(.ioctl, ro, ficlone, src, 0));
    try testing.expectEqual(errOf(.BADF), sys(.ioctl, dst, ficlone, wo, 0));
    try testing.expectEqual(errOf(.BADF), sys(.ioctl, dst, ficlone, 1 << 20, 0));

    // Across the mount: EXDEV, for a clone, a link and a rename, and the
    // two sides have different device numbers.
    const far = try open("mnt/far", o_creat | o_rdwr);
    defer close(far);
    try testing.expectEqual(errOf(.XDEV), sys(.ioctl, far, ficlone, src, 0));
    try testing.expectEqual(errOf(.XDEV), sys(.ioctl, dst, ficlone, far, 0));
    try testing.expectEqual(errOf(.XDEV), sys6(.linkat, at_cwd, @intFromPtr("src"), at_cwd, @intFromPtr("mnt/link"), 0, 0));
    try testing.expectEqual(errOf(.XDEV), sys(.renameat, cwd, @intFromPtr("src"), cwd, @intFromPtr("mnt/src")));
    try testing.expectEqual(errOf(.BUSY), sys(.renameat, cwd, @intFromPtr("mnt"), cwd, @intFromPtr("mnt2")));
    var here: linux.Statx = undefined;
    var there: linux.Statx = undefined;
    _ = try ok(sys6(.statx, src, @intFromPtr(""), 0x1000, 0x7ff, @intFromPtr(&here), 0));
    _ = try ok(sys6(.statx, far, @intFromPtr(""), 0x1000, 0x7ff, @intFromPtr(&there), 0));
    try testing.expect(here.dev_major != there.dev_major or here.dev_minor != there.dev_minor);

    // A rule fails a clone, by the path the destination was opened by.
    // (A rule with a path reaches the files opened after it.)
    env.calls().fail(.clone, .{ .path = "dst" }, error.NoSpaceLeft, .{ .times = 1 });
    const again = try open("dst", o_rdwr);
    defer close(again);
    try testing.expectEqual(errOf(.NOSPC), sys(.ioctl, again, ficlone, src, 0));
    env.calls().fail(.hard_link, .{ .path = "again" }, error.OperationUnsupported, .{ .times = 1 });
    try testing.expectEqual(errOf(.OPNOTSUPP), sys6(.linkat, at_cwd, @intFromPtr("src"), at_cwd, @intFromPtr("again"), 0, 0));
    // A duplicate names the same file, as a source too.
    const copy = try ok(sys(.dup, src, 0, 0, 0));
    defer close(copy);
    const expected: isize = if (env.persona.reflinks()) 0 else errOf(.OPNOTSUPP);
    try testing.expectEqual(expected, sys(.ioctl, again, ficlone, copy, 0));
    // A file onto itself, where the filesystem can clone: EINVAL.
    if (env.persona.reflinks()) try testing.expectEqual(errOf(.INVAL), sys(.ioctl, src, ficlone, src, 0));
}

test "system-call mode: ioctl(FICLONE) clones where the filesystem can, and a mount is EXDEV for clone, link and rename" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, ficloneCalls, .{ .iterations = 10, .mode = .syscalls, .personas = &.{ .linux_ext4, .linux_xfs }, .faults = .{ .io_error_ppm = 0 } });
}

// --- Resource limits (revision 189) ----------------------------------------------

fn resourceCalls(env: *Env) !void {
    const a = try open("a", o_creat | o_rdwr);
    defer close(a);
    try writeAll(a, "x");
    // (`symlinkat` is not one of the calls the mode answers.)
    try env.dir.symLink(env.io, "a", "l1", .{});
    try env.dir.symLink(env.io, "l1", "l2", .{});

    // ELOOP: a path through more links than the limit.
    env.setResourceLimits(.{ .symlink_hops = 1 });
    try testing.expectEqual(errOf(.LOOP), openAt(cwd, "l2", o_rdonly));
    const through = try open("l1", o_rdonly);
    close(through);

    // EMFILE: `a` is open, and no more may be. A create that is refused
    // makes no file.
    env.setResourceLimits(.{ .open_files = 1 });
    try testing.expectEqual(errOf(.MFILE), openAt(cwd, "a", o_rdonly));
    try testing.expectEqual(errOf(.MFILE), openAt(cwd, "new", o_creat | o_rdwr));
    env.setResourceLimits(.{});
    try testing.expectEqual(errOf(.NOENT), openAt(cwd, "new", o_rdonly));

    // ENOSPC: the disk holds three pages, which `a` and the two links'
    // targets have; then no more files.
    env.setResourceLimits(.{ .disk_pages = 3 });
    try testing.expectEqual(@as(isize, 1), sys(.pwrite64, a, @intFromPtr("y"), 1, 1));
    try testing.expectEqual(errOf(.NOSPC), sys(.pwrite64, a, @intFromPtr("z"), 1, 4096));
    env.setResourceLimits(.{ .files = 4 });
    try testing.expectEqual(errOf(.NOSPC), sys(.mkdirat, cwd, @intFromPtr("d"), 0o755, 0));
    try testing.expectEqual(errOf(.NOSPC), openAt(cwd, "new", o_creat | o_rdwr));
    env.setResourceLimits(.{});
    try testing.expectEqual(@as(isize, 0), sys(.mkdirat, cwd, @intFromPtr("d"), 0o755, 0));
}

test "system-call mode: resource limits answer ENOSPC, EMFILE and ELOOP" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, resourceCalls, .{ .iterations = 10, .mode = .syscalls, .faults = .{ .io_error_ppm = 0 } });
}

// Revision 191: every descriptor counts from the call that makes it.
fn descriptorCalls(env: *Env) !void {
    env.setResourceLimits(.{ .open_files = 2 });
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    // Two are open: nothing of any kind may be made, and nothing is left
    // half made.
    var fds: [2]i32 = undefined;
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 2, 1, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 2, 2, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 1, 1, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.socketpair, 1, 1, 0, @intFromPtr(&fds)));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.timerfd_create, 1, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.epoll_create1, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), openAt(cwd, "f", o_creat | o_rdwr));
    // A socket that has its descriptor is not one more when it is bound,
    // listens or connects. A duplicate is (revision 192).
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7100);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.dup, client, 0, 0, 0));
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    // The connection waits, nobody's: an `accept` at the limit leaves it
    // there, and takes it once there is room.
    try testing.expectEqual(errOf(.MFILE), sys(.accept, listener, 0, 0, 0));
    env.setResourceLimits(.{ .open_files = 3 });
    const conn = try ok(sys(.accept, listener, 0, 0, 0));
    // At the limit with nothing queued, a non-blocking accept is refused
    // for the limit first, as Linux's is.
    try testing.expectEqual(errOf(.MFILE), sys6(.accept4, listener, 0, 0, 0o4000, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 2, 2, 0, 0));
    // A datagram socket bound by its first send is still one.
    close(conn);
    const dgram = try ok(sys(.socket, 2, 2, 0, 0));
    _ = try ok(sys6(.sendto, dgram, @intFromPtr("x"), 1, 0, @intFromPtr(&at), @sizeOf(SockaddrIn)));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    close(dgram);
    // One free: a pipe needs two, and its first end is given back.
    try testing.expectEqual(errOf(.MFILE), sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    const event = try ok(sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.timerfd_create, 1, 0, 0, 0));
    close(event);
    close(client);
    close(listener);
    // A pipe's two ends and a duplicate: three numbers.
    _ = try ok(sys(.pipe2, @intFromPtr(&fds), 0, 0, 0));
    const again = try ok(sys(.dup, @intCast(fds[0]), 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.fcntl, @intCast(fds[1]), 0, 0, 0));
    // `dup2` over an open number is never refused for the limit.
    try testing.expectEqual(@as(isize, @intCast(again)), sys(.dup2, @intCast(fds[1]), again, 0, 0));
    // The read end's last number closes: one is free.
    close(@intCast(fds[0]));
    const timer = try ok(sys(.timerfd_create, 1, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    close(timer);
    // The write end is one until its last number closes.
    close(@intCast(fds[1]));
    const one = try ok(sys(.eventfd2, 0, 0, 0, 0));
    const two = try ok(sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    close(one);
    close(two);
    close(again);
    // All closed: three may be made again.
    env.setResourceLimits(.{ .open_files = 3 });
    const a = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    _ = try ok(sys(.socketpair, 1, 1, 0, @intFromPtr(&fds)));
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 1, 1, 0, 0));
    close(a);
    close(@intCast(fds[0]));
    close(@intCast(fds[1]));
    env.setResourceLimits(.{});
}

test "system-call mode: sockets, pipes, event, timer and epoll descriptors count against open_files from the call that makes them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, descriptorCalls, .{ .iterations = 10, .mode = .syscalls, .faults = .{ .io_error_ppm = 0 } });
}

// Revision 192: every number is one more, as Linux counts them.
fn duplicateCalls(env: *Env) !void {
    const file = try ok(openAt(cwd, "f", o_creat | o_rdwr));
    const sock = try ok(sys(.socket, 2, 1, 0, 0));
    const pair = try socketPair(0);
    env.setResourceLimits(.{ .open_files = 6 });
    const f2 = try ok(sys(.dup, file, 0, 0, 0));
    const s2 = try ok(sys(.fcntl, sock, 1030, 0, 0)); // F_DUPFD_CLOEXEC
    // Six numbers: a duplicate of any kind is refused.
    try testing.expectEqual(errOf(.MFILE), sys(.dup, file, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.fcntl, file, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.dup, sock, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.dup, pair[0], 0, 0, 0));
    // `dup2` over an open number is not: `s2` names the file now. To a
    // free one it is `EBADF`, as Linux's past its limit.
    try testing.expectEqual(@as(isize, @intCast(s2)), sys(.dup2, file, s2, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.dup2, file, 500, 0, 0));
    try testing.expectEqual(errOf(.BADF), sys(.dup3, file, 500, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    // The file's own number closes: its duplicates keep it, one each.
    close(file);
    const e = try ok(sys(.eventfd2, 0, 0, 0, 0));
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    close(e);
    close(f2);
    close(s2);
    // Three open. A descriptor on its way in a message has no number and
    // is not counted; received, it is one more.
    env.setResourceLimits(.{ .open_files = 4 });
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "x", &.{@intCast(sock)}));
    const held = try ok(sys(.eventfd2, 0, 0, 0, 0));
    // At the limit the received descriptor is closed, `MSG_CTRUNC`.
    var r = recvFds(pair[1], 24);
    try testing.expectEqual(@as(isize, 1), r.n);
    try testing.expect(r.flags & 8 != 0);
    try testing.expectEqual(@as(usize, 0), r.controllen);
    close(held);
    try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "y", &.{@intCast(sock)}));
    r = recvFds(pair[1], 24);
    try testing.expectEqual(@as(isize, 1), r.n);
    try testing.expect(r.flags & 8 == 0);
    const got: usize = @intCast(r.control.fds[0]);
    try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
    close(got);
    const last = try ok(sys(.eventfd2, 0, 0, 0, 0));
    close(last);
    close(sock);
    // Revision 195: a message on its way is all that keeps a file, a
    // socket and a pipe end: none is anyone's open file, and three may be
    // opened in their place. The pair is two.
    env.setResourceLimits(.{ .open_files = 5 });
    var ends: [2]i32 = undefined;
    for (0..2) |round| {
        const f = try ok(openAt(cwd, "f", o_rdwr));
        const u = try ok(sys(.socket, 2, 2, 0, 0));
        const e3 = try ok(sys(.eventfd2, 7, 0, 0, 0));
        try testing.expectEqual(@as(isize, 1), sendFds(pair[0], "z", &.{ @intCast(f), @intCast(u), @intCast(e3) }));
        try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
        close(f);
        close(u);
        close(e3);
        _ = try ok(sys(.pipe2, @intFromPtr(&ends), 0, 0, 0));
        const more = try ok(sys(.eventfd2, 0, 0, 0, 0));
        try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
        close(more);
        if (round == 0) {
            // Room for one of the three: the others are closed.
            r = recvFds(pair[1], 32);
            try testing.expect(r.flags & 8 != 0);
            try testing.expectEqual(@as(usize, 20), r.control.len);
            close(@intCast(r.control.fds[0]));
            close(@intCast(ends[0]));
            close(@intCast(ends[1]));
        } else {
            // Room for all three, received at the limit exactly.
            close(@intCast(ends[0]));
            close(@intCast(ends[1]));
            r = recvFds(pair[1], 32);
            try testing.expect(r.flags & 8 == 0);
            try testing.expectEqual(@as(usize, 28), r.control.len);
            try testing.expectEqual(errOf(.MFILE), sys(.eventfd2, 0, 0, 0, 0));
            for (r.control.fds[0..3]) |fd| close(@intCast(fd));
        }
    }
    close(pair[0]);
    close(pair[1]);
    env.setResourceLimits(.{});
}

test "system-call mode: every number of a descriptor counts against open_files, as Linux's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, duplicateCalls, .{ .iterations = 10, .mode = .syscalls, .faults = .{ .io_error_ppm = 0 } });
}

// A connect that waits while another task opens the last descriptor still
// completes: its socket was counted at `socket`.
fn opensLast(env: *Env, out: *isize) void {
    _ = env;
    out.* = sys(.eventfd2, 0, 0, 0, 0);
}

fn descriptorWaits(env: *Env) !void {
    const listener = try ok(sys(.socket, 2, 1, 0, 0));
    const at = sockaddr(.{ 127, 0, 0, 1 }, 7101);
    _ = try ok(sys(.bind, listener, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    _ = try ok(sys(.listen, listener, 8, 0, 0));
    const client = try ok(sys(.socket, 2, 1, 0, 0));
    env.setResourceLimits(.{ .open_files = 3 });
    var event: isize = 0;
    var other = try env.io.concurrent(opensLast, .{ env, &event });
    _ = try ok(sys(.connect, client, @intFromPtr(&at), @sizeOf(SockaddrIn), 0));
    other.await(env.io);
    // Three open, whichever came first; a fourth is refused.
    _ = try ok(event);
    try testing.expectEqual(errOf(.MFILE), sys(.socket, 2, 1, 0, 0));
    close(@intCast(event));
    close(client);
    close(listener);
    env.setResourceLimits(.{});
}

test "system-call mode: a connect is never refused for the limit of open files, whatever the node opens while it waits" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, descriptorWaits, .{ .iterations = 50, .mode = .syscalls, .faults = .{ .io_error_ppm = 0 } });
}
