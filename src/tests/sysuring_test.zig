//! `io_uring` in system-call mode (`src/sim/sysuring.zig`).

const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;
const tardis = @import("../root.zig");
const Env = tardis.Env;
const IoUring = linux.IoUring;

const gpa = testing.allocator;
const supported = @import("builtin").os.tag == .linux and @import("builtin").cpu.arch == .x86_64;
const mode: tardis.Options = .{ .iterations = 50, .mode = .syscalls };

// ----------------------------------------------------------------------
// Against the kernel

const steps_max = 40;
const said_max = 160;

const Said = extern struct { step: u32 = 0, id: u32 = 0, res: i32 = 0, flags: u32 = 0 };

const Record = extern struct {
    seed: u64 = 0,
    ran: u32 = 0,
    len: u32 = 0,
    said: [said_max]Said = @splat(.{}),
    /// By request: its operation.
    ops: [said_max]u8 = @splat(0),
};

const Kind = enum { nop, write_file, read_file, vectors, write_pipe, read_pipe, write_event, read_event, send, recv, recv_picked, poll, cancel, timeout, remove, names, close, direct, provide, message, sync, odd, control, shut, socket_cmd };

const World = struct {
    ring: IoUring,
    other: IoUring,
    random: std.Random,
    log: *Record,
    real: bool,
    verbose: bool,
    stop: u32 = 0,
    dir: i32,
    file: i32,
    pipe: [2]i32,
    pair: [2]i32,
    event: i32,
    step: u32 = 0,
    /// Whether a request may wait on a thread of the kernel's.
    stuck: bool = false,
    ids: u32 = 0,
    /// Requests that read each, and have not said anything yet.
    busy: [4]u32 = @splat(0),
    data: [8][64]u8 = @splat(@splat(0)),
    picked: [32][16]u8 = @splat(@splat(0)),
    vecs: [4]std.posix.iovec = undefined,
    times: [4]linux.kernel_timespec = undefined,
    stat: [256]u8 = @splat(0),

    fn sqe(w: *World, op: linux.IORING_OP, fd: i32, addr: u64, len: u32, off: u64) *linux.io_uring_sqe {
        const q = w.ring.get_sqe() catch unreachable;
        w.ids += 1;
        q.* = std.mem.zeroes(linux.io_uring_sqe);
        q.opcode = op;
        q.fd = fd;
        q.addr = addr;
        q.len = len;
        q.off = off;
        q.user_data = w.ids;
        return q;
    }

    fn one(w: *World) *linux.io_uring_sqe {
        const r = w.random;
        const at = r.uintLessThan(u32, 8);
        const bytes = &w.data[at];
        const n = r.uintAtMost(u32, 20);
        const off: u64 = if (r.boolean()) std.math.maxInt(u64) else r.uintLessThan(u64, 30);
        // Two that wait for the same thing are served in an order that is
        // the kernel's own.
        const kind = r.enumValue(Kind);
        const which: ?usize = switch (kind) {
            .read_pipe => 0,
            .read_event => 1,
            .recv, .recv_picked => 2,
            else => null,
        };
        if (which) |i| {
            if (w.busy[i] != 0) return w.sqe(.NOP, 0, 0, 0, 0);
            w.busy[i] = w.ids + 1;
        }
        switch (kind) {
            .nop => {
                const q = w.sqe(.NOP, 0, 0, r.uintLessThan(u32, 3), 0);
                q.rw_flags = r.uintLessThan(u32, 2);
                return q;
            },
            .write_file => return w.sqe(.WRITE, w.file, @intFromPtr(bytes), n, off),
            .read_file => return w.sqe(.READ, w.file, @intFromPtr(bytes), n, off),
            .vectors => {
                w.vecs[0] = .{ .base = bytes, .len = n };
                w.vecs[1] = .{ .base = bytes[n..].ptr, .len = r.uintLessThan(u32, 5) };
                return w.sqe(if (r.boolean()) .WRITEV else .READV, w.file, @intFromPtr(&w.vecs), r.uintAtMost(u32, 2), off);
            },
            .write_pipe => return w.sqe(.WRITE, w.pipe[1], @intFromPtr(bytes), n, off),
            .read_pipe => return w.sqe(.READ, w.pipe[0], @intFromPtr(bytes), n, off),
            .write_event => {
                // (0 wakes a poll there, with nothing to be read.)
                @memcpy(bytes[0..8], std.mem.asBytes(&r.intRangeAtMost(u64, 1, 3)));
                return w.sqe(.WRITE, w.event, @intFromPtr(bytes), if (n == 0) 7 else 8, 0);
            },
            .read_event => return w.sqe(.READ, w.event, @intFromPtr(bytes), if (n == 0) 7 else 8, off),
            .send => {
                const q = w.sqe(if (r.uintLessThan(u8, 4) == 0) .SEND_ZC else .SEND, w.pair[1], @intFromPtr(bytes), n + 1, 0);
                if (r.boolean()) q.rw_flags = linux.MSG.WAITALL;
                return q;
            },
            .recv => {
                const q = w.sqe(.RECV, w.pair[0], @intFromPtr(bytes), n + 1, 0);
                q.rw_flags = switch (r.uintLessThan(u8, 4)) {
                    0 => linux.MSG.WAITALL,
                    1 => linux.MSG.DONTWAIT,
                    else => 0,
                };
                return q;
            },
            .recv_picked => {
                const q = w.sqe(if (r.uintLessThan(u8, 4) == 0) .READ else .RECV, w.pair[0], 0, r.uintLessThan(u32, 20), 0);
                q.flags |= linux.IOSQE_BUFFER_SELECT;
                q.buf_index = r.uintLessThan(u16, 3);
                if (q.opcode == .RECV and r.boolean()) {
                    q.ioprio = linux.IORING_RECV_MULTISHOT;
                    q.len = 0;
                }
                return q;
            },
            .poll => {
                const fds = [_]i32{ w.pipe[0], w.pipe[1], w.pair[0], w.pair[1], w.event, w.file, w.other.fd, 900 };
                const q = w.sqe(.POLL_ADD, fds[r.uintLessThan(usize, 8)], 0, 0, 0);
                q.rw_flags = ([_]u32{ 1, 4, 5, 0x2000, 0x41 })[r.uintLessThan(usize, 5)];
                return q;
            },
            .cancel => {
                const q = w.sqe(.ASYNC_CANCEL, 0, w.ids -| r.uintLessThan(u32, 8), 0, 0);
                switch (r.uintLessThan(u8, 6)) {
                    0 => q.rw_flags = linux.IORING_ASYNC_CANCEL_ALL,
                    1 => q.rw_flags = linux.IORING_ASYNC_CANCEL_ANY,
                    2 => {
                        // (Of several, which one is the kernel's to choose.)
                        q.rw_flags = linux.IORING_ASYNC_CANCEL_FD | linux.IORING_ASYNC_CANCEL_ALL;
                        q.fd = w.pair[0];
                    },
                    3 => {
                        q.rw_flags = linux.IORING_ASYNC_CANCEL_FD | linux.IORING_ASYNC_CANCEL_ALL;
                        q.fd = w.pipe[0];
                    },
                    else => {},
                }
                return q;
            },
            .timeout => {
                const long = r.boolean();
                w.times[0] = .{ .sec = if (long) 1000 else 0, .nsec = 0 };
                const q = w.sqe(.TIMEOUT, 0, @intFromPtr(&w.times[0]), 1, if (long) r.uintLessThan(u64, 4) else 0);
                q.rw_flags = ([_]u32{ 0, linux.IORING_TIMEOUT_BOOTTIME, linux.IORING_TIMEOUT_REALTIME, linux.IORING_TIMEOUT_ETIME_SUCCESS })[r.uintLessThan(usize, 4)];
                return q;
            },
            .remove => {
                w.times[1] = .{ .sec = 2000, .nsec = 0 };
                const q = w.sqe(if (r.boolean()) .TIMEOUT_REMOVE else .POLL_REMOVE, -1, w.ids -| r.uintLessThan(u32, 8), 0, 0);
                if (q.opcode == .TIMEOUT_REMOVE and r.boolean()) {
                    q.off = @intFromPtr(&w.times[1]);
                    q.rw_flags = linux.IORING_TIMEOUT_UPDATE;
                } else if (q.opcode == .POLL_REMOVE and r.boolean()) {
                    q.len = linux.IORING_POLL_UPDATE_EVENTS;
                    q.rw_flags = 1;
                }
                return q;
            },
            .names => {
                const path = @intFromPtr(([_][*:0]const u8{ "a", "b", "c", "none/x" })[r.uintLessThan(usize, 4)]);
                const to = @intFromPtr(([_][*:0]const u8{ "a", "b", "c" })[r.uintLessThan(usize, 3)]);
                switch (r.uintLessThan(u8, 5)) {
                    0 => return w.sqe(.MKDIRAT, w.dir, path, 0o755, 0),
                    1 => {
                        const q = w.sqe(.UNLINKAT, w.dir, path, 0, 0);
                        q.rw_flags = if (r.boolean()) 0x200 else 0;
                        return q;
                    },
                    2 => return w.sqe(.RENAMEAT, w.dir, path, @bitCast(w.dir), to),
                    3 => return w.sqe(.LINKAT, w.dir, path, @bitCast(w.dir), to),
                    else => {
                        const q = w.sqe(.OPENAT, w.dir, path, 0o644, 0);
                        q.rw_flags = if (r.boolean()) 0o2 else 0o102;
                        return q;
                    },
                }
            },
            .close => return w.sqe(.CLOSE, r.intRangeLessThan(i32, 12, 18), 0, 0, 0),
            .direct => switch (r.uintLessThan(u8, 5)) {
                0 => {
                    const q = w.sqe(.OPENAT, w.dir, @intFromPtr(@as([*:0]const u8, "d")), 0o644, 0);
                    q.rw_flags = 0o102;
                    q.splice_fd_in = ([_]i32{ 1, 2, 7, -1 })[r.uintLessThan(usize, 4)];
                    return q;
                },
                1 => {
                    const q = w.sqe(.CLOSE, 0, 0, 0, 0);
                    q.splice_fd_in = ([_]i32{ 1, 2, 7 })[r.uintLessThan(usize, 3)];
                    return q;
                },
                2 => {
                    const q = w.sqe(.SOCKET, 1, 0, 0, 1);
                    q.splice_fd_in = if (r.boolean()) -1 else 0;
                    return q;
                },
                else => {
                    const q = w.sqe(if (r.boolean()) .WRITE else .READ, r.intRangeLessThan(i32, 0, 5), @intFromPtr(bytes), n, r.uintLessThan(u64, 9));
                    q.flags |= linux.IOSQE_FIXED_FILE;
                    return q;
                },
            },
            .provide => {
                const q = w.sqe(if (r.uintLessThan(u8, 3) == 0) .REMOVE_BUFFERS else .PROVIDE_BUFFERS, r.intRangeLessThan(i32, 0, 4), 0, 0, 0);
                q.buf_index = r.uintLessThan(u16, 3);
                if (q.opcode == .PROVIDE_BUFFERS) {
                    q.addr = @intFromPtr(&w.picked[r.uintLessThan(usize, 8)]);
                    q.len = 16;
                    q.off = r.uintLessThan(u64, 100);
                }
                return q;
            },
            .message => {
                const q = w.sqe(.MSG_RING, ([_]i32{ w.other.fd, w.ring.fd, w.file })[r.uintLessThan(usize, 3)], 0, 7, 5000);
                return q;
            },
            .sync => switch (r.uintLessThan(u8, 3)) {
                0 => return w.sqe(.FSYNC, w.file, 0, 0, 0),
                1 => return w.sqe(.FSYNC, w.pipe[0], 0, 0, 0),
                else => return w.sqe(.FTRUNCATE, w.file, 0, 0, r.uintLessThan(u64, 40)),
            },
            .odd => {
                // A field that is not for this operation, or no operation.
                const list = [_]linux.IORING_OP{ .NOP, .FSYNC, .POLL_ADD, .POLL_REMOVE, .TIMEOUT, .TIMEOUT_REMOVE, .ACCEPT, .ASYNC_CANCEL, .LINK_TIMEOUT, .CONNECT, .OPENAT, .CLOSE, .FILES_UPDATE, .STATX, .SEND, .RECV, .SENDMSG, .RECVMSG, .EPOLL_CTL, .PROVIDE_BUFFERS, .REMOVE_BUFFERS, .SHUTDOWN, .RENAMEAT, .UNLINKAT, .MKDIRAT, .LINKAT, .MSG_RING, .FTRUNCATE, .BIND, .LISTEN, @fromBackingInt(200) };
                const q = w.sqe(list[r.uintLessThan(usize, list.len)], w.file, 0, 0, 0);
                for (0..r.uintLessThan(usize, 3)) |_| switch (r.uintLessThan(u8, 9)) {
                    0 => q.ioprio = 64,
                    1 => switch (q.opcode) {
                        // A pointer there.
                        .RENAMEAT, .LINKAT, .CONNECT, .BIND, .STATX, .SEND, .ACCEPT => {},
                        else => q.off = 1 << 20,
                    },
                    // (Buffers at address 0 are taken, and lost.)
                    2 => if (q.opcode != .PROVIDE_BUFFERS) {
                        q.len = 1;
                    },
                    3 => q.rw_flags = 1 << 20,
                    4 => q.buf_index = 77,
                    5 => q.splice_fd_in = 40,
                    6 => q.personality = 3,
                    7 => q.flags |= linux.IOSQE_BUFFER_SELECT,
                    else => q.flags |= linux.IOSQE_FIXED_FILE,
                };
                return q;
            },
            .control => {
                const q = w.sqe(.STATX, w.dir, @intFromPtr(@as([*:0]const u8, if (r.boolean()) "a" else "none")), 0x7ff, 0);
                q.off = @intFromPtr(&w.stat);
                return q;
            },
            .shut => {
                if (r.uintLessThan(u8, 4) != 0) return w.sqe(.LISTEN, w.file, 0, 1, 0);
                return w.sqe(.SHUTDOWN, w.pair[1], 0, r.uintLessThan(u32, 4), 0);
            },
            .socket_cmd => {
                const q = w.sqe(.URING_CMD, w.pair[0], 0, 0, 0);
                return q;
            },
        }
    }

    fn take(w: *World) void {
        const from = w.log.len;
        while (w.ring.cq_ready() > 0) {
            var c = w.ring.copy_cqe() catch unreachable;
            for (&w.busy) |*b| if (b.* == c.user_data and c.flags & linux.IORING_CQE_F_MORE == 0) {
                b.* = 0;
            };
            if (w.log.len == said_max) continue;
            // One that a kernel's thread waited for.
            if (c.res == -4) c.res = -125;
            w.log.said[w.log.len] = .{ .step = w.step, .id = @truncate(c.user_data), .res = c.res, .flags = c.flags & ~@as(u32, linux.IORING_CQE_F_SOCK_NONEMPTY) };
            w.log.len += 1;
        }
        std.mem.sort(Said, w.log.said[from..w.log.len], {}, struct {
            fn less(_: void, a: Said, b: Said) bool {
                return if (a.id != b.id) a.id < b.id else a.flags > b.flags;
            }
        }.less);
    }

    fn settle(w: *World) void {
        for (0..3) |_| {
            // What was woken by the last is done as the thread enters.
            const pause: linux.timespec = .{ .sec = 0, .nsec = if (w.real) 150_000 * patience else 5_000_000 };
            _ = linux.nanosleep(&pause, null);
            _ = w.ring.enter(0, 0, linux.IORING_ENTER_GETEVENTS) catch {};
        }
        w.take();
    }

    fn run(w: *World) void {
        for (0..steps_max) |_| {
            w.step += 1;
            const r = w.random;
            const links = if (r.uintLessThan(u8, 3) == 0) r.intRangeAtMost(u32, 2, 4) else 1;
            for (0..links) |i| {
                const q = w.one();
                if (i + 1 < links) q.flags |= if (r.uintLessThan(u8, 3) == 0) linux.IOSQE_IO_HARDLINK else linux.IOSQE_IO_LINK;
                // (A timeout for a count of completions that is not said to have
                // ended upsets the kernel's count for the others.)
                if (q.opcode != .TIMEOUT and !(q.opcode == .RECV and q.ioprio != 0) and r.uintLessThan(u8, 10) == 0) q.flags |= linux.IOSQE_CQE_SKIP_SUCCESS;
                // On a thread of the kernel's, as what follows one that needed
                // one is: a cancellation may find itself, and a multishot
                // waits before it looks.
                const direct = switch (q.opcode) {
                    .TIMEOUT => q.off != 0,
                    // (Whether what this wakes goes before what follows it.)
                    .POLL_ADD => true,
                    .SEND, .WRITE => q.fd != w.file,
                    .ASYNC_CANCEL => q.rw_flags != 0,
                    .RECV => q.ioprio != 0,
                    else => false,
                };
                // What waits on such a thread cannot be cancelled there.
                const waits = switch (q.opcode) {
                    .READ, .READV, .RECV => q.fd != w.file,
                    else => false,
                };
                if (i > 0 and waits) w.stuck = true;
                if (direct and i > 0 or w.stuck and q.opcode == .ASYNC_CANCEL) {
                    const was = q.*;
                    q.* = std.mem.zeroes(linux.io_uring_sqe);
                    q.user_data = was.user_data;
                    q.flags = was.flags & (linux.IOSQE_IO_LINK | linux.IOSQE_IO_HARDLINK);
                } else if (!direct and r.uintLessThan(u8, 10) == 0) q.flags |= linux.IOSQE_ASYNC;
                if (q.user_data < said_max) w.log.ops[@intCast(q.user_data)] = @backingInt(q.opcode);
                if (w.verbose and w.step <= w.stop and w.step + 5 > w.stop) std.debug.print("    {d}: {d} {s} fd {d} off {d} len {d} flags 0x{x} op flags 0x{x} prio {d} buf {d} index {d}\n", .{ w.step, q.user_data, std.enums.tagName(linux.IORING_OP, q.opcode) orelse "?", q.fd, @as(i64, @bitCast(q.off)), q.len, q.flags, q.rw_flags, q.ioprio, q.buf_index, q.splice_fd_in });
            }
            const n = w.ring.submit() catch |e| blk: {
                if (w.verbose) std.debug.print("    submit: {t}\n", .{e});
                break :blk 999;
            };
            if (w.log.len < said_max) {
                w.log.said[w.log.len] = .{ .step = w.step, .res = @intCast(n) };
                w.log.len += 1;
            }
            // What a refused one left in the queue.
            while (w.ring.sq_ready() > 0) _ = w.ring.enter(w.ring.sq_ready(), 0, 0) catch break;
            w.settle();
        }
        w.log.ran = w.step;
    }
};

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) usize {
    return linux.syscall4(number, a, b, c, d);
}

fn sequence(seed: u64, log: *Record, real: bool, stop: u32) !void {
    log.* = .{ .seed = seed };
    var prng: std.Random.DefaultPrng = .init(seed);
    var name: [64]u8 = undefined;
    const path = if (real) try std.fmt.bufPrintSentinel(&name, "/tmp/tardis-ring-{d}", .{linux.getpid()}, 0) else "/ring";
    _ = linux.mkdirat(-100, path, 0o755);
    const w = try std.heap.page_allocator.create(World);
    defer std.heap.page_allocator.destroy(w);
    w.* = .{ .ring = try .init(32, 0), .other = try .init(8, 0), .random = prng.random(), .log = log, .real = real, .verbose = stop != 0, .stop = stop, .dir = @intCast(linux.openat(-100, path, .{ .DIRECTORY = true }, 0)), .file = undefined, .pipe = undefined, .pair = undefined, .event = undefined };
    w.file = @intCast(linux.openat(w.dir, "f", .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true }, 0o644));
    _ = linux.pipe2(&w.pipe, .{});
    _ = linux.socketpair(1, 1, 0, &w.pair);
    w.event = @intCast(linux.eventfd(0, 0));
    try w.ring.register_files(&.{ w.file, -1, w.pipe[1], -1 });
    w.run();
    // First: what waits for one of the others would go on as it closes.
    w.ring.deinit();
    w.other.deinit();
    for ([_]i32{ w.file, w.pipe[0], w.pipe[1], w.pair[0], w.pair[1], w.event }) |fd| _ = linux.close(fd);
    for (12..90) |fd| if (fd != w.dir) {
        _ = linux.close(@intCast(fd));
    };
    if (real) {
        for ([_][*:0]const u8{ "a", "b", "c", "d", "f" }) |n| {
            _ = linux.unlinkat(w.dir, n, 0);
            _ = linux.unlinkat(w.dir, n, 0x200);
        }
        _ = linux.unlinkat(-100, path, 0x200);
    }
    _ = linux.close(w.dir);
}

const sequences = 300;
/// How much longer than usual to wait for the kernel's threads.
var patience: isize = 1;
var records: []Record = &.{};

fn compared(env: *Env) !void {
    if (env.iteration < records.len) try sequence(env.seed, &records[env.iteration], false, 0);
}

test "system-call mode: random io_uring requests complete as the Linux kernel completes them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var probe = IoUring.init(2, 0) catch return error.SkipZigTest;
    probe.deinit();
    // What it answers in the corners changes from one kernel to the next.
    var uts: linux.utsname = undefined;
    _ = linux.uname(&uts);
    const release = std.mem.sliceTo(&uts.release, 0);
    var parts = std.mem.tokenizeAny(u8, release, ".-");
    const major = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    const minor = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
    if (major * 1000 + minor < 6018) return error.SkipZigTest;
    records = try gpa.alloc(Record, sequences);
    defer gpa.free(records);
    try tardis.check(gpa, compared, .{ .iterations = sequences, .mode = .syscalls, .swarm = false, .shrink = false, .determinism_check_every = 0 });
    // From 3 up, as in the simulation.
    var different: usize = 0;
    for (records) |*got| {
        const want = try gpa.create(Record);
        defer gpa.destroy(want);
        // On a machine with much to do a completion may come only after the
        // next step has begun.
        patience = 1;
        var first: ?usize = null;
        while (true) : (patience *= 8) {
            try testing.expectEqual(0, try inChild(got.seed, want, 0));
            first = for (0..said_max) |i| {
                if (!std.meta.eql(got.said[i], want.said[i])) break i;
            } else null;
            if (first == null or patience >= 64) break;
        }
        const at = first orelse continue;
        different += 1;
        if (different > 6) continue;
        const step = @min(want.said[at].step -% 1, got.said[at].step -% 1) +% 1;
        const id = if (want.said[at].step == step and (got.said[at].step != step or want.said[at].id <= got.said[at].id)) want.said[at].id else got.said[at].id;
        std.debug.print("seed 0x{x} step {d}: {d} {s}: the kernel says {s} {d}: {d} 0x{x}, the simulator {d}: {d} 0x{x}\n", .{ got.seed, step, id, std.enums.tagName(linux.IORING_OP, @fromBackingInt(got.ops[@min(id, said_max - 1)])) orelse "?", if (want.said[at].id == got.said[at].id and want.said[at].step == got.said[at].step) "" else "another", want.said[at].id, want.said[at].res, want.said[at].flags, got.said[at].id, got.said[at].res, got.said[at].flags });
        _ = try inChild(got.seed, want, step);
        for (want.said[0..want.len]) |x| if (x.step <= step and x.step + 5 > step) std.debug.print("      {d}: {d} -> {d} 0x{x}\n", .{ x.step, x.id, x.res, x.flags });
        for (got.said[0..got.len]) |x| if (x.step <= step + 1 and x.step + 5 > step) std.debug.print("      sim {d}: {d} -> {d} 0x{x}\n", .{ x.step, x.id, x.res, x.flags });
    }
    if (different > 0) {
        std.debug.print("{d} of {d} sequences differ\n", .{ different, sequences });
        return error.SimulatorDisagreesWithKernel;
    }
}

/// The sequence on the running kernel, in a process of its own.
fn inChild(seed: u64, want: *Record, stop: u32) !u32 {
    const bytes = std.mem.alignForward(usize, @sizeOf(Record), 4096);
    const map: isize = @bitCast(linux.syscall6(.mmap, 0, bytes, 3, 0x21, @bitCast(@as(isize, -1)), 0));
    try testing.expect(map > 0);
    defer _ = sys(.munmap, @intCast(map), bytes, 0, 0);
    const shared: *Record = @ptrFromInt(@as(usize, @intCast(map)));
    const pid: isize = @bitCast(linux.fork());
    if (pid == 0) {
        for (3..64) |fd| _ = linux.close(@intCast(fd));
        sequence(seed, shared, true, stop) catch linux.exit_group(9);
        linux.exit_group(0);
    }
    var status: u32 = 0;
    _ = sys(.wait4, @intCast(pid), @intFromPtr(&status), 0, 0);
    want.* = shared.*;
    return status;
}
