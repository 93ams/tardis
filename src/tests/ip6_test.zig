//! IPv6 beside IPv4 (`NetOptions.ipv6`, revision 214).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const testing = std.testing;
const Env = tardis.Env;
const ms = std.time.ns_per_ms;

const both: tardis.NetOptions = .{ .ipv6 = true };

fn any6(port: u16) IpAddress {
    return .{ .ip6 = .unspecified(port) };
}
fn any4(port: u16) IpAddress {
    return .{ .ip4 = .unspecified(port) };
}
fn mapped(a: IpAddress) IpAddress {
    return .{ .ip6 = .fromIp4(a.ip4) };
}

/// Accepts until canceled; each answer is a byte.
fn serve(env: *Env, at: IpAddress) !void {
    var server = try at.listen(env.io, .{});
    defer server.deinit(env.io);
    while (true) {
        const s = try server.accept(env.io);
        defer s.close(env.io);
        var w = s.writer(env.io, &.{});
        w.interface.writeAll("x") catch {};
    }
}

fn answers(env: *Env, at: IpAddress) !bool {
    const s = at.connect(env.io, .{ .mode = .stream }) catch |err| switch (err) {
        error.ConnectionRefused => return false,
        else => |e| return e,
    };
    defer s.close(env.io);
    var b: [1]u8 = undefined;
    var r = s.reader(env.io, &.{});
    r.interface.readSliceAll(&b) catch return false;
    return true;
}

test "without the option an IPv6 address is refused, everywhere" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const at = env.address6(0, 80);
            try testing.expectError(error.AddressFamilyUnsupported, at.listen(io, .{}));
            try testing.expectError(error.AddressFamilyUnsupported, at.connect(io, .{ .mode = .stream }));
            try testing.expectError(error.AddressFamilyUnsupported, at.bind(io, .{ .mode = .dgram }));
            const u = try any4(9).bind(io, .{ .mode = .dgram });
            defer u.close(io);
            try testing.expectError(error.AddressFamilyUnsupported, u.send(io, &at, "x"));
        }
    }.run, .{ .iterations = 5 });
}

test "each socket is reached by the addresses it takes, and both ends name each other" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const dual = switch (env.persona) {
                .windows_ntfs, .freebsd_zfs => false,
                else => true,
            };
            try env.spawnOn(1, serve, .{ env, any6(80) });
            try env.spawnOn(1, serve, .{ env, env.address6(1, 81) });
            try env.spawnOn(1, serve, .{ env, any4(82) });
            // The families have ports of their own.
            try env.spawnOn(1, serve, .{ env, env.address(1, 81) });
            try io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(try answers(env, env.address6(1, 80)));
            try testing.expectEqual(dual, try answers(env, env.address(1, 80)));
            try testing.expect(try answers(env, env.address6(1, 81)));
            try testing.expect(try answers(env, env.address(1, 81)));
            try testing.expect(!try answers(env, env.address6(1, 82)));
            // An IPv4 address in an IPv6 socket's words.
            if (dual) {
                try testing.expect(try answers(env, mapped(env.address(1, 82))));
            } else try testing.expectError(error.NetworkUnreachable, answers(env, mapped(env.address(1, 82))));
            var nowhere = env.address6(1, 80);
            nowhere.ip6.bytes[15] = 0x99;
            try testing.expectError(error.NetworkUnreachable, nowhere.connect(io, .{ .mode = .stream }));
            nowhere = env.address6(1, 80);
            nowhere.ip6.bytes[1] = 1; // another network's
            try testing.expectError(error.NetworkUnreachable, nowhere.connect(io, .{ .mode = .stream }));

            var server = try any6(90).listen(io, .{});
            defer server.deinit(io);
            for ([_][2]IpAddress{
                .{ env.address6(0, 90), env.address6(0, 0) },
                .{ .{ .ip6 = .loopback(90) }, .{ .ip6 = .loopback(0) } },
                .{ any6(90), .{ .ip6 = .loopback(0) } },
                .{ env.address(0, 90), mapped(env.address(0, 0)) },
                .{ .{ .ip4 = .loopback(90) }, mapped(.{ .ip4 = .loopback(0) }) },
                .{ any4(90), mapped(.{ .ip4 = .loopback(0) }) },
            }) |x| {
                if (!dual and x[0] == .ip4) continue;
                if (env.persona == .windows_ntfs and (x[0].eql(&any6(90)) or x[0].eql(&any4(90)))) {
                    try testing.expectError(error.NetworkUnreachable, x[0].connect(io, .{ .mode = .stream }));
                    continue;
                }
                const c = try x[0].connect(io, .{ .mode = .stream });
                defer c.close(io);
                const s = try server.accept(io);
                defer s.close(io);
                var want = x[1];
                want.setPort(c.socket.address.getPort());
                try testing.expect(s.socket.address.eql(&want));
                try testing.expectEqual(std.meta.activeTag(x[0]), std.meta.activeTag(c.socket.address));
            }
        }
    }.run, .{ .iterations = 100, .nodes = 2, .net = both, .personas = std.enums.values(tardis.Persona) });
}

test "a port taken in one family is free in the other, unless the socket takes both" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            for ([_]bool{ true, false }) |only| {
                const a = try any6(9).bind(io, .{ .mode = .dgram, .ip6_only = only });
                defer a.close(io);
                try testing.expectError(error.AddressInUse, env.address6(0, 9).bind(io, .{ .mode = .dgram }));
                if (only) {
                    (try any4(9).bind(io, .{ .mode = .dgram })).close(io);
                } else try testing.expectError(error.AddressInUse, any4(9).bind(io, .{ .mode = .dgram }));
            }
            try testing.expectError(error.AddressUnavailable, env.address6(1, 9).bind(io, .{ .mode = .dgram }));
        }
    }.run, .{ .iterations = 20, .nodes = 2, .net = both });
}

test "datagrams of both families reach one socket, which names their senders" {
    var o: tardis.Options = .{ .iterations = 50, .nodes = 2, .net = both };
    o.faults.datagram_loss_ppm = 0;
    o.faults.datagram_duplicate_ppm = 0;
    try tardis.check(testing.allocator, struct {
        fn sends(env: *Env, from: IpAddress, to: IpAddress) !void {
            const u = try from.bind(env.io, .{ .mode = .dgram, .ip6_only = if (from == .ip6) false else null });
            defer u.close(env.io);
            try u.send(env.io, &to, "x");
        }
        fn run(env: *Env) !void {
            const io = env.io;
            const u = try any6(9).bind(io, .{ .mode = .dgram, .ip6_only = false });
            defer u.close(io);
            var buf: [8]u8 = undefined;
            const from6 = env.address6(1, 0);
            const from4 = mapped(env.address(1, 0));
            for ([_][3]IpAddress{
                .{ any4(7), env.address(0, 9), from4 },
                .{ any6(7), env.address6(0, 9), from6 },
                .{ any6(7), mapped(env.address(0, 9)), from4 },
                .{ any6(7), env.address(0, 9), from4 },
            }) |x| {
                try env.spawnOn(1, sends, .{ env, x[0], x[1] });
                const got = try u.receive(io, &buf);
                var want = x[2];
                want.setPort(7);
                try testing.expect(got.from.eql(&want));
                // An answer finds its way back.
                try u.send(io, &got.from, "y");
                try io.sleep(.fromMilliseconds(10), .awake);
            }
            const only = try any6(10).bind(io, .{ .mode = .dgram, .ip6_only = true });
            defer only.close(io);
            try testing.expectError(error.NetworkUnreachable, only.send(io, &env.address(1, 9), "x"));
            const four = try any4(11).bind(io, .{ .mode = .dgram });
            defer four.close(io);
            try testing.expectError(error.AddressFamilyUnsupported, four.send(io, &env.address6(1, 9), "x"));
            const as4 = try mapped(env.address(0, 12)).bind(io, .{ .mode = .dgram, .ip6_only = false });
            defer as4.close(io);
            try testing.expectError(error.AddressFamilyUnsupported, as4.send(io, &env.address6(1, 9), "x"));
        }
    }.run, o);
}

/// A client that takes the first address a name has, and no other.
fn firstAddressOnly(env: *Env) !void {
    const io = env.io;
    try env.spawnOn(1, serve, .{ env, any4(80) });
    try env.spawnOn(1, serve, .{ env, env.address6(1, 80) });
    try io.sleep(.fromMilliseconds(1), .awake);
    env.cutIp6(0, 1);
    var results: [8]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&results);
    try (try Io.net.HostName.init("node1")).lookup(io, &queue, .{ .port = 80 });
    const first = while (queue.getOne(io)) |r| {
        if (r == .address) break r.address;
    } else |_| return error.NoAddress;
    _ = answers(env, first) catch return error.GaveUp;
}

test "a name has an address of each kind, in either order; a client that tries both survives a dead IPv6" {
    const T = struct {
        var firsts: std.EnumSet(std.meta.Tag(IpAddress)) = .empty;
        fn run(env: *Env) !void {
            const io = env.io;
            for ([_]?Io.net.IpAddress.Family{ null, .ip4, .ip6 }) |family| {
                var results: [8]Io.net.HostName.LookupResult = undefined;
                var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&results);
                try (try Io.net.HostName.init("node1")).lookup(io, &queue, .{ .port = 80, .family = family });
                var seen: std.EnumSet(std.meta.Tag(IpAddress)) = .empty;
                while (queue.getOne(io)) |r| {
                    if (r != .address) continue;
                    if (family == null and seen.count() == 0) firsts.insert(r.address);
                    try testing.expect(!seen.contains(r.address));
                    seen.insert(r.address);
                    try testing.expect(r.address.eql(&if (r.address == .ip4) env.address(1, 80) else env.address6(1, 80)));
                } else |_| {}
                try testing.expectEqual(@as(usize, if (family == null) 2 else 1), seen.count());
            }
            try env.spawnOn(1, serve, .{ env, any4(80) });
            try env.spawnOn(1, serve, .{ env, env.address6(1, 80) });
            try io.sleep(.fromMilliseconds(1), .awake);
            env.cutIp6(0, 1);
            const from = env.nowNs();
            const s = try (try Io.net.HostName.init("node1")).connect(io, 80, .{ .mode = .stream });
            s.close(io);
            const took = env.nowNs() - from;
            try testing.expect(took < 10_100 * ms);
            if (took >= 100 * ms) slow += 1;
        }
        var slow: u32 = 0;
    };
    T.firsts = .empty;
    T.slow = 0;
    var o: tardis.Options = .{ .iterations = 50, .nodes = 2, .net = both, .faults = .{ .net_reset_ppm = 0 } };
    try tardis.check(testing.allocator, T.run, o);
    try testing.expectEqual(2, T.firsts.count());
    // std tries both at once with `Io.Group.async`, which an `Io` may run in
    // place: then the dead one is waited for first.
    try testing.expect(T.slow > 0);
    T.slow = 0;
    o.async_inline_ppm = 0;
    try tardis.check(testing.allocator, T.run, o);
    try testing.expectEqual(0, T.slow);
    // What the option is for: the client that does not is found.
    try testing.expectError(error.GaveUp, tardis.check(testing.allocator, firstAddressOnly, .{ .iterations = 50, .nodes = 2, .net = both, .report = false }));
}

test "IPv6 cut: its streams wait and go on after the heal, IPv4's are not touched" {
    try tardis.check(testing.allocator, struct {
        fn pair(env: *Env, server: *Io.net.Server, to: IpAddress) ![2]Io.net.Stream {
            const c = try to.connect(env.io, .{ .mode = .stream });
            return .{ c, try server.accept(env.io) };
        }
        fn far(env: *Env, port: u16, at: IpAddress) !void {
            const c = try at.connect(env.io, .{ .mode = .stream });
            defer c.close(env.io);
            _ = port;
            var w = c.writer(env.io, &.{});
            try env.io.sleep(.fromMilliseconds(20), .awake);
            try w.interface.writeAll("x");
            try env.io.sleep(.fromSeconds(5), .awake);
        }
        fn reads(env: *Env, s: Io.net.Stream) !u64 {
            const from = env.nowNs();
            var b: [1]u8 = undefined;
            var r = s.reader(env.io, &.{});
            try r.interface.readSliceAll(&b);
            return env.nowNs() - from;
        }
        fn heals(env: *Env, all: bool) !void {
            try env.io.sleep(.fromMilliseconds(500), .awake);
            if (all) env.healAll() else env.healIp6(1, 0);
        }
        fn run(env: *Env) !void {
            const io = env.io;
            for ([_]bool{ false, true }) |all| {
                var four = try any4(80).listen(io, .{});
                defer four.deinit(io);
                var six = try env.address6(0, 80).listen(io, .{});
                defer six.deinit(io);
                try env.spawnOn(1, far, .{ env, 80, env.address(0, 80) });
                try env.spawnOn(1, far, .{ env, 80, env.address6(0, 80) });
                const a = try four.accept(io);
                defer a.close(io);
                const b = try six.accept(io);
                defer b.close(io);
                env.cutIp6(0, 1);
                var healer = try io.concurrent(heals, .{ env, all });
                defer healer.cancel(io) catch {};
                try testing.expect(try reads(env, a) < 100 * ms);
                const waited = try reads(env, b);
                try testing.expect(waited >= 400 * ms and waited < 700 * ms);
                try testing.expect(!env.sim.net.anyCut6());
            }
            // Cut both ways of cutting: IPv6 needs both to be healed.
            try env.spawnOn(1, serve, .{ env, env.address6(1, 81) });
            try io.sleep(.fromMilliseconds(1), .awake);
            env.cutIp6(0, 1);
            env.partition(0, 1);
            env.healLink(0, 1);
            env.healLink(1, 0);
            const short: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
            try testing.expectError(error.Timeout, env.address6(1, 81).connect(io, .{ .mode = .stream, .timeout = short }));
            env.healIp6(0, 1);
            try testing.expect(try answers(env, env.address6(1, 81)));
            env.partition(0, 1);
            try testing.expectError(error.Timeout, env.address6(1, 81).connect(io, .{ .mode = .stream, .timeout = short }));
            env.healAll();
            // A stream waits until both are healed.
            var six = try env.address6(0, 82).listen(io, .{});
            defer six.deinit(io);
            try env.spawnOn(1, far, .{ env, 82, env.address6(0, 82) });
            const b = try six.accept(io);
            defer b.close(io);
            env.cutIp6(0, 1);
            env.partition(0, 1);
            var healer = try io.concurrent(heals, .{ env, false });
            defer healer.cancel(io) catch {};
            try io.sleep(.fromMilliseconds(100), .awake);
            env.healLink(0, 1);
            env.healLink(1, 0);
            try testing.expect(try reads(env, b) >= 300 * ms);
        }
    }.run, .{ .iterations = 30, .nodes = 2, .net = both, .faults = .{ .net_reset_ppm = 0 } });
}

test "a cut of IPv6 and its heal cost a link no more than IPv4's do" {
    try tardis.check(testing.allocator, struct {
        fn far(env: *Env, at: IpAddress) !void {
            const c = try at.connect(env.io, .{ .mode = .stream });
            defer c.close(env.io);
            var w = c.writer(env.io, &.{});
            const bytes: [2000]u8 = @splat(1);
            for (0..10) |_| try w.interface.writeAll(&bytes);
            try env.io.sleep(.fromSeconds(5), .awake);
        }
        /// How long 20,000 bytes take over one kind while it is cut and
        /// healed `times` times.
        fn takes(env: *Env, six: bool, times: usize) !u64 {
            const io = env.io;
            const at = if (six) env.address6(0, 80) else env.address(0, 80);
            var server = try at.listen(io, .{});
            defer server.deinit(io);
            try env.spawnOn(1, far, .{ env, at });
            const s = try server.accept(io);
            defer s.close(io);
            try io.sleep(.fromMilliseconds(1), .awake);
            const from = env.nowNs();
            for (0..times) |_| {
                if (six) env.cutIp6(0, 1) else env.partition(0, 1);
                if (six) env.healIp6(0, 1) else env.healAll();
            }
            var buf: [1000]u8 = undefined;
            var r = s.reader(io, &.{});
            for (0..20) |_| try r.interface.readSliceAll(&buf);
            return env.nowNs() - from;
        }
        fn run(env: *Env) !void {
            const four = try takes(env, false, 10);
            const six = try takes(env, true, 10);
            try testing.expect(six < 2 * four and four < 2 * six);
        }
    }.run, .{ .iterations = 20, .nodes = 2, .net = .{ .ipv6 = true, .latency_min_ns = 1000, .latency_max_ns = 1000, .bytes_per_s = 1_000_000 }, .faults = .{ .net_reset_ppm = 0, .short_io_ppm = 0 } });
}

test "a socket hears only the address it is bound to" {
    try tardis.check(testing.allocator, struct {
        fn hears(env: *Env, out: *[2]bool, at: [2]IpAddress) !void {
            for (out, at) |*o, a| o.* = try answers(env, a);
        }
        fn run(env: *Env) !void {
            const io = env.io;
            const lo4: IpAddress = .{ .ip4 = .loopback(80) };
            const lo6: IpAddress = .{ .ip6 = .loopback(80) };
            // A server on loopback alone is not there for other machines.
            for ([_]bool{ false, true }) |both_at| {
                var servers = [_]Io.Future(@typeInfo(@TypeOf(serve)).@"fn".return_type.?){
                    try io.concurrent(serve, .{ env, lo4 }), try io.concurrent(serve, .{ env, lo6 }), undefined, undefined,
                };
                const n: usize = if (both_at) 4 else 2;
                // The other address has the port to itself.
                if (both_at) {
                    servers[2] = try io.concurrent(serve, .{ env, env.address(0, 80) });
                    servers[3] = try io.concurrent(serve, .{ env, env.address6(0, 80) });
                }
                defer for (servers[0..n]) |*s| s.cancel(io) catch {};
                try io.sleep(.fromMilliseconds(1), .awake);
                try testing.expect(try answers(env, lo4));
                try testing.expect(try answers(env, lo6));
                try testing.expectEqual(both_at, try answers(env, env.address(0, 80)));
                var got: [2]bool = .{ !both_at, !both_at };
                try env.spawnOn(1, hears, .{ env, &got, .{ env.address(0, 80), env.address6(0, 80) } });
                try io.sleep(.fromSeconds(1), .awake);
                try testing.expectEqual([2]bool{ both_at, both_at }, got);
                // One on every address has none to spare.
                try testing.expectError(error.AddressInUse, any4(80).listen(io, .{}));
            }
            // Datagrams likewise, and they come from where they were sent.
            var b: [4]u8 = undefined;
            const lo = try (IpAddress{ .ip4 = .loopback(9) }).bind(io, .{ .mode = .dgram });
            defer lo.close(io);
            const own = try env.address(0, 9).bind(io, .{ .mode = .dgram });
            defer own.close(io);
            try own.send(io, &lo.address, "x");
            try testing.expect((try lo.receive(io, &b)).from.eql(&env.address(0, 9)));
            try lo.send(io, &own.address, "x");
            try testing.expect((try own.receive(io, &b)).from.eql(&lo.address));
            // From loopback nothing leaves the machine.
            try testing.expectError(error.NetworkUnreachable, lo.send(io, &env.address(1, 9), "x"));
        }
    }.run, .{ .iterations = 30, .nodes = 2, .net = both, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0, .net_reset_ppm = 0 } });
}

test "IPv6 cut is over when the next run begins, and after a reboot" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try testing.expect(!env.sim.net.anyCut6());
            env.cutIp6(0, 1);
            if (env.iteration % 2 == 0) return;
            try env.crashAndReboot(.process_crash);
            try testing.expect(!env.sim.net.anyCut6());
        }
    }.run, .{ .iterations = 10, .nodes = 2, .net = both });
}
