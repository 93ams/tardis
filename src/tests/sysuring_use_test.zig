//! Programs over `io_uring` in system-call mode (`src/sim/sysuring.zig`),
//! through std's `IoUring`.

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const tardis = @import("../root.zig");
const Env = tardis.Env;
const IoUring = linux.IoUring;

const gpa = testing.allocator;
const supported = @import("builtin").os.tag == .linux and @import("builtin").cpu.arch == .x86_64;
/// Without short reads and the like, which these programs do not expect.
const mode: tardis.Options = .{ .iterations = 50, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 } };

fn sys(number: linux.SYS, a: usize, b: usize, c: usize) !usize {
    const rc: isize = @bitCast(linux.syscall6(number, a, b, c, 0, 0, 0));
    if (rc < 0) {
        std.debug.print("{t}: {d}\n", .{ number, rc });
        return error.CallFailed;
    }
    return @intCast(rc);
}

fn at(p: anytype) usize {
    return @intFromPtr(p);
}

/// Submits what is queued and waits for a completion.
fn nextOf(ring: *IoUring) !linux.io_uring_cqe {
    _ = try ring.submit();
    return ring.copy_cqe();
}

fn expectRes(want: i32, cqe: linux.io_uring_cqe) !void {
    if (cqe.res != want) std.debug.print("request {d}: {d}, not {d}\n", .{ cqe.user_data, cqe.res, want });
    try testing.expectEqual(want, cqe.res);
}

fn addressOf(env: *Env, node: u8, port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(env.address(node, port).ip4.bytes) };
}

// ----------------------------------------------------------------------
// A server of many connections in one task

const accepts = 1 << 32;
const receives = 2 << 32;
const sends = 3 << 32;

/// Says back what it is told, over one ring: a multishot accept, a
/// multishot receive per connection into buffers of a ring of them, and a
/// send for each. Ends after `clients` of them.
fn echoes(env: *Env, clients: u32) !void {
    var ring = try IoUring.init(64, 0);
    defer ring.deinit();
    const fd: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0));
    defer _ = linux.close(fd);
    var address: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 4000), .addr = 0 };
    _ = try sys(.bind, @intCast(fd), at(&address), @sizeOf(linux.sockaddr.in));
    _ = try sys(.listen, @intCast(fd), 16, 0);
    var group = try IoUring.BufferGroup.init(&ring, env.allocator, 1, 32, 8);
    defer group.deinit(env.allocator);
    _ = try ring.accept_multishot(accepts, fd, null, null, 0);
    var gone: u32 = 0;
    while (gone < clients) {
        const cqe = try nextOf(&ring);
        const conn: i32 = @intCast(cqe.user_data & 0xffff_ffff);
        switch (cqe.user_data & ~@as(u64, 0xffff_ffff)) {
            accepts => {
                if (cqe.res < 0) return error.AcceptFailed;
                _ = try group.recv_multishot(receives | @as(u64, @intCast(cqe.res)), cqe.res, 0);
                if (cqe.flags & linux.IORING_CQE_F_MORE == 0) _ = try ring.accept_multishot(accepts, fd, null, null, 0);
            },
            receives => {
                if (cqe.res > 0) {
                    const text = try group.get(cqe);
                    // Sent before the next receive could be, by waiting.
                    _ = try sys(.sendto, @intCast(conn), at(text.ptr), text.len);
                    try group.put(cqe);
                    if (cqe.flags & linux.IORING_CQE_F_MORE == 0) _ = try group.recv_multishot(cqe.user_data, conn, 0);
                } else if (cqe.res == -@as(i32, @backingInt(linux.E.NOBUFS))) {
                    _ = try group.recv_multishot(cqe.user_data, conn, 0);
                } else _ = try ring.close(sends, conn);
            },
            else => gone += 1,
        }
    }
}

fn talks(env: *Env, n: u8, said: *u32) !void {
    var ring = try IoUring.init(8, 0);
    defer ring.deinit();
    var address = addressOf(env, 1, 4000);
    for (0..10) |_| {
        const fd: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0));
        _ = try ring.connect(1, fd, @ptrCast(&address), @sizeOf(linux.sockaddr.in));
        if ((try nextOf(&ring)).res == 0) break if (try exchange(env, &ring, fd, n)) {
            said.* += 1;
        };
        _ = linux.close(fd);
        try env.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn exchange(env: *Env, ring: *IoUring, fd: i32, n: u8) !bool {
    _ = env;
    var out: [100]u8 = undefined;
    for (&out, 0..) |*x, i| x.* = @truncate(n *% 31 +% i);
    var in: [100]u8 = undefined;
    // Three pieces in one chain: in order, or not at all.
    (try ring.send(2, fd, out[0..10], linux.MSG.WAITALL)).link_next();
    (try ring.send(3, fd, out[10..70], linux.MSG.WAITALL)).link_next();
    (try ring.send(4, fd, out[70..], linux.MSG.WAITALL)).link_next();
    _ = try ring.recv(5, fd, .{ .buffer = &in }, linux.MSG.WAITALL);
    for (2..6) |id| {
        const cqe = try nextOf(ring);
        try testing.expectEqual(id, cqe.user_data);
        if (id == 5) try expectRes(100, cqe);
    }
    try testing.expectEqualSlices(u8, &out, &in);
    _ = try ring.shutdown(6, fd, linux.SHUT.WR);
    try expectRes(0, try nextOf(ring));
    var one: [1]u8 = undefined;
    _ = try ring.recv(7, fd, .{ .buffer = &one }, 0);
    try expectRes(0, try nextOf(ring));
    _ = try ring.close(8, fd);
    try expectRes(0, try nextOf(ring));
    return true;
}

fn manyTalk(env: *Env) !void {
    try env.spawnOn(1, echoes, .{ env, 6 });
    var said: [6]u32 = @splat(0);
    var tasks: [6]std.Io.Future(anyerror!void) = undefined;
    for (&tasks, &said, 0..) |*t, *x, n| t.* = try env.io.concurrent(struct {
        fn f(e: *Env, k: u8, y: *u32) anyerror!void {
            return talks(e, k, y);
        }
    }.f, .{ env, @as(u8, @intCast(n)), x });
    for (&tasks) |*t| try t.await(env.io);
    try testing.expectEqual(@as([6]u32, @splat(1)), said);
}

test "system-call mode: a server of many connections over one io_uring" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 2;
    o.iterations = 200;
    o.determinism_check_every = 5;
    try tardis.check(gpa, manyTalk, o);
}

// ----------------------------------------------------------------------
// A log, whose records are written and synced in one chain

fn appends(env: *Env, acked: *std.atomic.Value(u32), linked: bool) !void {
    _ = env;
    var ring = try IoUring.init(8, 0);
    const fd: i32 = @intCast(try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), at("/log"), 0o1102));
    _ = try sys(.fsync, try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), at("/"), 0), 0, 0);
    var n: u32 = 0;
    while (true) : (n += 1) {
        const record: [8]u8 = @bitCast([2]u32{ n + 1, ~(n + 1) });
        const w = try ring.write(1, fd, &record, n * 8);
        if (linked) w.link_next();
        _ = try ring.fsync(2, fd, 0);
        _ = try ring.submit();
        for (0..2) |_| {
            const cqe = try ring.copy_cqe();
            try expectRes(if (cqe.user_data == 1) 8 else 0, cqe);
        }
        acked.store(n + 1, .seq_cst);
        _ = linux.syscall2(.nanosleep, at(&[2]u64{ 0, 50_000 }), 0);
    }
}

fn logSurvives(comptime linked: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var acked: std.atomic.Value(u32) = .init(0);
            try env.spawnOn(1, appends, .{ env, &acked, linked });
            _ = linux.syscall2(.nanosleep, at(&[2]u64{ 0, 1 + env.seed % 10_000_000 }), 0);
            env.crashNode(1, .power_loss);
            const promised = acked.load(.seq_cst);
            var kept: std.atomic.Value(u32) = .init(std.math.maxInt(u32));
            try env.spawnOn(1, counts, .{ env, &kept });
            while (kept.load(.seq_cst) == std.math.maxInt(u32)) try env.io.sleep(.fromMilliseconds(1), .awake);
            if (kept.load(.seq_cst) < promised) return error.LostAcknowledged;
        }
    }.run;
}

fn counts(env: *Env, kept: *std.atomic.Value(u32)) !void {
    _ = env;
    var ring = try IoUring.init(8, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN);
    defer ring.deinit();
    const rc: isize = @bitCast(linux.openat(linux.AT.FDCWD, "/log", .{}, 0));
    var n: u32 = 0;
    if (rc >= 0) while (true) : (n += 1) {
        var record: [2]u32 = undefined;
        _ = try ring.read(1, @intCast(rc), .{ .buffer = std.mem.asBytes(&record) }, n * 8);
        const cqe = try nextOf(&ring);
        if (cqe.res != 8 or record[0] != n + 1 or record[1] != ~record[0]) break;
    };
    if (rc >= 0) _ = linux.close(@intCast(rc));
    kept.store(n, .seq_cst);
}

test "system-call mode: a chain of write and fsync keeps what it acknowledged" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 2;
    o.iterations = 300;
    try tardis.check(gpa, logSurvives(true), o);
}

test "system-call mode: write and fsync submitted together and not linked lose data" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 2;
    o.iterations = 2000;
    o.report = false;
    o.shrink = false;
    try testing.expectError(error.LostAcknowledged, tardis.check(gpa, logSurvives(false), o));
}

// ----------------------------------------------------------------------
// The ring itself

var orders: [2]std.atomic.Value(u32) = @splat(.init(0));

fn anyOrder(_: *Env) !void {
    var ring = try IoUring.init(4, 0);
    defer ring.deinit();
    _ = try ring.nop(0);
    _ = try ring.nop(1);
    try testing.expectEqual(2, try ring.submit());
    const first = try ring.copy_cqe();
    const second = try ring.copy_cqe();
    try testing.expectEqual(1, first.user_data + second.user_data);
    _ = orders[@intCast(first.user_data)].fetchAdd(1, .seq_cst);
}

test "system-call mode: requests that are not linked complete in any order" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    for (&orders) |*x| x.store(0, .seq_cst);
    try tardis.check(gpa, anyOrder, mode);
    try testing.expect(orders[0].load(.seq_cst) > 0 and orders[1].load(.seq_cst) > 0);
}

fn timeoutsIn(env: *Env) !void {
    var ring = try IoUring.init(8, 0);
    defer ring.deinit();
    const start = env.io.vtable.now(env.io.userdata, .awake);
    const pair = try pairOf();
    defer for (pair) |fd| {
        _ = linux.close(fd);
    };
    var byte: [1]u8 = undefined;
    // An hour is no time here.
    const hour: linux.kernel_timespec = .{ .sec = 3600, .nsec = 0 };
    (try ring.recv(1, pair[0], .{ .buffer = &byte }, 0)).link_next();
    _ = try ring.link_timeout(2, &hour, 0);
    for (0..2) |_| {
        const cqe = try nextOf(&ring);
        try expectRes(-@as(i32, @backingInt(if (cqe.user_data == 1) linux.E.CANCELED else linux.E.TIME)), cqe);
    }
    const passed = start.durationTo(env.io.vtable.now(env.io.userdata, .awake));
    try testing.expect(passed.nanoseconds >= 3600 * std.time.ns_per_s);
}

fn pairOf() ![2]i32 {
    var pair: [2]i32 = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &pair) != 0) return error.CallFailed;
    return pair;
}

test "system-call mode: a linked timeout ends a receive, in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timeoutsIn, mode);
}

fn overflows(_: *Env) !void {
    var ring = try IoUring.init(2, 0);
    defer ring.deinit();
    for (0..5) |i| {
        for (0..2) |k| _ = try ring.nop(i * 2 + k);
        try testing.expectEqual(2, try ring.submit());
    }
    // Room for four; the others come once there is room.
    var seen: u32 = 0;
    for (0..10) |_| seen |= @as(u32, 1) << @intCast((try ring.copy_cqe()).user_data);
    try testing.expectEqual(0x3ff, seen);
}

test "system-call mode: completions past the ring's room are kept" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, overflows, mode);
}

fn kernelPolls(env: *Env) !void {
    var ring = try IoUring.init(4, linux.IORING_SETUP_SQPOLL);
    defer ring.deinit();
    const fd: i32 = @intCast(try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), at("/f"), 0o102));
    defer _ = linux.close(fd);
    for (0..10) |i| {
        const text = "0123456789";
        _ = try ring.write(i, fd, text[i..][0..1], i);
        _ = try ring.submit();
        while (ring.cq_ready() == 0) try env.io.sleep(.fromMicroseconds(10), .awake);
        try expectRes(1, try ring.copy_cqe());
    }
    var got: [16]u8 = undefined;
    try testing.expectEqual(10, linux.pread(fd, &got, 16, 0));
    try testing.expectEqualStrings("0123456789", got[0..10]);
}

test "system-call mode: a ring the kernel polls" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, kernelPolls, mode);
}

/// A loop that waits on its ring with `epoll`, and with an eventfd.
fn waitsOutside(env: *Env) !void {
    var ring = try IoUring.init(4, 0);
    defer ring.deinit();
    const pair = try pairOf();
    defer for (pair) |fd| {
        _ = linux.close(fd);
    };
    const event: i32 = @intCast(linux.eventfd(0, 0));
    defer _ = linux.close(event);
    try ring.register_eventfd(event);
    const ep: i32 = @intCast(linux.epoll_create1(0));
    defer _ = linux.close(ep);
    var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .fd = ring.fd } };
    try testing.expectEqual(0, linux.epoll_ctl(ep, linux.EPOLL.CTL_ADD, ring.fd, &ev));
    var got: [4]linux.epoll_event = undefined;
    try testing.expectEqual(0, linux.epoll_wait(ep, &got, 4, 0));
    var byte: [1]u8 = undefined;
    _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
    _ = try ring.submit();
    try testing.expectEqual(0, linux.epoll_wait(ep, &got, 4, 1));
    var other = try env.io.concurrent(struct {
        fn f(e: *Env, fd: i32) void {
            e.io.sleep(.fromMilliseconds(3), .awake) catch {};
            _ = linux.write(fd, "x", 1);
        }
    }.f, .{ env, pair[1] });
    try testing.expectEqual(1, linux.epoll_wait(ep, &got, 4, -1));
    try testing.expectEqual(ring.fd, got[0].data.fd);
    try expectRes(1, try ring.copy_cqe());
    try testing.expectEqual('x', byte[0]);
    other.await(env.io);
    var n: u64 = 0;
    try testing.expectEqual(8, linux.read(event, @ptrCast(&n), 8));
    try testing.expectEqual(1, n);
}

test "system-call mode: epoll and an eventfd tell of a ring's completions" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, waitsOutside, mode);
}

/// What is registered outlives its number, and what is closed with
/// requests under way takes them along.
fn holdsOn(env: *Env) !void {
    var ring = try IoUring.init(8, 0);
    const pair = try pairOf();
    try ring.register_files(&.{ pair[0], -1 });
    var byte: [2]u8 = undefined;
    var vecs = [_]std.posix.iovec{.{ .base = &byte, .len = 2 }};
    try ring.register_buffers(&vecs);
    (try ring.read_fixed(1, 0, &vecs[0], 0, 0)).flags |= linux.IOSQE_FIXED_FILE;
    _ = try ring.submit();
    _ = linux.close(pair[0]);
    try testing.expectEqual(2, linux.write(pair[1], "ab", 2));
    try expectRes(2, try ring.copy_cqe());
    try testing.expectEqualStrings("ab", &byte);
    // Nobody will ever write.
    (try ring.read_fixed(2, 0, &vecs[0], 0, 0)).flags |= linux.IOSQE_FIXED_FILE;
    _ = try ring.submit();
    ring.deinit();
    try env.io.sleep(.fromMilliseconds(1), .awake);
    // The last of the file went with the ring.
    var got: [1]u8 = undefined;
    try testing.expectEqual(0, linux.read(pair[1], &got, 1));
    _ = linux.close(pair[1]);
}

test "system-call mode: a ring holds its files, and lets go of them as it closes" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, holdsOn, mode);
}

fn notMine(_: *Env) !void {
    var ring = try IoUring.init(4, linux.IORING_SETUP_SINGLE_ISSUER);
    defer ring.deinit();
    _ = try ring.nop(1);
    try expectRes(0, try nextOf(&ring));
    var res: anyerror!u32 = 0;
    const t = try std.Thread.spawn(.{}, struct {
        fn f(r: *IoUring, out: *anyerror!u32) void {
            _ = r.nop(2) catch unreachable;
            out.* = r.submit();
        }
    }.f, .{ &ring, &res });
    t.join();
    try testing.expect(std.meta.isError(res));
}

test "system-call mode: a ring of a single issuer takes no other thread's requests" {
    if (!supported or @import("builtin").link_libc or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, notMine, mode);
}

fn oneForAll(env: *Env) !void {
    // Threads of a pool that read by one ring, with a lock.
    const S = struct { ring: IoUring, lock: std.Io.Mutex, fd: i32, sum: std.atomic.Value(u32) };
    var shared: S = .{ .ring = try .init(16, 0), .lock = .init, .fd = @intCast(try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), at("/f"), 0o102)), .sum = .init(0) };
    defer shared.ring.deinit();
    defer _ = linux.close(shared.fd);
    var bytes: [64]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    try testing.expectEqual(64, linux.pwrite(shared.fd, &bytes, 64, 0));
    var g: std.Io.Group = .init;
    for (0..4) |n| try g.concurrent(env.io, struct {
        fn f(io: std.Io, s: *S, k: usize) std.Io.Cancelable!void {
            var got: [16]u8 = undefined;
            for (0..16) |i| {
                try s.lock.lock(io);
                defer s.lock.unlock(io);
                _ = s.ring.read(i, s.fd, .{ .buffer = got[i..][0..1] }, k * 16 + i) catch unreachable;
                _ = s.ring.submit() catch unreachable;
                const cqe = s.ring.copy_cqe() catch unreachable;
                std.debug.assert(cqe.res == 1 and cqe.user_data == i);
                _ = s.sum.fetchAdd(got[i], .monotonic);
            }
        }
    }.f, .{ env.io, &shared, n });
    try g.await(env.io);
    try testing.expectEqual(63 * 64 / 2, shared.sum.load(.seq_cst));
}

test "system-call mode: threads that share a ring" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, oneForAll, .{ .iterations = 60, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 }, .workers = 3, .determinism_check_every = 5 });
}

/// Runs `program` as a test of its own.
fn runs(comptime program: fn (*Env) anyerror!void) !void {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, program, mode);
}

fn later(env: *Env, fd: i32, bytes: []const u8, ms: i64) void {
    env.io.sleep(.fromMilliseconds(ms), .awake) catch {};
    _ = linux.write(fd, bytes.ptr, bytes.len);
}

test "system-call mode: a drained request waits for those before it, and those after it wait too" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer for (pair) |fd| {
                _ = linux.close(fd);
            };
            var byte: [1]u8 = undefined;
            _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
            (try ring.nop(2)).flags |= linux.IOSQE_IO_DRAIN;
            _ = try ring.nop(3);
            _ = try ring.submit();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectEqual(0, ring.cq_ready());
            _ = linux.write(pair[1], "x", 1);
            for (1..4) |i| try testing.expectEqual(i, (try ring.copy_cqe()).user_data);
        }
    }.f);
}

test "system-call mode: a linked timeout ends with its request" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer for (pair) |fd| {
                _ = linux.close(fd);
            };
            var byte: [1]u8 = undefined;
            const hour: linux.kernel_timespec = .{ .sec = 3600, .nsec = 0 };
            (try ring.recv(1, pair[0], .{ .buffer = &byte }, 0)).link_next();
            _ = try ring.link_timeout(2, &hour, 0);
            _ = try ring.submit();
            var g: std.Io.Group = .init;
            try g.concurrent(env.io, struct {
                fn w(e: *Env, fd: i32) void {
                    later(e, fd, "x", 1);
                }
            }.w, .{ env, pair[1] });
            for (0..2) |_| {
                const cqe = try ring.copy_cqe();
                try expectRes(if (cqe.user_data == 1) 1 else -@as(i32, @backingInt(linux.E.CANCELED)), cqe);
            }
            try testing.expectEqual(1, byte[0] - 'w');
            try g.await(env.io);
            try testing.expect(env.nowNs() < 3600 * std.time.ns_per_s);
        }
    }.f);
}

test "system-call mode: completions without room come in their order, and the ring says that there are some" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(2, 0);
            defer ring.deinit();
            for (0..5) |i| {
                for (0..2) |k| (try ring.nop(i * 2 + k)).flags |= if (k == 0) linux.IOSQE_IO_LINK else 0;
                _ = try ring.submit();
                try env.io.sleep(.fromMicroseconds(10), .awake);
            }
            try testing.expect(@atomicLoad(u32, ring.sq.flags, .seq_cst) & linux.IORING_SQ_CQ_OVERFLOW != 0);
            for (0..10) |i| try testing.expectEqual(i, (try ring.copy_cqe()).user_data);
            try testing.expect(@atomicLoad(u32, ring.sq.flags, .seq_cst) & linux.IORING_SQ_CQ_OVERFLOW == 0);
        }
    }.f);
}

test "system-call mode: a wait is for as many completions as it asks, and no longer than it says" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer for (pair) |fd| {
                _ = linux.close(fd);
            };
            var byte: [1]u8 = undefined;
            _ = try ring.nop(1);
            _ = try ring.recv(2, pair[0], .{ .buffer = &byte }, 0);
            var g: std.Io.Group = .init;
            try g.concurrent(env.io, struct {
                fn w(e: *Env, fd: i32) void {
                    later(e, fd, "x", 5);
                }
            }.w, .{ env, pair[1] });
            // For both, two milliseconds at most.
            const ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 2 * std.time.ns_per_ms };
            const arg: linux.io_uring_getevents_arg = .{ .sigmask = 0, .sigmask_sz = 0, .pad = 0, .ts = at(&ts) };
            _ = try ring.submit();
            const begun = env.nowNs();
            const flags = linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_EXT_ARG;
            // One is there: that is no failure of the wait.
            try testing.expectEqual(0, linux.syscall6(.io_uring_enter, @intCast(ring.fd), 0, 2, flags, at(&arg), @sizeOf(linux.io_uring_getevents_arg)));
            const waited = env.nowNs() - begun;
            try testing.expect(waited >= 2 * std.time.ns_per_ms and waited < 5 * std.time.ns_per_ms);
            try testing.expectEqual(1, ring.cq_ready());
            // For both.
            try testing.expectEqual(0, linux.syscall6(.io_uring_enter, @intCast(ring.fd), 0, 2, linux.IORING_ENTER_GETEVENTS, 0, 0));
            try testing.expectEqual(2, ring.cq_ready());
            for (0..2) |_| _ = try ring.copy_cqe();
            // With nothing there it is.
            const rc: isize = @bitCast(linux.syscall6(.io_uring_enter, @intCast(ring.fd), 0, 1, flags, at(&arg), @sizeOf(linux.io_uring_getevents_arg)));
            try testing.expectEqual(-@as(isize, @backingInt(linux.E.TIME)), rc);
            try g.await(env.io);
        }
    }.f);
}

test "system-call mode: a receive that waits leaves its buffer to the others" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const one = try pairOf();
            const two = try pairOf();
            defer for ([_]i32{ one[0], one[1], two[0], two[1] }) |fd| {
                _ = linux.close(fd);
            };
            var buf: [8]u8 = undefined;
            _ = try ring.provide_buffers(1, &buf, 8, 1, 3, 0);
            try expectRes(0, try nextOf(&ring));
            _ = try ring.recv(2, one[0], .{ .buffer_selection = .{ .group_id = 3, .len = 8 } }, 0);
            _ = try ring.submit();
            // Begun, and waiting.
            try env.io.sleep(.fromMilliseconds(1), .awake);
            _ = linux.write(two[1], "two", 3);
            // The first waits, with the only buffer there is.
            _ = try ring.recv(4, two[0], .{ .buffer_selection = .{ .group_id = 3, .len = 8 } }, 0);
            const cqe = try nextOf(&ring);
            try testing.expectEqual(4, cqe.user_data);
            try expectRes(3, cqe);
            _ = linux.write(one[1], "one", 3);
            try expectRes(-@as(i32, @backingInt(linux.E.NOBUFS)), try ring.copy_cqe());
        }
    }.f);
}

test "system-call mode: a multishot accept goes on" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const fd: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0));
            defer _ = linux.close(fd);
            var address = addressOf(env, 0, 4100);
            _ = try sys(.bind, @intCast(fd), at(&address), @sizeOf(linux.sockaddr.in));
            _ = try sys(.listen, @intCast(fd), 8, 0);
            _ = try ring.accept_multishot(1, fd, null, null, 0);
            _ = try ring.submit();
            for (0..3) |_| {
                const c: i32 = @intCast(try sys(.socket, linux.AF.INET, linux.SOCK.STREAM, 0));
                defer _ = linux.close(c);
                _ = try sys(.connect, @intCast(c), at(&address), @sizeOf(linux.sockaddr.in));
                const cqe = try ring.copy_cqe();
                try testing.expect(cqe.res >= 0 and cqe.flags & linux.IORING_CQE_F_MORE != 0);
                _ = linux.close(cqe.res);
            }
        }
    }.f);
}

test "system-call mode: another thread cannot wait for a ring that defers to its issuer" {
    if (@import("builtin").link_libc) return error.SkipZigTest;
    try runs(struct {
        fn f(_: *Env) !void {
            var ring = try IoUring.init(4, linux.IORING_SETUP_SINGLE_ISSUER | linux.IORING_SETUP_DEFER_TASKRUN);
            defer ring.deinit();
            _ = try ring.nop(1);
            _ = try ring.submit();
            var rc: isize = 0;
            const t = try std.Thread.spawn(.{}, struct {
                fn w(fd: i32, out: *isize) void {
                    out.* = @bitCast(linux.io_uring_enter(fd, 0, 1, linux.IORING_ENTER_GETEVENTS, null));
                }
            }.w, .{ ring.fd, &rc });
            t.join();
            try testing.expectEqual(-@as(isize, @backingInt(linux.E.EXIST)), rc);
            try expectRes(0, try ring.copy_cqe());
        }
    }.f);
}

test "system-call mode: a timerfd is read as it expires, and a multishot poll tells of each change once" {
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const timer: i32 = @intCast(linux.timerfd_create(.MONOTONIC, .{}));
            defer _ = linux.close(timer);
            const spec: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 60, .nsec = 0 } };
            try testing.expectEqual(0, linux.timerfd_settime(timer, .{}, &spec, null));
            var n: u64 = 0;
            _ = try ring.read(1, timer, .{ .buffer = std.mem.asBytes(&n) }, 0);
            try expectRes(8, try nextOf(&ring));
            try testing.expectEqual(1, n);
            try testing.expect(env.nowNs() >= 60 * std.time.ns_per_s);

            const pair = try pairOf();
            defer for (pair) |fd| {
                _ = linux.close(fd);
            };
            (try ring.poll_add(2, pair[0], linux.POLL.IN)).len = linux.IORING_POLL_ADD_MULTI;
            _ = try ring.submit();
            for (0..3) |_| {
                _ = linux.write(pair[1], "x", 1);
                const cqe = try ring.copy_cqe();
                try testing.expect(cqe.flags & linux.IORING_CQE_F_MORE != 0);
                try env.io.sleep(.fromMilliseconds(1), .awake);
                try testing.expectEqual(0, ring.cq_ready());
            }
        }
    }.f);
}

var cancels: [2]std.atomic.Value(u32) = @splat(.init(0));

test "system-call mode: a cancellation that comes in time ends the request, and one too late does not" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    for (&cancels) |*x| x.store(0, .seq_cst);
    try runs(struct {
        fn f(env: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const fd: i32 = @intCast(try sys(.openat, @bitCast(@as(isize, linux.AT.FDCWD)), at("/f"), 0o102));
            defer _ = linux.close(fd);
            _ = try ring.write(1, fd, "x", 0);
            _ = try ring.cancel(2, 1, 0);
            _ = try ring.submit();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            var written = false;
            for (0..2) |_| {
                const cqe = try ring.copy_cqe();
                if (cqe.user_data == 1) written = cqe.res == 1;
            }
            var got: [1]u8 = undefined;
            // What was cancelled is not done, what is done was not.
            try testing.expectEqual(@intFromBool(written), linux.pread(fd, &got, 1, 0));
            _ = cancels[@intFromBool(written)].fetchAdd(1, .seq_cst);
        }
    }.f);
    try testing.expect(cancels[1].load(.seq_cst) > 0);
}

test "system-call mode: a request holds a descriptor that is closed" {
    try runs(struct {
        fn f(_: *Env) !void {
            var ring = try IoUring.init(8, 0);
            defer ring.deinit();
            const pair = try pairOf();
            defer _ = linux.close(pair[1]);
            var byte: [1]u8 = undefined;
            _ = try ring.recv(1, pair[0], .{ .buffer = &byte }, 0);
            _ = try ring.submit();
            _ = linux.close(pair[0]);
            try testing.expectEqual(1, linux.write(pair[1], "x", 1));
            try expectRes(1, try ring.copy_cqe());
            // Now nobody has it.
            try testing.expectEqual(0, linux.read(pair[1], &byte, 1));
        }
    }.f);
}

var ended: u32 = 0;

/// Its first run ends with a receive that is just being tried.
fn endsAtOnce(_: *Env) !void {
    var ring = try IoUring.init(8, 0);
    defer ring.deinit();
    const pair = try pairOf();
    defer for (pair) |fd| {
        _ = linux.close(fd);
    };
    var bytes: [4]u8 = undefined;
    for (0..4) |i| _ = try ring.recv(i, pair[0], .{ .buffer = bytes[i..][0..1] }, 0);
    _ = try ring.submit();
    ended += 1;
    if (ended % 2 == 1) return error.Ended;
    _ = linux.write(pair[1], "abcd", 4);
    for (0..4) |_| try expectRes(1, try ring.copy_cqe());
}

test "system-call mode: a run that fails leaves nothing of its rings to the next" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    ended = 0;
    for (0..40) |seed| {
        const o: tardis.Options = .{ .iterations = 1, .seed = seed + 1, .shrink = false, .report = false, .determinism_check_every = 0, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 } };
        try testing.expectError(error.Ended, tardis.check(gpa, endsAtOnce, o));
        try tardis.check(gpa, endsAtOnce, o);
    }
}
