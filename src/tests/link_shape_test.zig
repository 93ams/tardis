//! Links with a latency and a speed of their own, and slow nodes (revision
//! 210).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;
const ms = std.time.ns_per_ms;

const port = 80;

/// Takes one connection after another and answers each request byte with
/// another byte.
fn echo(env: *Env, node: tardis.NodeId) anyerror!void {
    const io = env.io;
    var server = try env.address(node, port).listen(io, .{});
    defer server.deinit(io);
    while (true) {
        const s = try server.accept(io);
        defer s.close(io);
        var buf: [1]u8 = undefined;
        var r = s.reader(io, &.{});
        var w = s.writer(io, &.{});
        while (true) {
            r.interface.readSliceAll(&buf) catch break;
            w.interface.writeAll(&buf) catch break;
        }
    }
}

/// How long a byte takes there and back.
fn roundTrip(env: *Env, node: tardis.NodeId) !u64 {
    const io = env.io;
    const s = try env.address(node, port).connect(io, .{ .mode = .stream });
    defer s.close(io);
    const from = env.nowNs();
    var w = s.writer(io, &.{});
    try w.interface.writeAll("x");
    var buf: [1]u8 = undefined;
    var r = s.reader(io, &.{});
    try r.interface.readSliceAll(&buf);
    return env.nowNs() - from;
}

const quiet: tardis.FaultOptions = .{ .io_error_ppm = 0, .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0, .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0, .net_reset_ppm = 0 };
const still: tardis.NetOptions = .{ .latency_min_ns = ms, .latency_max_ns = ms };

test "a link has its own latency, one direction at a time, from the options and in the run" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 3, .net = still };
    o.net.links = &.{
        .{ .to = 2, .shape = .{ .latency_min_ns = 5 * ms } },
        .{ .from = 0, .to = 2, .shape = .{ .latency_min_ns = 7 * ms, .latency_max_ns = 9 * ms } },
    };
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            for ([_]tardis.NodeId{ 1, 2 }) |n| try env.spawnOn(n, echo, .{ env, n });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectEqual(2 * ms, try roundTrip(env, 1));
            const t = try roundTrip(env, 2);
            try testing.expect(t >= 8 * ms and t <= 10 * ms);
            env.shapeLink(1, 0, .{ .latency_max_ns = ms / 2 });
            try testing.expectEqual(ms + ms / 2, try roundTrip(env, 1));
            env.slowLink(1, 0, 100 * ms);
            try testing.expectEqual(101 * ms + ms / 2, try roundTrip(env, 1));
            env.healAll();
            try testing.expectEqual(ms + ms / 2, try roundTrip(env, 1));
            env.shapeLink(null, null, .{});
            try testing.expectEqual(2 * ms, try roundTrip(env, 2));
        }
    }.run, o);
}

/// Sends `len` bytes and closes; done when the other end has read them all.
fn transfer(env: *Env, node: tardis.NodeId, len: usize) !u64 {
    const io = env.io;
    var server = try env.address(0, 81).listen(io, .{});
    defer server.deinit(io);
    try env.spawnOn(node, struct {
        fn send(e: *Env, n: usize) !void {
            const s = try e.address(0, 81).connect(e.io, .{ .mode = .stream });
            defer s.close(e.io);
            var w = s.writer(e.io, &.{});
            var left = n;
            const zeros: [1000]u8 = @splat(0);
            while (left > 0) {
                const k = @min(left, zeros.len);
                try w.interface.writeAll(zeros[0..k]);
                left -= k;
            }
        }
    }.send, .{ env, len });
    const s = try server.accept(io);
    defer s.close(io);
    const from = env.nowNs();
    var r = s.reader(io, &.{});
    var got: usize = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = try r.interface.readSliceShort(&buf);
        got += n;
        if (n < buf.len) break;
    }
    try testing.expectEqual(len, got);
    return env.nowNs() - from;
}

test "a transfer takes the time its size says" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const len = 1000 * (1 + @as(usize, try env.fuzz(u8)));
            // 1 MB a second: a kilobyte a millisecond.
            const t = try transfer(env, 1, len);
            const least = len * 1000;
            // The rest is the latency, and the window (16 KiB) that waits
            // for the reader once it is full.
            try testing.expect(t + ms >= least);
            try testing.expect(t <= least + (3 + 2 * len / (16 * 1024)) * ms);
            // Without a limit it is the latency alone.
            env.shapeLink(1, 0, .{ .bytes_per_s = 1 << 60 });
            try testing.expect(try transfer(env, 1, len) <= (3 + 2 * len / (16 * 1024)) * ms);
        }
    }.run, .{ .iterations = 30, .nodes = 2, .net = .{ .latency_min_ns = ms, .latency_max_ns = ms, .bytes_per_s = 1_000_000 }, .faults = .{ .short_io_ppm = 0 } });
}

test "two transfers share a link; two links do not" {
    const o: tardis.Options = .{ .iterations = 20, .nodes = 3, .net = .{ .latency_min_ns = 1000, .latency_max_ns = 1000, .bytes_per_s = 1_000_000 } };
    try tardis.check(testing.allocator, struct {
        fn datagram(env: *Env, from: tardis.NodeId, at: u16) !void {
            const s = try env.address(from, at).bind(env.io, .{ .mode = .dgram });
            defer s.close(env.io);
            try s.send(env.io, &env.address(0, 9), &@as([1000]u8, @splat(0)));
        }
        fn run(env: *Env) !void {
            const s = try env.address(0, 9).bind(env.io, .{ .mode = .dgram });
            defer s.close(env.io);
            var buf: [2000]u8 = undefined;
            for ([_]tardis.NodeId{ 1, 2 }) |other| {
                const from = env.nowNs();
                try env.spawnOn(1, datagram, .{ env, 1, 50 });
                try env.spawnOn(other, datagram, .{ env, other, 51 });
                for (0..2) |_| _ = try s.receive(env.io, &buf);
                const t = env.nowNs() - from;
                if (other == 1) try testing.expect(t >= 2 * ms and t < 3 * ms) else try testing.expect(t >= ms and t < 2 * ms);
            }
        }
    }.run, blk: {
        var x = o;
        x.faults.datagram_loss_ppm = 0;
        break :blk x;
    });
}

/// A client that gives up after 50 ms, and takes that for "not done".
fn gaveUp(env: *Env) !void {
    try env.spawnOn(1, echo, .{ env, 1 });
    try env.io.sleep(.fromMilliseconds(1), .awake);
    for (0..10) |_| {
        const t = try roundTrip(env, 1);
        if (t > 50 * ms) return error.GaveUp;
        try env.io.sleep(.fromMilliseconds(20), .awake);
    }
}

test "a timeout only a slow link, or a slow node, reaches is found by a nemesis that slows one" {
    const o: tardis.Options = .{ .iterations = 60, .nodes = 2, .report = false };
    try tardis.check(testing.allocator, gaveUp, o);
    var links = o;
    links.chaos = .{ .nemesis = .{ .partitions = false, .slow_links = true } };
    var report: tardis.ShrinkReport = .{};
    links.shrink_report = &report;
    try testing.expectError(error.GaveUp, tardis.check(testing.allocator, gaveUp, links));
    links.replay = report.token();
    links.shrink_report = null;
    try testing.expectError(error.GaveUp, tardis.check(testing.allocator, gaveUp, links));
    var nodes = o;
    nodes.chaos = .{ .nemesis = .{ .partitions = false, .slow_nodes = true, .slow_node_ns = 100 * ms } };
    try testing.expectError(error.GaveUp, tardis.check(testing.allocator, gaveUp, nodes));
}

test "a slow node: its operations begin later, another's do not, and it ends" {
    try tardis.check(testing.allocator, struct {
        fn stats(env: *Env) !u64 {
            const from = env.nowNs();
            _ = Io.Dir.cwd().statFile(env.io, "none", .{}) catch {};
            return env.nowNs() - from;
        }
        var other: u64 = 0;
        fn there(env: *Env) !void {
            other = try stats(env);
        }
        fn run(env: *Env) !void {
            // The run before ended with it slow.
            try testing.expect(try stats(env) < ms);
            env.slowNode(0, 5 * ms);
            try testing.expect(try stats(env) >= 5 * ms);
            other = std.math.maxInt(u64);
            try env.spawnOn(1, there, .{env});
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(other < ms);
            env.healNodes();
            try testing.expect(try stats(env) < ms);
            env.slowNode(0, 5 * ms); // the next run begins without it
        }
    }.run, .{ .iterations = 20, .nodes = 2 });
}

test "a link shaped in the setup is so in every run of a warm start" {
    const o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = still, .setup = struct {
        fn setup(env: *Env) anyerror!void {
            env.shapeLink(0, 1, .{ .latency_min_ns = 3 * ms });
            env.slowNode(1, ms);
        }
    }.setup };
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.spawnOn(1, echo, .{ env, 1 });
            try env.io.sleep(.fromMilliseconds(20), .awake);
            try testing.expect(try roundTrip(env, 1) >= 5 * ms);
        }
    }.run, o);
}

test "a node slowed in the setup is so in every run, warm starts and all" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const from = env.nowNs();
            _ = Io.Dir.cwd().statFile(env.io, "none", .{}) catch {};
            try testing.expect(env.nowNs() - from >= 5 * ms);
        }
    }.run, .{ .iterations = 20, .setup = struct {
        fn setup(env: *Env) anyerror!void {
            env.slowNode(0, 5 * ms);
        }
    }.setup });
}

test "connecting takes each direction's own latency" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = still };
    o.net.links = &.{.{ .from = 0, .to = 1, .shape = .{ .latency_min_ns = 30 * ms } }};
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.spawnOn(1, echo, .{ env, 1 });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            const from = env.nowNs();
            const s = try env.address(1, port).connect(env.io, .{ .mode = .stream });
            defer s.close(env.io);
            const t = env.nowNs() - from;
            try testing.expect(t >= 31 * ms and t < 32 * ms);
        }
    }.run, o);
}

test "what a cut link held is carried after it heals; a second copy costs the link nothing" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = .{ .latency_min_ns = 1000, .latency_max_ns = 1000, .bytes_per_s = 1_000_000 } };
    o.faults.short_io_ppm = 0;
    o.faults.datagram_loss_ppm = 0;
    o.faults.datagram_duplicate_ppm = 1_000_000;
    const T = struct {
        var twice: u32 = 0;
        fn run(env: *Env) !void {
            const io = env.io;
            var server = try env.address(0, port).listen(io, .{});
            defer server.deinit(io);
            const out = try env.address(0, port).connect(io, .{ .mode = .stream });
            out.close(io);
            (try server.accept(io)).close(io);
            try env.spawnOn(1, struct {
                fn send(e: *Env) !void {
                    const s = try e.address(0, port).connect(e.io, .{ .mode = .stream });
                    defer s.close(e.io);
                    e.partition(0, 1);
                    var w = s.writer(e.io, &.{});
                    try w.interface.writeAll(&@as([10_000]u8, @splat(0)));
                    try e.io.sleep(.fromSeconds(10), .awake);
                }
            }.send, .{env});
            const s = try server.accept(io);
            defer s.close(io);
            try io.sleep(.fromMilliseconds(100), .awake);
            env.healAll();
            const from = env.nowNs();
            var got: [10_000]u8 = undefined;
            var r = s.reader(io, &.{});
            try r.interface.readSliceAll(&got);
            const t = env.nowNs() - from;
            try testing.expect(t >= 10 * ms and t < 12 * ms);

            const d = try env.address(0, 9).bind(io, .{ .mode = .dgram });
            defer d.close(io);
            const begun = env.nowNs();
            try env.spawnOn(1, struct {
                fn send(e: *Env) !void {
                    const u = try e.address(1, 9).bind(e.io, .{ .mode = .dgram });
                    defer u.close(e.io);
                    try u.send(e.io, &e.address(0, 9), &@as([1000]u8, @splat(0)));
                }
            }.send, .{env});
            var buf: [2000]u8 = undefined;
            _ = try d.receive(io, &buf);
            // No second copy in a run without faults.
            _ = d.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch return;
            twice += 1;
            try testing.expect(env.nowNs() - begun < 2 * ms);
        }
    };
    T.twice = 0;
    try tardis.check(testing.allocator, T.run, o);
    try testing.expect(T.twice > 0);
    // Nor when the first copy arrives damaged, which sends the second by
    // another way.
    T.twice = 0;
    o.faults.datagram_corrupt_ppm = 1_000_000;
    try tardis.check(testing.allocator, T.run, o);
    try testing.expect(T.twice > 0);
}

test "a connect over a slow link keeps its timeout, and can be canceled" {
    try tardis.check(testing.allocator, struct {
        fn dial(env: *Env, timeout: Io.Timeout) !void {
            const s = try env.address(1, port).connect(env.io, .{ .mode = .stream, .timeout = timeout });
            s.close(env.io);
        }
        fn run(env: *Env) !void {
            try env.spawnOn(1, echo, .{ env, 1 });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            const short: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } };
            // Either packet late, or both, or later than there is time.
            for ([_][2]u64{ .{ 100_000 * ms, 100_000 * ms }, .{ 100_000 * ms, 0 }, .{ 0, 100_000 * ms }, .{ std.math.maxInt(u64), 0 } }) |x| {
                env.slowLink(0, 1, x[0]);
                env.slowLink(1, 0, x[1]);
                var from = env.nowNs();
                try testing.expectError(error.Timeout, dial(env, short));
                try testing.expectEqual(100 * ms, env.nowNs() - from);
                from = env.nowNs();
                try testing.expectError(error.Timeout, dial(env, .none));
                try testing.expectEqual(10_000 * ms, env.nowNs() - from);
                from = env.nowNs();
                var going = try env.io.concurrent(dial, .{ env, Io.Timeout.none });
                try env.io.sleep(.fromMilliseconds(10), .awake);
                try testing.expectError(error.Canceled, going.cancel(env.io));
                try testing.expect(env.nowNs() - from < 11 * ms);
            }
            env.healAll();
            try dial(env, short);
        }
    }.run, .{ .iterations = 20, .nodes = 2, .net = still });
}

test "shapes outlive a reboot of the machine, what slowed a link does not" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = still };
    o.net.links = &.{.{ .from = 1, .to = 0, .shape = .{ .latency_min_ns = 20 * ms } }};
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            env.shapeLink(0, 1, .{ .latency_min_ns = 50 * ms });
            env.slowLink(0, 1, 500 * ms);
            try env.crashAndReboot(.process_crash);
            try env.spawnOn(1, echo, .{ env, 1 });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            const t = try roundTrip(env, 1);
            try testing.expect(t >= 70 * ms and t < 80 * ms);
        }
    }.run, o);
}

test "a link that is cut and healed again carries what it held once; a node's own link has no limit" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = .{ .latency_min_ns = 1000, .latency_max_ns = 1000, .bytes_per_s = 1_000_000 } };
    o.faults.short_io_ppm = 0;
    o.faults.net_reset_ppm = 0;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            for ([_]tardis.NodeId{ 1, 0 }) |from_node| {
                var server = try env.address(0, port).listen(io, .{});
                defer server.deinit(io);
                try env.spawnOn(from_node, struct {
                    fn send(e: *Env) !void {
                        const s = try e.address(0, port).connect(e.io, .{ .mode = .stream });
                        defer s.close(e.io);
                        var w = s.writer(e.io, &.{});
                        try w.interface.writeAll(&@as([10_000]u8, @splat(0)));
                        for (0..5) |_| {
                            e.partition(0, 1);
                            e.healAll();
                        }
                    }
                }.send, .{env});
                const s = try server.accept(io);
                defer s.close(io);
                const from = env.nowNs();
                var got: [10_000]u8 = undefined;
                var r = s.reader(io, &.{});
                try r.interface.readSliceAll(&got);
                // The FIN waits for the bytes before it.
                try testing.expectEqual(0, try r.interface.readSliceShort(got[0..1]));
                const t = env.nowNs() - from;
                if (from_node == 1) try testing.expect(t >= 10 * ms and t < 12 * ms) else try testing.expect(t < ms);
            }
        }
    }.run, o);
}

test "a reset takes the latency of its own direction" {
    var o: tardis.Options = .{ .iterations = 20, .nodes = 2, .net = still };
    o.net.blackhole_ppm = 0;
    o.net.links = &.{.{ .from = 1, .to = 0, .shape = .{ .latency_min_ns = 40 * ms } }};
    o.faults.net_reset_ppm = 0;
    try tardis.check(testing.allocator, struct {
        /// How long a read waits for the end.
        fn ends(env: *Env, s: Io.net.Stream) !u64 {
            const from = env.nowNs();
            var r = s.reader(env.io, &.{});
            var b: [1]u8 = undefined;
            r.interface.readSliceAll(&b) catch {};
            return env.nowNs() - from;
        }
        fn closer(env: *Env) !void {
            var server = try env.address(1, port).listen(env.io, .{});
            defer server.deinit(env.io);
            const s = try server.accept(env.io);
            try env.io.sleep(.fromMilliseconds(100), .awake);
            s.close(env.io); // its byte unread: a reset
        }
        fn run(env: *Env) !void {
            const io = env.io;
            // Nobody listens: the refusal comes back over the slow way.
            const from = env.nowNs();
            try testing.expectError(error.ConnectionRefused, env.address(1, port).connect(io, .{ .mode = .stream }));
            const refused = env.nowNs() - from;
            try testing.expect(refused >= 41 * ms and refused < 42 * ms);
            for (0..2) |i| {
                try env.spawnOn(1, closer, .{env});
                try io.sleep(.fromMilliseconds(1), .awake);
                const s = try env.address(1, port).connect(io, .{ .mode = .stream });
                defer s.close(io);
                var w = s.writer(io, &.{});
                try w.interface.writeAll("x");
                if (i == 1) env.crashNode(1, .process_crash);
                const t = try ends(env, s);
                if (i == 1) try testing.expect(t >= 40 * ms and t < 42 * ms) else try testing.expect(t >= 98 * ms and t < 102 * ms);
            }
        }
    }.run, o);
}

/// Two nodes at once: one slows or shapes, the other sends.
fn races(env: *Env) !void {
    const T = struct {
        var seen: [3]u32 = @splat(0);
        fn slows(e: *Env, how: u8) !void {
            switch (how) {
                0 => e.slowLink(1, 0, 10 * ms),
                1 => e.shapeLink(1, 0, .{ .latency_min_ns = 10 * ms }),
                else => e.slowNode(1, 10 * ms),
            }
        }
        fn sends(e: *Env) !void {
            const s = try e.address(1, 9).bind(e.io, .{ .mode = .dgram });
            defer s.close(e.io);
            try s.send(e.io, &e.address(0, 9), "x");
        }
    };
    const how: u8 = @intCast(env.sim.config.epoch_offset_ns % 3);
    const s = try env.address(0, 9).bind(env.io, .{ .mode = .dgram });
    defer s.close(env.io);
    try env.spawnOn(2, T.slows, .{ env, how });
    try env.spawnOn(1, T.sends, .{env});
    var buf: [4]u8 = undefined;
    const from = env.nowNs();
    _ = try s.receive(env.io, &buf);
    if (env.nowNs() - from >= 10 * ms) race_seen[1] = true else race_seen[0] = true;
}
var race_seen: [2]bool = undefined;

test "an exhaustive search sees a link and a node slowed before and after another node's send" {
    for (0..3) |how| for ([_]bool{ false, true }) |reduce| {
        race_seen = @splat(false);
        var o: tardis.Options = .{ .nodes = 3, .net = still, .epoch_offset_ns = 3_000_000_000 + how };
        o.faults = quiet;
        _ = try tardis.exhaustive(testing.allocator, races, o, .{ .reduce = reduce, .merge = reduce });
        try testing.expect(race_seen[0] and race_seen[1]);
    };
}
