//! System-call mode's pipes, pairs of sockets, eventfds, timerfds, epoll
//! sets, passed descriptors and futexes against the Linux kernel's
//! (plan4.md M4).
//!
//! Random sequences of calls run in the simulator (no faults) and on the
//! kernel, and are compared call by call: return value or error, and what
//! a call wrote back. Every descriptor is non-blocking, so no call waits;
//! a few scenarios of calls that do are after them.
//!
//! What the two are known to differ on is left out, or compared loosely:
//! - An edge-triggered entry may be reported by the simulator where Linux
//!   would not (`sysfd.zig`): what Linux reports must be among what the
//!   simulator does.
//! - A descriptor leaves an epoll set when it is closed, where Linux keeps
//!   it until its last duplicate is: the runner takes it out first.
//! - A pair of sockets holds 64 KiB, not about 208: the runner keeps what
//!   is in one small.
//! - Not made at all, as the simulator refuses them: a set inside a set, a
//!   `poll` of one. Sockets are not passed through sockets: Linux closes a
//!   cycle of them at a time of its own.
//! - Times left are compared to the hundred seconds.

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

fn sys6(number: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return @bitCast(linux.syscall6(number, a, b, c, d, e, f));
}

const o_nonblock = 0o4000;
const msg_nosignal = 0x4000;
const slots = 8;
const ops_max = 48;
/// The most written to a pair of sockets and not read.
const pair_room = 16 * 1024;
const buf_bytes = 80 * 1024;
const io_sizes = [_]u32{ 0, 1, 7, 100, 3000, 4095, 4096, 4097, 5000, 8192, 16384, 60000, 65536, 70000 };

const Is = enum { none, pipe_read, pipe_write, pair, eventfd, timerfd, epoll };

const Kind = enum {
    pipe,
    socketpair,
    eventfd,
    timerfd,
    epoll,
    dup,
    close,
    read,
    write,
    readv,
    writev,
    send,
    recv,
    send_fds,
    recv_fds,
    shutdown,
    unread,
    flags,
    poll,
    ctl_add,
    ctl_mod,
    ctl_del,
    epoll_wait,
    settime,
    gettime,
    misc,
};

const makers = [_]Kind{ .pipe, .socketpair, .eventfd, .timerfd, .epoll };

const Op = struct {
    kind: Kind,
    slot: u8,
    other: u8,
    size: u8,
    how: u8,
    bits: u32,
};

const Result = struct {
    rc: isize = 0,
    digest: u64 = 0,
    skipped: bool = false,
    /// What the call was made on.
    is: Is = .none,
    on: u8 = 0,
    /// `epoll_wait`: the events of each descriptor in the set, for one
    /// that is level-triggered, and for one that is edge-triggered.
    level: [slots]u32 = @splat(0),
    edge: [slots]u32 = @splat(0),

    fn agrees(want: *const Result, got: *const Result, op: Op) bool {
        if (want.skipped != got.skipped or want.digest != got.digest) return false;
        if (op.kind != .epoll_wait) return want.rc == got.rc;
        if (@min(want.rc, 0) != @min(got.rc, 0)) return false;
        for (want.level, got.level) |a, b| if (a != b) return false;
        for (want.edge, got.edge) |a, b| if (a & ~b != 0) return false;
        return true;
    }
};

/// Each call as often as its weight says, so that sets are filled and waited on.
fn anyKind(r: std.Random) Kind {
    const heavy = [_]Kind{ .ctl_add, .ctl_add, .ctl_add, .epoll_wait, .epoll_wait, .epoll_wait, .read, .write, .send_fds, .recv_fds, .settime };
    const n = r.uintLessThan(usize, std.enums.values(Kind).len + heavy.len);
    return if (n < heavy.len) heavy[n] else std.enums.values(Kind)[n - heavy.len];
}

fn generate(seed: u64, ops: []Op) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    for (ops, 0..) |*op, i| op.* = .{
        // Begin with descriptors to work on.
        .kind = if (i < 6) makers[r.uintLessThan(usize, makers.len)] else anyKind(r),
        .slot = r.uintLessThan(u8, slots),
        .other = r.uintLessThan(u8, slots),
        .size = r.uintLessThan(u8, io_sizes.len),
        .how = r.int(u8),
        .bits = r.int(u32),
    };
}

const EpollEvent = extern struct { events: u32 align(1), data: u64 align(1) };
const Iovec = extern struct { base: usize, len: usize };
const Msghdr = extern struct {
    name: usize = 0,
    namelen: u32 = 0,
    pad: u32 = 0,
    iov: usize = 0,
    iovlen: usize = 0,
    control: usize = 0,
    controllen: usize = 0,
    flags: u32 = 0,
    pad2: u32 = 0,
};
/// One `SCM_RIGHTS` message of up to four descriptors.
const Control = extern struct { len: usize, level: i32, type: i32, fds: [4]i32 };

const World = struct {
    fds: [slots]?usize = @splat(null),
    is: [slots]Is = @splat(.none),
    /// The open file description, and whether any was ever sent.
    file: [slots]u32 = @splat(0),
    files: u32 = 0,
    sent: [256]bool = @splat(false),
    /// Of one of a pair: which pair and which side; and the bytes each
    /// pair's sides have been sent and not read.
    pair: [slots]u8 = @splat(0),
    side: [slots]u1 = @splat(0),
    pairs: u8 = 0,
    queued: [64][2]usize = @splat(@splat(0)),

    fn free(w: *const World) ?u8 {
        for (w.fds, 0..) |fd, i| if (fd == null) return @intCast(i);
        return null;
    }

    fn put(w: *World, fd: usize, is: Is, file: ?u32) u8 {
        const i = w.free().?;
        w.fds[i] = fd;
        w.is[i] = is;
        w.file[i] = file orelse blk: {
            w.files += 1;
            break :blk w.files;
        };
        return i;
    }

    fn room(w: *const World) usize {
        var n: usize = 0;
        for (w.fds) |fd| n += @intFromBool(fd == null);
        return n;
    }
};

fn pollMask(fd: usize) u64 {
    var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(fd), .events = @bitCast(@as(u16, 0x2147)), .revents = 0 };
    const rc = sys(.poll, @intFromPtr(&p), 1, 0, 0);
    if (rc < 0) return @bitCast(@as(i64, rc));
    return @as(u16, @bitCast(p.revents));
}

fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

fn pause() void {
    const ts = [2]i64{ 0, 200_000 };
    _ = sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
}

fn specDigest(spec: *const [4]i64) u64 {
    const hundreds: u64 = @intCast(@divTrunc(spec[2] + 50, 100));
    return hash(std.mem.asBytes(&[4]u64{ @bitCast(spec[0]), @bitCast(spec[1]), hundreds, @intFromBool(spec[2] != 0 or spec[3] != 0) }));
}

/// The same code for the kernel and the simulator.
fn run(buf: []u8, ops: []const Op, out: []Result) void {
    var w: World = .{};
    for (ops, out, 0..) |op, *res, op_index| {
        res.* = .{};
        step(&w, buf, op, op_index, res);
    }
    for (w.fds) |fd| if (fd) |f| {
        _ = sys(.close, f, 0, 0, 0);
    };
}

fn step(w: *World, buf: []u8, op: Op, op_index: usize, res: *Result) void {
    // Three times in four a call that wants a set, a timer or a socket is
    // made on one, if there is any.
    const wants: Is = switch (op.kind) {
        .ctl_add, .ctl_mod, .ctl_del, .epoll_wait => .epoll,
        .settime, .gettime => .timerfd,
        .send_fds, .recv_fds, .send, .recv, .shutdown => .pair,
        else => .none,
    };
    var s = op.slot;
    if (wants != .none and op.bits >> 30 != 0) for (0..slots) |i| {
        const at: u8 = @intCast((op.slot + i) % slots);
        if (w.is[at] == wants) {
            s = at;
            break;
        }
    };
    const size = io_sizes[op.size];
    switch (op.kind) {
        .pipe, .socketpair => {
            if (w.room() < 2 or w.pairs == w.queued.len) return skip(res);
            var two: [2]i32 = undefined;
            res.rc = if (op.kind == .pipe)
                sys(.pipe2, @intFromPtr(&two), o_nonblock, 0, 0)
            else
                sys(.socketpair, 1, 1 | o_nonblock, 0, @intFromPtr(&two));
            if (res.rc != 0) return;
            const a = w.put(@intCast(two[0]), if (op.kind == .pipe) .pipe_read else .pair, null);
            const b = w.put(@intCast(two[1]), if (op.kind == .pipe) .pipe_write else .pair, null);
            if (op.kind == .socketpair) {
                for ([2]u8{ a, b }, 0..) |i, side| {
                    w.pair[i] = w.pairs;
                    w.side[i] = @intCast(side);
                }
                w.pairs += 1;
            }
            return;
        },
        .eventfd, .timerfd, .epoll => {
            if (w.room() < 1) return skip(res);
            const rc = switch (op.kind) {
                .eventfd => sys(.eventfd2, op.bits % 3, o_nonblock | @as(usize, op.how & 1), 0, 0),
                .timerfd => sys(.timerfd_create, ([4]u8{ 0, 1, 7, 3 })[op.how % 4], o_nonblock, 0, 0),
                else => sys(.epoll_create1, 0, 0, 0, 0),
            };
            res.rc = @min(rc, 0);
            if (rc >= 0) _ = w.put(@intCast(rc), switch (op.kind) {
                .eventfd => .eventfd,
                .timerfd => .timerfd,
                else => .epoll,
            }, null);
            return;
        },
        else => {},
    }
    const fd = w.fds[s] orelse return skip(res);
    const is = w.is[s];
    res.is = is;
    res.on = s;
    const other = w.fds[op.other];
    switch (op.kind) {
        .pipe, .socketpair, .eventfd, .timerfd, .epoll => unreachable,
        .dup => {
            if (w.room() < 1) return skip(res);
            const rc = if (op.how & 1 == 0) sys(.dup, fd, 0, 0, 0) else sys(.fcntl, fd, 0, 0, 0);
            res.rc = @min(rc, 0);
            if (rc < 0) return;
            const n = w.put(@intCast(rc), is, w.file[s]);
            w.pair[n] = w.pair[s];
            w.side[n] = w.side[s];
        },
        .close => {
            // Out of every set first, if it lives on: see above.
            var lives = w.sent[w.file[s]];
            for (0..slots) |i| lives = lives or (i != s and w.fds[i] != null and w.file[i] == w.file[s]);
            for (w.fds, w.is) |set, kind| if (set != null and kind == .epoll and lives and is != .epoll) {
                _ = sys(.epoll_ctl, set.?, 2, fd, 0);
            };
            res.rc = sys(.close, fd, 0, 0, 0);
            w.fds[s] = null;
            w.is[s] = .none;
        },
        .read, .readv, .recv => {
            var len: usize = size;
            if (is == .eventfd or is == .timerfd) len = ([4]usize{ 8, 8, 16, 7 })[op.how % 4];
            var iov = [3]Iovec{
                .{ .base = @intFromPtr(buf.ptr), .len = len / 3 },
                .{ .base = @intFromPtr(buf.ptr) + len / 3, .len = 0 },
                .{ .base = @intFromPtr(buf.ptr) + len / 3, .len = len - len / 3 },
            };
            const flags: usize = msg_nosignal | (if (op.how & 1 == 0) @as(usize, 0) else 2) | (if (op.how & 6 == 0) @as(usize, 0x100) else 0);
            res.rc = switch (op.kind) {
                .read => sys(.read, fd, @intFromPtr(buf.ptr), len, 0),
                .readv => sys(.readv, fd, @intFromPtr(&iov), 3, 0),
                else => sys6(.recvfrom, fd, @intFromPtr(buf.ptr), len, flags, 0, 0),
            };
            if (res.rc <= 0) return;
            const n: usize = @intCast(res.rc);
            res.digest = hash(buf[0..n]);
            if (is == .pair and !(op.kind == .recv and flags & 2 != 0)) w.queued[w.pair[s]][w.side[s]] -|= n;
        },
        .write, .writev, .send => {
            var len: usize = size;
            if (is == .pair) {
                const q = &w.queued[w.pair[s]][1 - w.side[s]];
                if (q.* + len > pair_room) return skip(res);
            }
            if (is == .eventfd) {
                len = if (op.how % 8 == 0) 4 else 8;
                const values = [_]u64{ 0, 1, 1, 5, std.math.maxInt(u64), std.math.maxInt(u64) - 1, std.math.maxInt(u64) - 3 };
                std.mem.writeInt(u64, buf[0..8], values[op.bits % values.len], .little);
            } else for (buf[0..len], 0..) |*b, i| {
                b.* = @truncate(i *% 31 +% op_index);
            }
            var iov = [3]Iovec{
                .{ .base = @intFromPtr(buf.ptr), .len = len / 3 },
                .{ .base = @intFromPtr(buf.ptr) + len / 3, .len = 0 },
                .{ .base = @intFromPtr(buf.ptr) + len / 3, .len = len - len / 3 },
            };
            res.rc = switch (op.kind) {
                .write => if (is == .pair) sys6(.sendto, fd, @intFromPtr(buf.ptr), len, msg_nosignal, 0, 0) else sys(.write, fd, @intFromPtr(buf.ptr), len, 0),
                // A pair's would raise SIGPIPE; a pipe's too, which the test ignores.
                .writev => sys(.writev, fd, @intFromPtr(&iov), 3, 0),
                else => sys6(.sendto, fd, @intFromPtr(buf.ptr), len, msg_nosignal, 0, 0),
            };
            if (res.rc > 0 and is == .pair) w.queued[w.pair[s]][1 - w.side[s]] += @intCast(res.rc);
        },
        .send_fds => {
            const len = @min(size, 5000);
            if (is == .pair and w.queued[w.pair[s]][1 - w.side[s]] + len > pair_room) return skip(res);
            var control: Control = .{ .len = 0, .level = 1, .type = 1, .fds = @splat(-1) };
            const count = 1 + op.how % 3;
            var files: [4]u32 = undefined;
            for (0..count) |k| {
                const i = (op.other + k) % slots;
                const f = w.fds[i] orelse return skip(res);
                if (w.is[i] == .pair) return skip(res);
                control.fds[k] = @intCast(f);
                files[k] = w.file[i];
            }
            if (op.how % 16 == 15) control.fds[count - 1] = -1;
            control.len = 16 + 4 * @as(usize, count);
            @memset(buf[0..len], @truncate(op_index));
            var iov = [2]Iovec{ .{ .base = @intFromPtr(buf.ptr), .len = len / 2 }, .{ .base = @intFromPtr(buf.ptr), .len = len - len / 2 } };
            const msg: Msghdr = .{ .iov = @intFromPtr(&iov), .iovlen = 2, .control = @intFromPtr(&control), .controllen = 16 + 8 * ((@as(usize, count) + 1) / 2) };
            res.rc = sys(.sendmsg, fd, @intFromPtr(&msg), msg_nosignal, 0);
            if (res.rc <= 0) return;
            w.queued[w.pair[s]][1 - w.side[s]] += @intCast(res.rc);
            for (files[0..count]) |file| w.sent[file] = true;
        },
        .recv_fds => {
            var control: Control = .{ .len = 0, .level = 0, .type = 0, .fds = @splat(-1) };
            var iov = [2]Iovec{ .{ .base = @intFromPtr(buf.ptr), .len = size / 2 }, .{ .base = @intFromPtr(buf.ptr) + size / 2, .len = size - size / 2 } };
            const room = @min(w.room(), op.how % 5);
            var msg: Msghdr = .{ .iov = @intFromPtr(&iov), .iovlen = 2, .control = @intFromPtr(&control), .controllen = if (room == 0) 0 else 16 + 4 * room };
            res.rc = sys(.recvmsg, fd, @intFromPtr(&msg), 0, 0);
            if (res.rc < 0) return;
            const n: usize = @intCast(res.rc);
            if (is == .pair) w.queued[w.pair[s]][w.side[s]] -|= n;
            const got: usize = if (msg.controllen >= 16) (control.len - 16) / 4 else 0;
            res.digest = hash(buf[0..n]) +% (@as(u64, msg.flags) << 32) +% (@as(u64, msg.controllen) << 8) +% got;
            // What each is, as `fstat` and `F_GETFL` say, and the calls that follow.
            for (control.fds[0..got]) |f| {
                const kind = identify(@intCast(f));
                res.digest = res.digest *% 31 +% @backingInt(kind);
                const i = w.put(@intCast(f), kind, null);
                // Its file has other descriptors, perhaps.
                w.sent[w.file[i]] = true;
            }
        },
        .shutdown => res.rc = sys(.shutdown, fd, op.how % 4, 0, 0),
        .unread => {
            // An epoll set's error changed in Linux 6.9.
            if (is == .epoll) return skip(res);
            var n: i32 = -1;
            res.rc = sys(.ioctl, fd, 0x541B, @intFromPtr(&n), 0);
            res.digest = @as(u32, @bitCast(n));
        },
        .flags => {
            res.digest = @bitCast(@as(i64, sys(.fcntl, fd, 3, 0, 0)));
            _ = sys(.fcntl, fd, 4, 0, 0);
            res.digest = res.digest << 32 | @as(u32, @bitCast(@as(i32, @intCast(sys(.fcntl, fd, 3, 0, 0)))));
            var on: i32 = 1;
            res.rc = sys(.ioctl, fd, 0x5421, @intFromPtr(&on), 0);
        },
        .poll => {
            if (is == .epoll) return skip(res);
            res.digest = pollMask(fd);
        },
        .ctl_add, .ctl_mod, .ctl_del => {
            const target = other orelse 0x7ffffff0; // not open
            if (other != null and w.is[op.other] == .epoll and is == .epoll and w.file[op.other] != w.file[s]) return skip(res);
            const which: usize = switch (op.kind) {
                .ctl_add => 1,
                .ctl_del => 2,
                else => 3,
            };
            var events: u32 = op.bits & 0x201F;
            const mode = op.how % 8;
            if (mode < 2) events |= 1 << 31; // EPOLLET
            if (mode == 2) events |= 1 << 30; // EPOLLONESHOT
            if (mode == 3) events = (events & if (op.bits & 0x10000 == 0) @as(u32, 0xF) else 0x5) | 1 << 28; // EPOLLEXCLUSIVE
            const ev: EpollEvent = .{ .events = events, .data = op.other | (if (mode < 2) @as(u64, 0x100) else 0) };
            res.rc = sys(.epoll_ctl, fd, which, target, @intFromPtr(&ev));
        },
        .epoll_wait => {
            var events: [16]EpollEvent = undefined;
            const max: usize = if (op.how % 16 == 0) 0 else events.len;
            res.rc = sys6(.epoll_pwait, fd, @intFromPtr(&events), max, 0, 0, 8);
            if (res.rc <= 0) return;
            for (events[0..@intCast(res.rc)]) |e| {
                const into = if (e.data & 0x100 != 0) &res.edge else &res.level;
                into[e.data & 7] |= e.events;
            }
        },
        .settime => {
            var new = [4]i64{ 0, 0, 0, 0 };
            var old = [4]i64{ 0, 0, 0, 0 };
            var flags: usize = 0;
            switch (op.how % 8) {
                0 => {},
                1, 2 => new[3] = 1, // at once
                3 => new = .{ 5000, 0, 0, 1 }, // at once, then far off
                4 => new = .{ 0, 0, 5000, 0 }, // far off
                5 => { // an absolute time long past
                    new[3] = 1;
                    flags = 1;
                },
                6 => new = .{ 0, 0, 0, 1_000_000_000 }, // refused
                else => flags = 4, // refused
            }
            res.rc = sys(.timerfd_settime, fd, flags, @intFromPtr(&new), @intFromPtr(&old));
            res.digest = specDigest(&old);
            if (res.rc == 0) pause();
        },
        .gettime => {
            var now = [4]i64{ 0, 0, 0, 0 };
            res.rc = sys(.timerfd_gettime, fd, @intFromPtr(&now), 0, 0);
            res.digest = specDigest(&now);
        },
        .misc => switch (op.how % 7) {
            6 => {
                var v: u32 = 0;
                var len: u32 = 4;
                res.rc = sys6(.getsockopt, fd, 1, 4, @intFromPtr(&v), @intFromPtr(&len), 0); // SO_ERROR
                res.digest = v;
            },
            0 => res.rc = sys(.lseek, fd, 0, op.bits % 3, 0),
            1 => res.rc = sys(.pread64, fd, @intFromPtr(buf.ptr), 8, 0),
            2 => res.rc = sys(.pwrite64, fd, @intFromPtr(buf.ptr), 8, 0),
            3 => res.rc = sys(.fsync, fd, 0, 0, 0),
            4 => res.rc = sys(.ftruncate, fd, 0, 0, 0),
            else => {
                var st: [18]u64 = @splat(0);
                res.rc = sys(.fstat, fd, @intFromPtr(&st), 0, 0);
                res.digest = st[3] & 0xffff_ffff;
            },
        },
    }
}

fn skip(res: *Result) void {
    res.skipped = true;
}

/// What a received descriptor is, by calls that change nothing.
fn identify(fd: usize) Is {
    var st: [18]u64 = @splat(0);
    _ = sys(.fstat, fd, @intFromPtr(&st), 0, 0);
    if (st[3] & 0o170000 == 0o010000) return if (sys(.fcntl, fd, 3, 0, 0) & 3 == 0) .pipe_read else .pipe_write;
    var spec: [4]i64 = undefined;
    if (sys(.timerfd_gettime, fd, @intFromPtr(&spec), 0, 0) == 0) return .timerfd;
    var none: [1]EpollEvent = undefined;
    if (sys6(.epoll_pwait, fd, @intFromPtr(&none), 0, 0, 0, 8) == -22 and sys(.read, fd, @intFromPtr(&none), 0, 0) == -22 and
        sys(.epoll_ctl, fd, 2, fd, 0) == -22 and pollable(fd)) return .eventfd;
    return .epoll;
}

/// Whether a write of the wrong size is told apart: an eventfd's is
/// `EINVAL`, as an epoll set's is, but only an eventfd has a value of 0 added.
fn pollable(fd: usize) bool {
    const zero: u64 = 0;
    return sys(.write, fd, @intFromPtr(&zero), 8, 0) == 8;
}

/// 100,000 agreed when this was written (revision 198); the suite runs fewer.
const sequences = 5_000;

const Record = struct {
    seed: u64 = 0,
    started: bool = false,
    ran: bool = false,
    results: [ops_max]Result = undefined,
};
var records: []Record = &.{};
var shared_buf: []u8 = &.{};

fn body(env: *Env) !void {
    if (env.iteration >= records.len) return;
    const record = &records[env.iteration];
    var ops: [ops_max]Op = undefined;
    generate(env.seed, &ops);
    record.seed = env.seed;
    record.started = true;
    run(shared_buf, &ops, &record.results);
    record.ran = true;
}

fn show(ops: []const Op, real: []const Result) void {
    for (ops, real, 0..) |o, r, k| {
        if (r.skipped) continue;
        std.debug.print("  {d}: {s} slot={d} ({s}) other={d} size={d} how={d} bits={x} -> {d} (digest {x})", .{ k, @tagName(o.kind), r.on, @tagName(r.is), o.other, io_sizes[o.size], o.how, o.bits, r.rc, r.digest });
        if (o.kind == .epoll_wait) std.debug.print(" level {any} edge {any}", .{ r.level, r.edge });
        std.debug.print("\n", .{});
    }
}

test "system-call mode: random sequences of calls on pipes, pairs, eventfds, timerfds and epoll sets answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // The kernel raises it for a write no one can read.
    var old: std.posix.Sigaction = undefined;
    std.posix.sigaction(.PIPE, &.{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 }, &old);
    defer std.posix.sigaction(.PIPE, &old, null);

    records = try gpa.alloc(Record, sequences);
    defer gpa.free(records);
    @memset(records, .{});
    shared_buf = try gpa.alloc(u8, buf_bytes);
    defer gpa.free(shared_buf);

    var ops: [ops_max]Op = undefined;
    var real: [ops_max]Result = undefined;
    tardis.check(gpa, body, .{
        .iterations = sequences,
        .mode = .syscalls,
        .swarm = false,
        .leak_check = false,
        .shrink = false,
        .determinism_check_every = 0,
        .faults = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0 },
    }) catch |err| {
        for (records) |*record| if (record.started and !record.ran) {
            generate(record.seed, &ops);
            run(shared_buf, &ops, &real);
            std.debug.print("the simulator did not finish seed 0x{x}; the kernel ran it so:\n", .{record.seed});
            show(&ops, &real);
            break;
        };
        return err;
    };

    var compared: usize = 0;
    var full: usize = 0;
    var resets: usize = 0;
    // The first of each difference, not only the first: one run tells all.
    var seen: [12]u64 = undefined;
    var different: usize = 0;
    for (records, 0..) |*record, sequence| {
        if (!record.ran) continue;
        generate(record.seed, &ops);
        run(shared_buf, &ops, &real);
        for (&real, &record.results, 0..) |*want, *got, i| {
            full += @intFromBool(want.is == .pipe_write and want.rc == -11);
            resets += @intFromBool(want.rc == -104);
            if (want.agrees(got, ops[i])) continue;
            const key = hash(std.mem.asBytes(&[4]u64{ @backingInt(ops[i].kind), @backingInt(want.is), @bitCast(@as(i64, @min(want.rc, 1))), @bitCast(@as(i64, @min(got.rc, 1))) }));
            if (std.mem.findScalar(u64, seen[0..@min(different, seen.len)], key) != null) break;
            if (different < seen.len) {
                seen[different] = key;
                std.debug.print("sequence {d} (seed 0x{x}), call {d} on {s}: the kernel gave\n    {any}\n  the simulator\n    {any}\n", .{ sequence, record.seed, i, @tagName(want.is), want.*, got.* });
                show(ops[0 .. i + 1], real[0 .. i + 1]);
            }
            different += 1;
            // What follows a difference differs with it.
            break;
        }
        compared += 1;
    }
    try testing.expectEqual(@as(usize, sequences), compared);
    if (different > 0) return error.SimulatorDisagreesWithKernel;
    // What is rare must not silently stop happening.
    try testing.expect(full >= 20 and resets >= 20);
}

/// A connection its listener never accepted: what the client then sees.
fn unaccepted(out: *[5]isize) void {
    // An abstract name.
    const name = "\x01\x00\x00tardis-unaccepted";
    const listener: usize = @intCast(sys(.socket, 1, 1, 0, 0));
    const client: usize = @intCast(sys(.socket, 1, 1, 0, 0));
    out.* = @splat(-9999);
    if (sys(.bind, listener, @intFromPtr(name), name.len, 0) != 0 or sys(.listen, listener, 4, 0, 0) != 0) return;
    out[0] = sys(.connect, client, @intFromPtr(name), name.len, 0);
    _ = sys(.close, listener, 0, 0, 0);
    var byte: [1]u8 = .{0};
    out[1] = @intCast(pollMask(client));
    out[2] = sys6(.sendto, client, @intFromPtr(&byte), 1, msg_nosignal, 0, 0);
    out[3] = sys(.read, client, @intFromPtr(&byte), 1, 0);
    out[4] = sys(.read, client, @intFromPtr(&byte), 1, 0);
    _ = sys(.close, client, 0, 0, 0);
}

var unaccepted_simulated: [5]isize = undefined;

fn unacceptedBody(_: *Env) !void {
    unaccepted(&unaccepted_simulated);
}

test "system-call mode: a listener that closes resets the connections it did not accept, as the Linux kernel does" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, unacceptedBody, .{ .iterations = 5, .mode = .syscalls });
    var real: [5]isize = undefined;
    unaccepted(&real);
    try testing.expectEqual(real, unaccepted_simulated);
    try testing.expectEqual(@as(isize, -104), real[3]); // ECONNRESET, once
    try testing.expectEqual(@as(isize, 0), real[4]);
}

// --- calls that wait ---------------------------------------------------------------
//
// The random sequences never wait. These do, in several tasks, and are not
// run on the kernel here: what they expect of a reset, a bad vector, a
// failed write's edge and changed vectors was seen on Linux 6.18 when they
// were written. All but the last were found by review (revision 198).

fn newPair(comptime how: enum { pipe, sockets }, flags: usize) ![2]usize {
    var two: [2]i32 = undefined;
    const rc = if (how == .pipe) sys(.pipe2, @intFromPtr(&two), flags, 0, 0) else sys(.socketpair, 1, 1 | flags, 0, @intFromPtr(&two));
    if (rc != 0) return error.NoDescriptors;
    return .{ @intCast(two[0]), @intCast(two[1]) };
}

fn sleepMs(n: i64) void {
    const ts = [2]i64{ 0, n * std.time.ns_per_ms };
    _ = sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
}

fn closeBoth(p: [2]usize) void {
    for (p) |fd| _ = sys(.close, fd, 0, 0, 0);
}

const filler: [80_000]u8 = @splat('b');

fn writesFiller(fd: usize, n: usize) isize {
    return sys(.write, fd, @intFromPtr(&filler), n, 0);
}

fn drains(fd: usize, n: usize) usize {
    var b: [8192]u8 = undefined;
    var got: usize = 0;
    while (got < n) {
        const rc = sys(.read, fd, @intFromPtr(&b), b.len, 0);
        if (rc <= 0) break;
        got += @intCast(rc);
    }
    return got;
}

/// Two writers, each to a full pipe of its own, woke each other for ever.
fn twoWriters(env: *Env) !void {
    const p = try newPair(.pipe, 0);
    defer closeBoth(p);
    const q = try newPair(.pipe, 0);
    defer closeBoth(q);
    var a = try env.io.concurrent(writesFiller, .{ p[1], 80_000 });
    var b = try env.io.concurrent(writesFiller, .{ q[1], 80_000 });
    sleepMs(5);
    try testing.expectEqual(@as(usize, 80_000), drains(p[0], 80_000));
    try testing.expectEqual(@as(usize, 80_000), drains(q[0], 80_000));
    try testing.expectEqual(@as(isize, 80_000), a.await(env.io));
    try testing.expectEqual(@as(isize, 80_000), b.await(env.io));
}

/// A sender that waits when the other end closes with bytes unread.
fn waitingSender(env: *Env) !void {
    const p = try newPair(.sockets, 0);
    while (sys6(.sendto, p[0], @intFromPtr(&filler), 4096, 0x4040, 0, 0) > 0) {}
    var a = try env.io.concurrent(writesFiller, .{ p[0], 1 });
    sleepMs(5);
    _ = sys(.close, p[1], 0, 0, 0);
    try testing.expectEqual(@as(isize, -104), a.await(env.io));
    var b: [1]u8 = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.read, p[0], @intFromPtr(&b), 1, 0));
    _ = sys(.close, p[0], 0, 0, 0);
}

const Mmsghdr = extern struct { header: Msghdr, len: u32 = 0, pad: u32 = 0 };

/// `recvmmsg` says the error first; the byte is there after.
fn manyMessagesAfterReset(_: *Env) !void {
    const p = try newPair(.sockets, 0);
    _ = writesFiller(p[0], 1);
    _ = writesFiller(p[1], 1);
    _ = sys(.close, p[0], 0, 0, 0);
    var b: [2]u8 = undefined;
    var iov = [2]Iovec{ .{ .base = @intFromPtr(&b), .len = 1 }, .{ .base = @intFromPtr(&b) + 1, .len = 1 } };
    var m = [2]Mmsghdr{ .{ .header = .{ .iov = @intFromPtr(&iov[0]), .iovlen = 1 } }, .{ .header = .{ .iov = @intFromPtr(&iov[1]), .iovlen = 1 } } };
    try testing.expectEqual(@as(isize, -104), sys6(.recvmmsg, p[1], @intFromPtr(&m), 2, 0, 0, 0));
    try testing.expectEqual(@as(isize, 1), sys(.read, p[1], @intFromPtr(&b), 1, 0));
    try testing.expectEqual(@as(isize, 0), sys(.read, p[1], @intFromPtr(&b), 1, 0));
    _ = sys(.close, p[1], 0, 0, 0);
}

fn closes(fd: usize) void {
    _ = sys(.close, fd, 0, 0, 0);
}

/// A socket closed while a `sendmsg` on it takes the descriptors it
/// passes: its bytes went to another pipe.
fn closedWhileSending(env: *Env) !void {
    const bystander = try newPair(.pipe, o_nonblock);
    defer closeBoth(bystander);
    const p = try newPair(.sockets, o_nonblock);
    var a = try env.io.concurrent(closes, .{p[0]});
    const r: i32 = @intCast(bystander[0]);
    var control: Control = .{ .len = 24, .level = 1, .type = 1, .fds = .{ r, r, -1, -1 } };
    var iov = [1]Iovec{.{ .base = @intFromPtr(&filler), .len = 10 }};
    const m: Msghdr = .{ .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&control), .controllen = 24 };
    const rc = sys(.sendmsg, p[0], @intFromPtr(&m), msg_nosignal, 0);
    try testing.expect(rc == 10 or rc == -9);
    a.await(env.io);
    var n: i32 = -1;
    _ = sys(.ioctl, bystander[0], 0x541B, @intFromPtr(&n), 0);
    try testing.expectEqual(@as(i32, 0), n);
    _ = sys(.close, p[1], 0, 0, 0);
}

/// The pages before a vector that points nowhere are written.
fn badVector(_: *Env) !void {
    const p = try newPair(.pipe, o_nonblock);
    defer closeBoth(p);
    var iov = [2]Iovec{ .{ .base = @intFromPtr(&filler), .len = 5000 }, .{ .base = 0, .len = 100 } };
    try testing.expectEqual(@as(isize, 4096), sys(.writev, p[1], @intFromPtr(&iov), 2, 0));
    iov[0].len = 10;
    try testing.expectEqual(@as(isize, -14), sys(.writev, p[1], @intFromPtr(&iov), 2, 0));
    try testing.expectEqual(@as(usize, 4096), drains(p[0], 5000));
}

fn writesLate(fd: usize) isize {
    sleepMs(5);
    return writesFiller(fd, 1);
}

/// A write that finds the pipe full wakes who waits for an edge at its
/// other end: here nothing else would.
fn edgeOfFailedWrite(env: *Env) !void {
    const p = try newPair(.pipe, o_nonblock);
    defer closeBoth(p);
    const set: usize = @intCast(sys(.epoll_create1, 0, 0, 0, 0));
    defer _ = sys(.close, set, 0, 0, 0);
    const ev: EpollEvent = .{ .events = 1 | (1 << 31), .data = 7 };
    try testing.expectEqual(@as(isize, 0), sys(.epoll_ctl, set, 1, p[0], @intFromPtr(&ev)));
    try testing.expectEqual(@as(isize, 65536), writesFiller(p[1], 65536));
    var out: EpollEvent = undefined;
    try testing.expectEqual(@as(isize, 1), sys6(.epoll_pwait, set, @intFromPtr(&out), 1, 0, 0, 8));
    var a = try env.io.concurrent(writesLate, .{p[1]});
    try testing.expectEqual(@as(isize, 1), sys6(.epoll_pwait, set, @intFromPtr(&out), 1, 0xffff_ffff, 0, 8));
    try testing.expectEqual(@as(isize, -11), a.await(env.io));
}

fn writesVectors(fd: usize, iov: *[2]Iovec) isize {
    return sys(.writev, fd, @intFromPtr(iov), 2, 0);
}

/// The vectors are the program's again once the call has begun.
fn vectorsChanged(env: *Env) !void {
    const p = try newPair(.pipe, 0);
    defer closeBoth(p);
    var iov: [2]Iovec = .{ .{ .base = @intFromPtr(&filler), .len = 70_000 }, .{ .base = @intFromPtr(&filler), .len = 10_000 } };
    var a = try env.io.concurrent(writesVectors, .{ p[1], &iov });
    sleepMs(5);
    for (&iov) |*v| v.len = 1;
    try testing.expectEqual(@as(usize, 80_000), drains(p[0], 80_000));
    try testing.expectEqual(@as(isize, 80_000), a.await(env.io));
}

const stream_bytes = 200_000;

fn streamByte(i: usize) u8 {
    return @truncate(i *% 7 +% i / 251);
}

/// Writes the stream in pieces of any size, then closes its end.
fn writesStream(fd: usize, seed: u64, block: []u8) usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var done: usize = 0;
    while (done < stream_bytes) {
        const most: usize = ([4]usize{ 10, 4096, 9000, block.len })[r.uintLessThan(usize, 4)];
        const n = @min(stream_bytes - done, 1 + r.uintLessThan(usize, most));
        for (block[0..n], done..) |*b, i| b.* = streamByte(i);
        var iov = [2]Iovec{ .{ .base = @intFromPtr(block.ptr), .len = n / 3 }, .{ .base = @intFromPtr(block.ptr) + n / 3, .len = n - n / 3 } };
        if (sys(.writev, fd, @intFromPtr(&iov), 2, 0) != n) break;
        done += n;
    }
    closes(fd);
    return done;
}

fn streams(env: *Env) !void {
    const sockets = env.seed & 1 == 0;
    const p = if (sockets) try newPair(.sockets, 0) else try newPair(.pipe, 0);
    const out = try gpa.alloc(u8, 80_000);
    defer gpa.free(out);
    const in = try gpa.alloc(u8, 80_000);
    defer gpa.free(in);
    var a = try env.io.concurrent(writesStream, .{ p[1], env.seed, out });
    var prng: std.Random.DefaultPrng = .init(env.seed ^ 99);
    const r = prng.random();
    var at: usize = 0;
    while (true) {
        const n = 1 + r.uintLessThan(usize, if (r.boolean()) 100 else in.len);
        var iov = [2]Iovec{ .{ .base = @intFromPtr(in.ptr), .len = n / 2 }, .{ .base = @intFromPtr(in.ptr) + n / 2, .len = n - n / 2 } };
        const all = sockets and r.boolean();
        const m: Msghdr = .{ .iov = @intFromPtr(&iov), .iovlen = 2 };
        const rc = if (all) sys(.recvmsg, p[0], @intFromPtr(&m), 0x100, 0) else sys(.readv, p[0], @intFromPtr(&iov), 2, 0);
        if (rc == 0) break;
        try testing.expect(rc > 0);
        const got: usize = @intCast(rc);
        // `MSG_WAITALL` is short only at the end.
        try testing.expect(!all or got == n or at + got == stream_bytes);
        for (in[0..got], at..) |b, i| try testing.expectEqual(streamByte(i), b);
        at += got;
        if (r.uintLessThan(u8, 4) == 0) sleepMs(1);
    }
    try testing.expectEqual(@as(usize, stream_bytes), at);
    try testing.expectEqual(@as(usize, stream_bytes), a.await(env.io));
    closes(p[0]);
}

test "system-call mode: calls that wait on pipes, pairs and epoll sets answer as Linux's, and do not wake each other for ever" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    inline for (.{ twoWriters, waitingSender, manyMessagesAfterReset, closedWhileSending, badVector, edgeOfFailedWrite, vectorsChanged, streams }) |scenario| {
        try tardis.check(gpa, scenario, .{ .iterations = 60, .mode = .syscalls, .swarm = false });
    }
}

// --- futexes ---------------------------------------------------------------------

const futex_words = 4;

/// One futex call, or a store to a word.
const FutexOp = struct { cmd: u8, word: u8, other: u8, val: u32, val2: u32, val3: u32, time: u8, value: u8 };

const FutexResult = struct { rc: isize = 0, words: [futex_words]u32 = @splat(0) };

fn futexGenerate(seed: u64, ops: []FutexOp) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const counts = [_]u32{ 0, 1, 2, std.math.maxInt(u32), 1 << 31 };
    for (ops) |*op| op.* = .{
        .cmd = r.uintLessThan(u8, 11),
        .word = r.uintLessThan(u8, futex_words),
        .other = r.uintLessThan(u8, futex_words),
        .val = counts[r.uintLessThan(usize, counts.len)],
        .val2 = counts[r.uintLessThan(usize, counts.len)],
        // `FUTEX_WAKE_OP`'s operation, or a value or a bitset.
        .val3 = if (r.boolean()) r.uintLessThan(u32, 3) else r.int(u32),
        .time = r.int(u8),
        .value = r.uintLessThan(u8, 4),
    };
}

fn ownTid() u32 {
    return @intCast(sys(.gettid, 0, 0, 0, 0));
}

/// The calls no other thread is needed for: nobody wakes a wait here, so
/// each has a time, already past or a microsecond off.
fn futexRun(ops: []const FutexOp, out: []FutexResult) void {
    var words: [futex_words]u32 align(16) = @splat(0);
    const tid = ownTid();
    for (ops, out) |op, *res| {
        res.* = .{};
        const private: usize = if (op.time & 0x80 == 0) 128 else 0;
        const at = @intFromPtr(&words[op.word]);
        const off = if (op.time & 0x70 == 0x70) at + 1 else at; // not aligned
        const at2 = @intFromPtr(&words[op.other]);
        var ts = [2]i64{ 0, 1000 };
        if (op.time & 15 == 15) ts[1] = 1_000_000_000; // refused
        if (op.time & 15 == 14) ts[0] = -1;
        const held = words[op.word];
        res.rc = switch (op.cmd) {
            0 => blk: {
                // A value a program would put there; 3 is its own number.
                @atomicStore(u32, &words[op.word], if (op.value == 3) tid else op.value, .seq_cst);
                break :blk 0;
            },
            // FUTEX_WAIT, for what the word holds and for something else.
            1 => sys6(.futex, off, 0 | private, if (op.value == 0) held +% 1 else held, @intFromPtr(&ts), 0, 0),
            // FUTEX_WAIT_BITSET, until a time long past.
            2 => sys6(.futex, off, 9 | private | (op.time & 1) * @as(usize, 256), if (op.value == 0) held +% 1 else held, @intFromPtr(&ts), 0, op.val3 & 1),
            3 => sys6(.futex, off, 1 | private, op.val, 0, 0, 0), // FUTEX_WAKE
            4 => sys6(.futex, off, 10 | private, op.val, 0, 0, op.val3 & 1), // FUTEX_WAKE_BITSET
            5 => sys6(.futex, off, 3 | private, op.val, op.val2, at2, 0), // FUTEX_REQUEUE
            6 => sys6(.futex, off, 4 | private, op.val, op.val2, at2, if (op.value == 0) held +% 1 else held), // FUTEX_CMP_REQUEUE
            7 => sys6(.futex, off, 5 | private, op.val, op.val2, at2, op.val3), // FUTEX_WAKE_OP
            // FUTEX_LOCK_PI, until a time long past; FUTEX_TRYLOCK_PI;
            // FUTEX_UNLOCK_PI. Thread 1 or 2 may be another process, which
            // the simulator does not know.
            8, 9, 10 => blk: {
                const owner = held & 0x3fff_ffff;
                if (owner != 0 and owner != tid) break :blk 0;
                break :blk sys6(.futex, off, @as(usize, switch (op.cmd) {
                    8 => 6,
                    9 => 8,
                    else => 7,
                }) | private, 0, if (op.cmd == 8) @intFromPtr(&ts) else 0, 0, 0);
            },
            else => unreachable,
        };
        res.words = words;
        // The thread's number is the kernel's to choose.
        for (&res.words) |*w| if (w.* & 0x3fff_ffff == tid) {
            w.* = (w.* & 0xc000_0000) | 3;
        };
    }
}

const futex_ops_max = 24;
const FutexRecord = struct { seed: u64 = 0, ran: bool = false, results: [futex_ops_max]FutexResult = undefined };
var futex_records: []FutexRecord = &.{};

fn futexBody(env: *Env) !void {
    if (env.iteration >= futex_records.len) return;
    const record = &futex_records[env.iteration];
    var ops: [futex_ops_max]FutexOp = undefined;
    futexGenerate(env.seed, &ops);
    record.seed = env.seed;
    futexRun(&ops, &record.results);
    record.ran = true;
}

test "system-call mode: random futex calls of one thread answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    futex_records = try gpa.alloc(FutexRecord, sequences);
    defer gpa.free(futex_records);
    @memset(futex_records, .{});
    try tardis.check(gpa, futexBody, .{
        .iterations = sequences,
        .mode = .syscalls,
        .swarm = false,
        .leak_check = false,
        .shrink = false,
        .determinism_check_every = 0,
        .faults = .{ .spurious_wakeup_ppm = 0 },
    });

    var ops: [futex_ops_max]FutexOp = undefined;
    var real: [futex_ops_max]FutexResult = undefined;
    var seen: [12]u64 = undefined;
    var different: usize = 0;
    var compared: usize = 0;
    for (futex_records) |*record| {
        if (!record.ran) continue;
        futexGenerate(record.seed, &ops);
        futexRun(&ops, &real);
        for (&real, &record.results, 0..) |*want, *got, i| {
            if (std.meta.eql(want.*, got.*)) continue;
            const key = hash(std.mem.asBytes(&[3]i64{ ops[i].cmd, @min(want.rc, 1), @min(got.rc, 1) }));
            if (std.mem.findScalar(u64, seen[0..@min(different, seen.len)], key) != null) break;
            if (different < seen.len) {
                seen[different] = key;
                std.debug.print("seed 0x{x}, call {d}: the kernel gave {any}\n  the simulator {any}\n", .{ record.seed, i, want.*, got.* });
                for (ops[0 .. i + 1], real[0 .. i + 1], 0..) |o, w, k| std.debug.print("    {d}: {any} -> {any}\n", .{ k, o, w });
            }
            different += 1;
            break;
        }
        compared += 1;
    }
    try testing.expectEqual(@as(usize, sequences), compared);
    if (different > 0) return error.SimulatorDisagreesWithKernel;
}
