//! What the review of `io_uring` in system-call mode found (revision 221):
//! rings that close, threads that end, nodes beside each other, and
//! requests past what is usual.

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const tardis = @import("../root.zig");
const Env = tardis.Env;
const IoUring = linux.IoUring;

const supported = @import("builtin").os.tag == .linux and @import("builtin").cpu.arch == .x86_64;

fn runs(comptime program: fn (*Env) anyerror!void, iterations: u32) !void {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, program, .{ .iterations = iterations, .mode = .syscalls, .determinism_check_every = 3, .faults = .{ .short_io_ppm = 0 } });
}

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) !usize {
    const rc: isize = @bitCast(linux.syscall6(number, a, b, c, d, 0, 0));
    return if (rc < 0) error.CallFailed else @intCast(rc);
}

fn pairOf() ![2]i32 {
    var pair: [2]i32 = undefined;
    _ = try sys(.socketpair, linux.AF.UNIX, linux.SOCK.STREAM, 0, @intFromPtr(&pair));
    return pair;
}

fn closeAll(fds: []const i32) void {
    for (fds) |fd| _ = linux.close(fd);
}

fn fileOf(path: [*:0]const u8) !i32 {
    return @intCast(try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), @intFromPtr(path), 0o102, 0o600));
}

fn pause(env: *Env, us: i64) void {
    env.io.sleep(.fromMicroseconds(us), .awake) catch {};
}

fn errOf(e: linux.E) i32 {
    return -@as(i32, @backingInt(e));
}

const Shared = struct {
    ring: IoUring,
    one: [2]i32,
    two: [2]i32,
    byte: [1]u8 = undefined,
    ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms },

    fn submits(s: *Shared) void {
        _ = s.ring.recv(1, s.one[0], .{ .buffer = &s.byte }, 0) catch unreachable;
        _ = s.ring.timeout(2, &s.ts, 0, 0) catch unreachable;
        _ = s.ring.poll_add(3, s.two[0], linux.POLL.IN) catch unreachable;
        _ = s.ring.submit() catch unreachable;
        // Begun before the thread ends.
        const ms: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        _ = linux.nanosleep(&ms, null);
    }
};

test "system-call mode: a thread's timeouts outlive it, its other requests end as cancelled when their time comes" {
    if (@import("builtin").link_libc) return error.SkipZigTest;
    try runs(struct {
        fn f(env: *Env) !void {
            var s: Shared = .{ .ring = try .init(8, 0), .one = try pairOf(), .two = try pairOf() };
            defer s.ring.deinit();
            defer closeAll(&(s.one ++ s.two));
            const t = try std.Thread.spawn(.{}, Shared.submits, .{&s});
            t.join();
            pause(env, 5_000);
            try testing.expectEqual(0, s.ring.cq_ready());
            const timer = try s.ring.copy_cqe();
            try testing.expectEqual(2, timer.user_data);
            try testing.expectEqual(errOf(.TIME), timer.res);
            _ = linux.write(s.one[1], "x", 1);
            _ = linux.write(s.two[1], "x", 1);
            for (0..2) |_| try testing.expectEqual(errOf(.CANCELED), (try s.ring.copy_cqe()).res);
        }
    }.f, 30);
}

fn accepts(env: *Env) !void {
    const fd: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0, 0));
    defer _ = linux.close(fd);
    var address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 4000), .addr = 0 };
    _ = try sys(.bind, @intCast(fd), @intFromPtr(&address), @sizeOf(linux.sockaddr.in), 0);
    _ = try sys(.listen, @intCast(fd), 8, 0, 0);
    const got = linux.accept4(fd, null, null, 0);
    _ = got;
    pause(env, 1_000_000);
}

test "system-call mode: a connection is made beside a request that waits, with nothing else to wake the ring" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, struct {
        fn f(env: *Env) !void {
            try env.spawnOn(1, accepts, .{env});
            pause(env, 1000);
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer closeAll(&pair);
            var byte: [1]u8 = undefined;
            _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
            const fd: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0, 0));
            defer _ = linux.close(fd);
            var address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 4000), .addr = @bitCast(env.address(1, 4000).ip4.bytes) };
            _ = try ring.connect(2, fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
            const begun = env.nowNs();
            _ = try ring.submit();
            const cqe = try ring.copy_cqe();
            try testing.expectEqual(2, cqe.user_data);
            try testing.expectEqual(0, cqe.res);
            try testing.expect(env.nowNs() - begun < 100 * std.time.ns_per_ms);
        }
    }.f, .{ .iterations = 50, .mode = .syscalls, .nodes = 2, .faults = .{ .short_io_ppm = 0 } });
}

test "system-call mode: a ring that closes with a request at work leaves nothing for the next ring, or the next run" {
    try runs(struct {
        fn f(env: *Env) !void {
            const pair = try pairOf();
            defer closeAll(&pair);
            const fd = try fileOf("/f");
            defer _ = linux.close(fd);
            var byte: [1]u8 = undefined;
            {
                var ring = try IoUring.init(8, 0);
                defer ring.deinit();
                _ = try ring.write(1, fd, "abc", 0);
                _ = try ring.submit();
                pause(env, 1);
            }
            {
                var ring = try IoUring.init(8, 0);
                defer ring.deinit();
                _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
                _ = try ring.submit();
                pause(env, 300);
                _ = linux.write(pair[1], "x", 1);
                try testing.expectEqual(1, (try ring.copy_cqe()).res);
            }
            // The run ends right after this one closes.
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
            _ = try ring.nop(2);
            _ = try ring.submit();
            try testing.expectEqual(2, (try ring.copy_cqe()).user_data);
        }
    }.f, 300);
}

test "system-call mode: a file a closed ring was opening is not in the next ring's table" {
    try runs(struct {
        fn f(env: *Env) !void {
            const fd = try fileOf("/f");
            _ = linux.write(fd, "secret", 6);
            _ = linux.close(fd);
            {
                var ring = try IoUring.init(8, 0);
                defer ring.deinit();
                try ring.register_files_sparse(4);
                _ = try ring.openat_direct(1, linux.AT.FDCWD, "/f", .{}, 0, 0);
                _ = try ring.submit();
            }
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            try ring.register_files_sparse(4);
            pause(env, 500);
            var got: [6]u8 = undefined;
            (try ring.read(2, 0, .{ .buffer = &got }, 0)).flags |= linux.IOSQE_FIXED_FILE;
            _ = try ring.submit();
            try testing.expectEqual(errOf(.BADF), (try ring.copy_cqe()).res);
        }
    }.f, 300);
}

fn nopsOn(env: *Env) !void {
    var ring = try IoUring.init(8, 0);
    defer ring.deinit();
    for (0..2000) |i| {
        _ = try ring.nop(i);
        _ = try ring.submit();
        _ = try ring.copy_cqe();
        if (i % 50 == 0) pause(env, 5);
    }
}

fn keepsItsOwn(env: *Env, result: *std.atomic.Value(u32)) !void {
    for (0..20) |_| {
        var events: [3]i32 = undefined;
        for (&events) |*e| e.* = @intCast(try sys(.eventfd2, 0, 0, 0, 0));
        {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            try ring.register_files(&events);
            _ = linux.close(events[1]);
        }
        pause(env, 20);
        for ([_]i32{ events[0], events[2] }) |e| {
            const one: u64 = 1;
            if (linux.write(e, @ptrCast(&one), 8) != 8) result.store(2, .seq_cst);
            _ = linux.close(e);
        }
    }
    _ = result.cmpxchgStrong(0, 1, .seq_cst, .seq_cst);
}

test "system-call mode: a node's ring closes no other node's descriptors" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, struct {
        fn f(env: *Env) !void {
            var result: std.atomic.Value(u32) = .init(0);
            try env.spawnOn(2, nopsOn, .{env});
            try env.spawnOn(1, keepsItsOwn, .{ env, &result });
            while (result.load(.seq_cst) == 0) pause(env, 50);
            try testing.expectEqual(1, result.load(.seq_cst));
        }
    }.f, .{ .iterations = 20, .mode = .syscalls, .nodes = 3 });
}

test "system-call mode: a request's 600 vectors are read as it is submitted" {
    try runs(struct {
        fn f(_: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer closeAll(&pair);
            const good: [600]u8 = @splat('g');
            const bad: [600]u8 = @splat('b');
            var vecs: [600]std.posix.iovec_const = undefined;
            for (&vecs, 0..) |*v, i| v.* = .{ .base = good[i..].ptr, .len = 1 };
            _ = try ring.writev(1, pair[0], &vecs, 0);
            _ = try ring.submit();
            for (&vecs, 0..) |*v, i| v.* = .{ .base = bad[i..].ptr, .len = 1 };
            try testing.expectEqual(600, (try ring.copy_cqe()).res);
            var got: [600]u8 = undefined;
            try testing.expectEqual(600, linux.read(pair[1], &got, 600));
            try testing.expectEqualSlices(u8, &good, &got);
        }
    }.f, 10);
}

test "system-call mode: many requests at work leave the program tasks of its own" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(256, 0);
            defer ring.deinit();
            const fd = try fileOf("/f");
            defer _ = linux.close(fd);
            for (0..200) |i| _ = try ring.write(i, fd, "x", i);
            _ = try ring.submit();
            for (0..20) |_| {
                pause(env, 2);
                var t = try env.io.concurrent(pause, .{ env, 1 });
                t.await(env.io);
            }
            for (0..200) |_| try testing.expectEqual(1, (try ring.copy_cqe()).res);
        }
    }.f, 10);
}

test "system-call mode: a timeout that repeats every 292 billion years is taken" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const ts: linux.kernel_timespec = .{ .sec = std.math.maxInt(i64), .nsec = 0 };
            _ = try ring.timeout(1, &ts, 0, 1 << 6); // IORING_TIMEOUT_MULTISHOT
            _ = try ring.submit();
            pause(env, 1000);
            try testing.expectEqual(0, ring.cq_ready());
        }
    }.f, 5);
}

const Action = extern struct { handler: usize = 0, flags: u64 = 0, restorer: usize = 0, mask: u64 = 0 };

fn restore() callconv(.naked) noreturn {
    asm volatile (
        \\ movl $15, %%eax
        \\ syscall
    );
}

var signals: u32 = 0;

fn onSignal(_: i32) callconv(.c) void {
    signals += 1;
}

test "system-call mode: a signal ends a ring's wait, with SA_RESTART too" {
    try runs(struct {
        fn f(_: *Env) !void {
            if (comptime supported) for ([_]u64{ 0, linux.SA.RESTART }) |flags| {
                signals = 0;
                const act: Action = .{ .handler = @intFromPtr(&onSignal), .flags = 0x04000000 | flags, .restorer = @intFromPtr(&restore) };
                _ = try sys(.rt_sigaction, 14, @intFromPtr(&act), 0, 8);
                var ring = try IoUring.init(8, 0);
                defer ring.deinit();
                const ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 60 * std.time.ns_per_ms };
                _ = try ring.timeout(2, &ts, 0, 0);
                _ = try ring.submit();
                const timer: [4]i64 = .{ 0, 0, 0, 20_000 };
                _ = try sys(.setitimer, 0, @intFromPtr(&timer), 0, 0);
                try testing.expectError(error.SignalInterrupt, ring.enter(0, 1, linux.IORING_ENTER_GETEVENTS));
                try testing.expectEqual(1, signals);
                try testing.expectEqual(0, ring.cq_ready());
            };
        }
    }.f, 10);
}

test "system-call mode: a run that ends as its ring closes is the same when made again" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, struct {
        fn f(_: *Env) !void {
            const pair = try pairOf();
            defer closeAll(&pair);
            var byte: [1]u8 = undefined;
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
            _ = try ring.nop(2);
            _ = try ring.submit();
            _ = try ring.copy_cqe();
        }
    }.f, .{ .iterations = 500, .mode = .syscalls, .determinism_check_every = 1 });
}

fn mapsNow() !usize {
    const fd = linux.open("/proc/self/maps", .{}, 0);
    defer _ = linux.close(@intCast(fd));
    var lines: usize = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(@intCast(fd), &buf, buf.len);
        if (n == 0 or n > buf.len) return lines;
        lines += std.mem.count(u8, buf[0..n], "\n");
    }
}

fn waitsForEver(_: *Env) !void {
    var ring = try IoUring.init(8, 0);
    _ = try ring.enter(0, 1, linux.IORING_ENTER_GETEVENTS);
}

test "system-call mode: a crash gives back what the program had mapped of its rings" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const o: tardis.Options = .{ .iterations = 10, .mode = .syscalls, .nodes = 2, .determinism_check_every = 0 };
    const body = struct {
        fn f(env: *Env) !void {
            for (0..10) |_| {
                try env.spawnOn(1, waitsForEver, .{env});
                pause(env, 10);
                env.crashNode(1, .process_crash);
            }
        }
    }.f;
    try tardis.check(testing.allocator, body, o);
    const before = try mapsNow();
    try tardis.check(testing.allocator, body, o);
    // Two for each ring otherwise: two hundred.
    try testing.expect(try mapsNow() < before + 50);
}
