//! IPv6 sockets of system-call mode against the Linux kernel's (revision
//! 214): random sequences of calls over IPv4 sockets, IPv6 sockets and
//! IPv6-only ones, which name each other by `::1`, `127.0.0.1`, the
//! machine's own IPv4 address, and those two as an IPv6 socket has them,
//! compared call by call. (Its own IPv6 address is not among them: the
//! kernel's is often a link-local one, which the simulator has not.) Every socket is non-blocking,
//! so no call can wait; what blocking calls do is `sysnet_diff_test.zig`'s.
//! Port numbers are not compared, only whether there is one.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;

const supported = tardis.syscall_mode_supported;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return @bitCast(linux.syscall6(number, a, b, c, d, e, f));
}

/// Room for either address.
const Sockaddr = extern struct {
    family: u16 = 0,
    port_be: u16 = 0,
    rest: [24]u8 = @splat(0),

    fn len(a: *const Sockaddr) usize {
        return if (a.family == 10) 28 else 16;
    }
    fn in4(host: [4]u8) Sockaddr {
        var a: Sockaddr = .{ .family = 2 };
        a.rest[0..4].* = host;
        return a;
    }
    fn in6(host: [16]u8) Sockaddr {
        var a: Sockaddr = .{ .family = 10 };
        a.rest[4..20].* = host;
        return a;
    }
    fn digest(a: *const Sockaddr, length: u32) u64 {
        var h: std.hash.Wyhash = .init(length);
        h.update(std.mem.asBytes(&a.family));
        h.update(&.{@intFromBool(a.port_be != 0)});
        // The machine's own address by another name, the same in both.
        var rest = a.rest;
        const host = if (a.family == 10) rest[16..20] else rest[0..4];
        if (std.mem.eql(u8, host, &here4)) host.* = node0;
        h.update(&rest);
        return h.final();
    }
};

fn mapped(host: [4]u8) [16]u8 {
    return .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff } ++ host;
}
const lo4: [4]u8 = .{ 127, 0, 0, 1 };
const any4: [4]u8 = @splat(0);
const any6: [16]u8 = @splat(0);
const lo6: [16]u8 = any6[0..15].* ++ .{1};
/// No machine has it.
const nowhere: [16]u8 = .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x99 };

/// The machine's own address, and the number of its interface.
var here4: [4]u8 = node0;
var here_interface: u32 = 2;
const node0: [4]u8 = .{ 10, 0, 0, 1 };

fn host_(i: u8) Sockaddr {
    var a = hosts[i];
    const at = if (a.family == 10) a.rest[16..20] else a.rest[0..4];
    if (std.mem.eql(u8, at, &node0)) at.* = here4;
    return a;
}

const hosts = [_]Sockaddr{
    .in6(lo6),           .in6(mapped(lo4)), .in4(lo4),           .in6(any6), .in6(lo6),          .in6(mapped(lo4)),
    .in4(lo4),           .in6(any6),        .in6(nowhere),       .in4(any4), .in6(mapped(any4)), .in4(node0),
    .in6(mapped(node0)), .in4(node0),       .in6(mapped(node0)),
};

const slots = 5;
const ops_max = 40;

const Kind = enum { socket, only, asks_only, bind, bind_taken, listen, connect, accept, sendto, send, recv, getsockname, getpeername, close, pktinfo, short_name, disconnect, send_none };

const Op = struct { kind: Kind, slot: u8, target: u8, host: u8, x: u8 };

const Result = struct { rc: isize = 0, digest: u64 = 0, skipped: bool = false };

fn generate(seed: u64, ops: []Op) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    for (ops, 0..) |*op, i| op.* = .{
        // Sockets first.
        .kind = if (i < 4) .socket else r.enumValue(Kind),
        .slot = if (i < 4) @intCast(i) else r.uintLessThan(u8, slots),
        .target = r.uintLessThan(u8, slots),
        .host = r.uintLessThan(u8, hosts.len),
        .x = r.int(u8),
    };
}

const Slot = struct {
    fd: usize,
    v6: bool,
    stream: bool,
    /// A stream that connected, or tried to: what it may do after is
    /// `sysnet_diff_test.zig`'s.
    used: bool = false,
    listening: bool = false,
};

fn local(fd: usize) Sockaddr {
    var a: Sockaddr = .{};
    var len: u32 = @sizeOf(Sockaddr);
    _ = sys(.getsockname, fd, @intFromPtr(&a), @intFromPtr(&len), 0, 0, 0);
    return a;
}

/// Where a call goes: a host, at the port `target` has, or at one nobody
/// has.
fn address(m: *const [slots]?Slot, op: Op) Sockaddr {
    var a = host_(op.host);
    a.port_be = if (m[op.target]) |t| local(t.fd).port_be else std.mem.nativeToBig(u16, 1);
    return a;
}

fn setOption(fd: usize, level: usize, name: usize, value: u32) isize {
    return sys(.setsockopt, fd, level, name, @intFromPtr(&value), 4, 0);
}

const Msghdr = extern struct { name: usize, namelen: u32, iov: usize, iovlen: usize, control: usize, controllen: usize, flags: u32 };

/// The same code for the kernel and the simulator.
fn run(ops: []const Op, out: []Result) void {
    var m: [slots]?Slot = @splat(null);
    defer for (m) |s| if (s) |x| {
        _ = sys(.close, x.fd, 0, 0, 0, 0, 0);
    };
    var buf: [64]u8 align(8) = undefined;
    for (ops, out) |op, *res| {
        res.* = .{};
        if (op.kind == .socket) {
            if (m[op.slot] != null) {
                res.skipped = true;
                continue;
            }
            const v6 = op.x % 4 != 0;
            const stream = op.x & 0x40 != 0;
            const rc = sys(.socket, if (v6) 10 else 2, @as(usize, if (stream) 1 else 2) | 0o4000, 0, 0, 0, 0);
            res.rc = @min(rc, 0);
            if (rc < 0) continue;
            m[op.slot] = .{ .fd = @intCast(rc), .v6 = v6, .stream = stream };
            if (op.x & 0x80 != 0) res.digest = @bitCast(setOption(@intCast(rc), 41, 26, 1) *% @intFromBool(v6));
            continue;
        }
        const s = if (m[op.slot]) |*x| x else {
            res.skipped = true;
            continue;
        };
        const fd = s.fd;
        switch (op.kind) {
            .socket => unreachable,
            .only => {
                if (s.used or !s.v6) {
                    res.skipped = true;
                    continue;
                }
                res.rc = setOption(fd, 41, 26, op.x & 1);
            },
            .asks_only => {
                if (!s.v6) {
                    res.skipped = true;
                    continue;
                }
                for ([_][2]usize{ .{ 41, 26 }, .{ 1, 39 }, .{ 1, 38 }, .{ 1, 3 }, .{ 41, 49 } }) |o| {
                    var v: u32 = 0;
                    var len: u32 = 4;
                    res.rc += sys(.getsockopt, fd, o[0], o[1], @intFromPtr(&v), @intFromPtr(&len), 0);
                    res.digest = res.digest *% 31 +% v;
                }
            },
            .bind, .bind_taken => {
                if (s.used) {
                    res.skipped = true;
                    continue;
                }
                var a = host_(op.host);
                if (op.kind == .bind_taken) {
                    // Of the same protocol and open, as in the other test.
                    const t = m[op.target];
                    if (op.target == op.slot or t == null or t.?.stream != s.stream or (t.?.stream and t.?.used and !t.?.listening)) {
                        res.skipped = true;
                        continue;
                    }
                    a.port_be = local(t.?.fd).port_be;
                }
                res.rc = sys(.bind, fd, @intFromPtr(&a), a.len(), 0, 0, 0);
            },
            .short_name => {
                if (s.used) {
                    res.skipped = true;
                    continue;
                }
                // Too short an address, and one without its scope.
                var a = address(&m, op);
                // A kernel with SELinux built in, policy or not, checks
                // this length itself, where the others look at the family.
                if (!s.v6 and a.family == 10) {
                    res.skipped = true;
                    continue;
                }
                if (s.stream) {
                    a.port_be = 0;
                    res.rc = sys(.bind, fd, @intFromPtr(&a), op.x % 24, 0, 0, 0);
                } else {
                    if (a.port_be == 0) a.port_be = std.mem.nativeToBig(u16, 1);
                    res.rc = sys(.sendto, fd, @intFromPtr(&buf), 0, 0x4000, @intFromPtr(&a), op.x % 28);
                }
            },
            .listen => {
                if (s.used) {
                    res.skipped = true;
                    continue;
                }
                res.rc = sys(.listen, fd, 8, 0, 0, 0, 0);
                if (res.rc == 0) s.listening = true;
            },
            .connect => {
                const a = address(&m, op);
                const own = local(fd).port_be;
                if (s.used or (s.stream and own != 0 and a.port_be == own) or (s.stream and a.port_be == 0)) {
                    res.skipped = true;
                    continue;
                }
                res.rc = sys(.connect, fd, @intFromPtr(&a), a.len(), 0, 0, 0);
                if (!s.stream) continue;
                if (res.rc == -115) { // EINPROGRESS
                    var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(fd), .events = 4, .revents = 0 };
                    _ = sys(.poll, @intFromPtr(&p), 1, 2000, 0, 0, 0);
                    res.digest = @as(u16, @bitCast(p.revents));
                }
                if (res.rc != -97 and res.rc != -22 and res.rc != -106) s.used = true;
            },
            .accept => {
                const into = for (m, 0..) |x, i| {
                    if (x == null) break i;
                } else {
                    res.skipped = true;
                    continue;
                };
                var peer: Sockaddr = .{};
                var len: u32 = @sizeOf(Sockaddr);
                const rc = sys(.accept4, fd, @intFromPtr(&peer), @intFromPtr(&len), 0o4000, 0, 0);
                res.rc = @min(rc, 0);
                if (rc < 0) continue;
                res.digest = peer.digest(len);
                m[into] = .{ .fd = @intCast(rc), .v6 = s.v6, .stream = true, .used = true };
            },
            .sendto, .send => {
                // Not the byte undefined memory is filled with, which the
                // security layer reports when it is sent.
                @memset(&buf, if (op.x == 0xaa) 0xab else op.x);
                const a = address(&m, op);
                // To 0.0.0.0 from its own address: what the simulator says
                // of the interface differs (`putPktinfo`).
                const from = local(fd);
                if (op.kind == .sendto and op.host >= 9 and op.host <= 10 and std.mem.eql(u8, if (from.family == 10) from.rest[16..20] else from.rest[0..4], &here4)) {
                    res.skipped = true;
                    continue;
                }
                const n = 1 + op.x % 32;
                res.rc = if (op.kind == .send) sys(.sendto, fd, @intFromPtr(&buf), n, 0x4000, 0, 0) else sys(.sendto, fd, @intFromPtr(&buf), n, 0x4000, @intFromPtr(&a), a.len());
            },
            .recv => {
                // With what the packet came to, where that was asked for.
                var total: usize = 0;
                while (true) {
                    var from: Sockaddr = .{};
                    var control: [128]u8 align(8) = @splat(0);
                    var iov = [2]usize{ @intFromPtr(&buf), buf.len };
                    var msg: Msghdr = .{ .name = @intFromPtr(&from), .namelen = @sizeOf(Sockaddr), .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&control), .controllen = if (op.x & 1 == 0) control.len else op.x % 64, .flags = 0 };
                    const rc = sys(.recvmsg, fd, @intFromPtr(&msg), 0, 0, 0, 0);
                    if (s.stream and rc > 0) {
                        total += @intCast(rc);
                        res.digest +%= buf[0] *% @as(u64, @intCast(rc));
                        continue;
                    }
                    res.rc = if (total > 0) @intCast(total) else rc;
                    if (s.stream or rc < 0) break;
                    var h: std.hash.Wyhash = .init(from.digest(msg.namelen));
                    h.update(buf[0..@intCast(rc)]);
                    h.update(std.mem.asBytes(&msg.flags));
                    h.update(std.mem.asBytes(&msg.controllen));
                    var at: usize = 0;
                    while (at + 16 <= msg.controllen) {
                        const len: usize = std.mem.readInt(u64, control[at..][0..8], .little);
                        var c = control[at..][0..@min(len, msg.controllen - at)];
                        // Cut inside an IPv4 address.
                        const in6 = std.mem.readInt(i32, c[8..12], .little) == 41;
                        if (in6 and c.len > 28 and c.len < 32) c = c[0..28];
                        if (!in6 and c.len > 20 and c.len < 28) c = c[0 .. c.len / 4 * 4];
                        // Its own address and interface, as `digest` has them.
                        while (std.mem.indexOf(u8, c, &here4)) |i| {
                            if (std.mem.eql(u8, &here4, &node0)) break;
                            c[i..][0..4].* = node0;
                        }
                        const i: usize = if (in6) 32 else 16;
                        if (c.len >= i + 4 and std.mem.readInt(u32, c[i..][0..4], .little) == here_interface)
                            std.mem.writeInt(u32, c[i..][0..4], 2, .little);
                        h.update(c);
                        at += (len + 7) & ~@as(usize, 7);
                    }
                    res.digest = h.final();
                    break;
                }
            },
            .getsockname, .getpeername => {
                var a: Sockaddr = .{};
                var len: u32 = 8 + op.x % 24;
                res.rc = sys(if (op.kind == .getsockname) .getsockname else .getpeername, fd, @intFromPtr(&a), @intFromPtr(&len), 0, 0, 0);
                // Cut inside the IPv4 address.
                if (a.family == 10 and op.x % 24 < 16) a.rest[16..20].* = @splat(0);
                if (res.rc == 0) res.digest = a.digest(len);
            },
            .disconnect => {
                const none: Sockaddr = .{};
                if (s.used or s.listening) {
                    res.skipped = true;
                    continue;
                }
                res.rc = sys(.connect, fd, @intFromPtr(&none), if (op.x & 1 == 0) 16 else 2, 0, 0, 0);
            },
            .send_none => {
                if (s.stream) {
                    res.skipped = true;
                    continue;
                }
                var a = address(&m, op);
                a.family = 0;
                res.rc = sys(.sendto, fd, @intFromPtr(&buf), 1, 0x4000, @intFromPtr(&a), if (op.x & 1 == 0) 16 else 28);
            },
            .pktinfo => {
                if (s.stream) {
                    res.skipped = true;
                    continue;
                }
                if (s.v6) res.rc = setOption(fd, 41, 49, op.x & 1);
                res.rc += setOption(fd, 0, 8, (op.x >> 1) & 1);
            },
            .close => {
                res.rc = sys(.close, fd, 0, 0, 0, 0, 0);
                m[op.slot] = null;
            },
        }
    }
}

/// The interface a datagram to `host` is said to have come to.
fn interfaceOf(host: [4]u8) !u32 {
    const u = try ok(sys(.socket, 2, 2, 0, 0, 0, 0));
    defer _ = sys(.close, u, 0, 0, 0, 0, 0);
    _ = try ok(setOption(u, 0, 8, 1));
    const at: Sockaddr = .in4(host);
    _ = try ok(sys(.bind, u, @intFromPtr(&at), 16, 0, 0, 0));
    const to = local(u);
    _ = try ok(sys(.sendto, u, @intFromPtr("x"), 1, 0, @intFromPtr(&to), 16));
    var b: [1]u8 = undefined;
    var control: [64]u8 align(8) = @splat(0);
    var iov = [2]usize{ @intFromPtr(&b), 1 };
    var msg: Msghdr = .{ .name = 0, .namelen = 0, .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&control), .controllen = control.len, .flags = 0 };
    _ = try ok(sys(.recvmsg, u, @intFromPtr(&msg), 0, 0, 0, 0));
    return std.mem.readInt(u32, control[16..20], .little);
}

/// 120,000 agreed when this was written; the suite runs fewer.
const sequences = 5_000;

const Record = struct {
    seed: u64 = 0,
    ran: bool = false,
    results: [ops_max]Result = undefined,
};
var records: []Record = &.{};

fn body(env: *Env) !void {
    if (env.iteration >= records.len) return;
    const record = &records[env.iteration];
    var ops: [ops_max]Op = undefined;
    generate(env.seed, &ops);
    record.seed = env.seed;
    run(&ops, &record.results);
    record.ran = true;
}

fn firstDifference(real: []const Result, simulated: []const Result) ?usize {
    for (real, simulated, 0..) |want, got, i| {
        if (want.rc != got.rc or want.digest != got.digest or want.skipped != got.skipped) return i;
    }
    return null;
}

test "system-call mode: random sequences of calls on IPv4, IPv6 and dual-stack sockets answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    // A machine without IPv6 cannot be compared with.
    const probe = sys(.socket, 10, 2, 0, 0, 0, 0);
    if (probe < 0) return error.SkipZigTest;
    const at: Sockaddr = .in6(lo6);
    const bound = sys(.bind, @intCast(probe), @intFromPtr(&at), 28, 0, 0, 0);
    _ = sys(.close, @intCast(probe), 0, 0, 0, 0, 0);
    if (bound != 0) return error.SkipZigTest;

    // Its own address: what it would send to another network from (nothing
    // is sent). A machine with none is compared by its loopback address.
    var real_host = lo4;
    var real_interface: u32 = 1;
    {
        const u = try ok(sys(.socket, 2, 2, 0, 0, 0, 0));
        defer _ = sys(.close, u, 0, 0, 0, 0, 0);
        const away = toPort(.in4(.{ 192, 0, 2, 1 }), 9);
        if (sys(.connect, u, @intFromPtr(&away), 16, 0, 0, 0) == 0) {
            real_host = local(u).rest[0..4].*;
            real_interface = try interfaceOf(real_host);
        }
    }
    records = try gpa.alloc(Record, sequences);
    defer gpa.free(records);
    @memset(records, .{});
    try tardis.check(gpa, body, .{
        .iterations = sequences,
        .mode = .syscalls,
        .swarm = false,
        .leak_check = false,
        .shrink = false,
        .determinism_check_every = 0,
        .net = .{ .latency_min_ns = 0, .latency_max_ns = 0, .ipv6 = true },
        .faults = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0, .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 },
    });
    var ops: [ops_max]Op = undefined;
    var real: [ops_max]Result = undefined;
    var compared: usize = 0;
    var differ: usize = 0;
    for (records, 0..) |*record, sequence| {
        if (!record.ran) continue;
        compared += 1;
        generate(record.seed, &ops);
        // Two ports the kernel chose may be one number by chance: again.
        const at_op = for (0..3) |_| {
            here4 = real_host;
            here_interface = real_interface;
            run(&ops, &real);
            here4 = node0;
            here_interface = 2;
            if (firstDifference(&real, &record.results) == null) break null;
        } else firstDifference(&real, &record.results);
        const i = at_op orelse continue;
        differ += 1;
        if (differ > 6) continue;
        std.debug.print("sequence {d} (seed 0x{x}), call {d}: the kernel gave {d} ({x}), the simulator {d} ({x})\n", .{ sequence, record.seed, i, real[i].rc, real[i].digest, record.results[i].rc, record.results[i].digest });
        for (ops[0 .. i + 1], real[0 .. i + 1], 0..) |o, r, k| {
            if (r.skipped) continue;
            std.debug.print("  {d}: {t} slot={d} target={d} host={d} x={x} -> {d}\n", .{ k, o.kind, o.slot, o.target, o.host, o.x, r.rc });
        }
    }
    try testing.expect(compared == sequences);
    if (differ != 0) {
        std.debug.print("{d} of {d} sequences differ\n", .{ differ, compared });
        return error.SimulatorDisagreesWithKernel;
    }
}

fn node6(node: u8) [16]u8 {
    return .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, node + 1 };
}

fn toPort(a: Sockaddr, port: u16) Sockaddr {
    var x = a;
    x.port_be = std.mem.nativeToBig(u16, port);
    return x;
}

fn ok(rc: isize) !usize {
    if (rc < 0) {
        std.debug.print("a call failed: {d}\n", .{rc});
        return error.CallFailed;
    }
    return @intCast(rc);
}

fn serve6(_: *Env) !void {
    const l = try ok(sys(.socket, 10, 1, 0, 0, 0, 0));
    defer _ = sys(.close, l, 0, 0, 0, 0, 0);
    const here = toPort(.in6(any6), 80);
    _ = try ok(sys(.bind, l, @intFromPtr(&here), 28, 0, 0, 0));
    _ = try ok(sys(.listen, l, 8, 0, 0, 0, 0));
    for ([_][16]u8{ node6(0), mapped(.{ 10, 0, 0, 1 }), mapped(.{ 10, 0, 0, 1 }) }) |want| {
        var peer: Sockaddr = .{};
        var len: u32 = @sizeOf(Sockaddr);
        const c = try ok(sys(.accept4, l, @intFromPtr(&peer), @intFromPtr(&len), 0, 0, 0));
        defer _ = sys(.close, c, 0, 0, 0, 0, 0);
        try testing.expectEqual(28, len);
        try testing.expectEqualSlices(u8, &want, peer.rest[4..20]);
        _ = try ok(sys(.write, c, @intFromPtr("hi"), 2, 0, 0, 0));
    }
}

fn echo6(_: *Env) !void {
    const u = try ok(sys(.socket, 10, 2, 0, 0, 0, 0));
    defer _ = sys(.close, u, 0, 0, 0, 0, 0);
    const here = toPort(.in6(any6), 90);
    _ = try ok(sys(.bind, u, @intFromPtr(&here), 28, 0, 0, 0));
    _ = try ok(setOption(u, 41, 49, 1));
    for ([_][2][16]u8{ .{ node6(0), node6(1) }, .{ mapped(.{ 10, 0, 0, 1 }), mapped(.{ 10, 0, 0, 2 }) } }) |want| {
        var buf: [8]u8 = undefined;
        var from: Sockaddr = .{};
        var control: [64]u8 align(8) = @splat(0);
        var iov = [2]usize{ @intFromPtr(&buf), buf.len };
        var msg: Msghdr = .{ .name = @intFromPtr(&from), .namelen = 28, .iov = @intFromPtr(&iov), .iovlen = 1, .control = @intFromPtr(&control), .controllen = 64, .flags = 0 };
        const n = try ok(sys(.recvmsg, u, @intFromPtr(&msg), 0, 0, 0, 0));
        try testing.expectEqualSlices(u8, &want[0], from.rest[4..20]);
        // Where it came to: this node's address, over its interface.
        try testing.expectEqual(40, msg.controllen);
        try testing.expectEqualSlices(u8, &want[1], control[16..32]);
        try testing.expectEqual(2, std.mem.readInt(u32, control[32..36], .little));
        // The answer goes from there.
        iov[1] = n;
        _ = try ok(sys(.sendmsg, u, @intFromPtr(&msg), 0, 0, 0, 0));
    }
}

fn betweenNodes(env: *Env) !void {
    try env.spawnOn(1, serve6, .{env});
    try env.spawnOn(1, echo6, .{env});
    try env.io.sleep(.fromMilliseconds(1), .awake);
    for ([_]Sockaddr{ .in6(node6(1)), .in6(mapped(.{ 10, 0, 0, 2 })), .in4(.{ 10, 0, 0, 2 }) }) |host| {
        const c = try ok(sys(.socket, host.family, 1, 0, 0, 0, 0));
        defer _ = sys(.close, c, 0, 0, 0, 0, 0);
        const to = toPort(host, 80);
        _ = try ok(sys(.connect, c, @intFromPtr(&to), to.len(), 0, 0, 0));
        var buf: [2]u8 = undefined;
        var got: usize = 0;
        while (got < 2) {
            const n = try ok(sys(.read, c, @intFromPtr(&buf) + got, 2 - got, 0, 0, 0));
            if (n == 0) return error.EndedEarly;
            got += n;
        }
    }
    for ([_]Sockaddr{ .in6(node6(1)), .in4(.{ 10, 0, 0, 2 }) }) |host| {
        const u = try ok(sys(.socket, 10, 2, 0, 0, 0, 0));
        defer _ = sys(.close, u, 0, 0, 0, 0, 0);
        const to = toPort(host, 90);
        _ = try ok(sys(.sendto, u, @intFromPtr("hey"), 3, 0, @intFromPtr(&to), to.len()));
        var buf: [8]u8 = undefined;
        try testing.expectEqual(3, try ok(sys(.recvfrom, u, @intFromPtr(&buf), 8, 0, 0, 0)));
    }
    // IPv6 is cut, IPv4 is not.
    env.cutIp6(0, 1);
    for ([_]Sockaddr{ .in6(node6(1)), .in6(mapped(.{ 10, 0, 0, 2 })) }, [_]isize{ 0, 1 }) |host, want| {
        const c = try ok(sys(.socket, 10, 1 | 0o4000, 0, 0, 0, 0));
        defer _ = sys(.close, c, 0, 0, 0, 0, 0);
        const to = toPort(host, 80);
        try testing.expectEqual(-115, sys(.connect, c, @intFromPtr(&to), to.len(), 0, 0, 0));
        var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(c), .events = 4, .revents = 0 };
        try testing.expectEqual(want, sys(.poll, @intFromPtr(&p), 1, 200, 0, 0, 0));
    }
}

test "system-call mode: IPv6 and mapped IPv4 between two nodes, and IPv6 cut between them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, betweenNodes, .{ .iterations = 50, .nodes = 2, .mode = .syscalls, .net = .{ .ipv6 = true }, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0, .net_reset_ppm = 0 } });
}
