//! Services of several nodes (`tardis.Cluster`, revision 211).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;
const NodeId = tardis.NodeId;
const ms = std.time.ns_per_ms;

const port = 80;

/// What the services of a run say of themselves.
const Log = struct {
    started: [4]u32 = @splat(0),
    ended: [4]u32 = @splat(0),
    version: [4]u8 = @splat(0),
    /// The first node with version 2.
    first: ?NodeId = null,
};
const C = tardis.Cluster(*Log);

/// Holds its port, and a file, until it is canceled.
fn hold(log: *Log, env: *Env, node: NodeId) !void {
    const io = env.io;
    var server = try env.address(node, port).listen(io, .{});
    defer server.deinit(io);
    log.started[node] += 1;
    defer log.ended[node] += 1;
    while (true) (try server.accept(io)).close(io);
}

fn one(log: *Log, env: *Env, node: NodeId) anyerror!void {
    log.version[node] = 1;
    try hold(log, env, node);
}

fn two(log: *Log, env: *Env, node: NodeId) anyerror!void {
    log.version[node] = 2;
    if (log.first == null) log.first = node;
    try hold(log, env, node);
}

/// Never idle: a crash armed for one of its next operations comes.
fn busy(_: *Log, env: *Env, _: NodeId) anyerror!void {
    while (true) {
        try env.dir.writeFile(env.io, .{ .sub_path = "beat", .data = "1" });
        try env.io.sleep(.fromMilliseconds(1), .awake);
    }
}

const v1: C.Service = .{ .name = "one", .run = one };
const v2: C.Service = .{ .name = "two", .run = two };

fn up(env: *Env, node: NodeId) bool {
    const s = env.address(node, port).connect(env.io, .{ .mode = .stream }) catch return false;
    s.close(env.io);
    return true;
}

test "a service is started, asked to stop, killed, restarted, and its machine crashed" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            try testing.expect(c.running(1) == null);
            try c.start(1, v1);
            try testing.expectError(error.AlreadyRunning, c.start(1, v2));
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1));
            try testing.expectEqualStrings("one", c.running(1).?.name);

            // Asked: it runs its defers.
            try c.stop(1, .{ .ask = std.time.ns_per_s });
            try testing.expect(c.running(1) == null and !up(env, 1));
            try testing.expectEqual(1, log.ended[1]);
            try c.stop(1, .kill); // nothing runs: nothing to do

            // Killed: it does not, and its port is free at once.
            try c.start(1, v1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try c.restart(1, .kill);
            try testing.expectEqual(1, log.ended[1]);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1));
            try testing.expectEqual(3, log.started[1]);

            try c.upgrade(1, v2, .{ .crash = .power_loss });
            try testing.expectEqual(1, env.nodeCrashCount(1));
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1) and log.version[1] == 2);

            // Crashed by the test: down until it says so.
            env.crashNode(1, .process_crash);
            try testing.expect(c.running(1) == null);
            try c.recover(1);
            try c.recover(1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1) and log.version[1] == 2);
            try c.restart(2, .kill);
            try testing.expect(c.running(2) == null);
        }
    }.run, .{ .iterations = 100, .nodes = 3 });
}

/// Hears a cancel and goes on.
fn deaf(log: *Log, env: *Env, node: NodeId) anyerror!void {
    log.started[node] += 1;
    while (true) env.io.sleep(.fromMilliseconds(10), .awake) catch {};
}

fn endsBadly(_: *Log, env: *Env, _: NodeId) anyerror!void {
    env.io.sleep(.fromMilliseconds(10), .awake) catch return error.CutShort;
    return error.Broken;
}

fn endsWell(_: *Log, _: *Env, _: NodeId) anyerror!void {}

test "who does not stop is killed after the time given; a stopped service's error is its end" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            try c.start(1, .{ .name = "deaf", .run = deaf });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            const from = env.nowNs();
            try c.stop(1, .{ .ask = 50 * ms });
            const took = env.nowNs() - from;
            try testing.expect(took >= 50 * ms and took < 60 * ms);
            try testing.expect(c.running(1) == null);

            try c.start(1, .{ .name = "bad", .run = endsBadly });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try c.stop(1, .{ .ask = 50 * ms });

            try c.start(1, .{ .name = "well", .run = endsWell });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(c.running(1) == null);
        }
    }.run, .{ .iterations = 50, .nodes = 2 });
    try testing.expectError(error.Broken, tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            try c.start(1, .{ .name = "bad", .run = endsBadly });
            try env.io.sleep(.fromMilliseconds(20), .awake);
        }
    }.run, .{ .iterations = 1, .nodes = 2, .report = false }));
}

test "a rolling upgrade: one node down at a time, both versions at once, any order, only where a service should run" {
    const T = struct {
        var orders: std.StaticBitSet(4) = .empty;
        var mixed: u32 = 0;
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            for (1..4) |n| try c.start(@intCast(n), v1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try c.stop(3, c.options.stop);
            var upgrade = try env.io.concurrent(C.upgradeEach, .{ &c, v2 });
            defer upgrade.cancel(env.io) catch {};
            for (0..1000) |_| {
                var down: u32 = 0;
                for ([_]NodeId{ 1, 2 }) |n| {
                    if (c.running(n) == null) down += 1;
                }
                try testing.expect(down <= 1);
                if (down == 0 and log.version[1] != log.version[2]) mixed += 1;
                if (log.version[1] == 2 and log.version[2] == 2) break;
                try env.io.sleep(.fromMicroseconds(500), .awake);
            }
            try upgrade.await(env.io);
            if (log.first) |f| orders.set(f);
            for ([_]NodeId{ 1, 2 }) |n| try testing.expectEqualStrings("two", c.running(n).?.name);
            try testing.expect(c.running(3) == null and c.running(0) == null);
        }
    };
    T.orders = .empty;
    T.mixed = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 100, .nodes = 4 });
    try testing.expect(T.orders.isSet(1) and T.orders.isSet(2) and T.mixed > 0);
}

test "a nemesis starts again what it crashed and killed, and what was stopped stays down" {
    const T = struct {
        var crashes: u64 = 0;
        var kills: u64 = 0;
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            for (1..4) |n| try c.start(@intCast(n), v1);
            try c.stop(3, .kill);
            try env.awaitHeal();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1) and up(env, 2) and !up(env, 3));
            const crashed = env.nodeCrashCount(1) + env.nodeCrashCount(2);
            crashes += crashed;
            kills += log.started[1] + log.started[2] - 2 -| crashed;
        }
    };
    T.crashes = 0;
    T.kills = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 100, .nodes = 4, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{
        .crashes = true,
        .process_kills = true,
        .recovery_crashes = true,
    } } });
    try testing.expect(T.crashes > 20 and T.kills > 20);
}

test "an upgrade under a nemesis ends with the new version everywhere" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            for (1..3) |n| try c.start(@intCast(n), v1);
            try c.upgradeEach(v2);
            try env.awaitHeal();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            for ([_]NodeId{ 1, 2 }) |n| {
                try testing.expect(up(env, n));
                try testing.expectEqual(2, log.version[n]);
            }
        }
    }.run, .{ .iterations = 200, .nodes = 3, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{
        .interval_min_ns = ms,
        .interval_max_ns = 100 * ms,
        .crashes = true,
        .process_kills = true,
    } } });
}

test "a nemesis spares a node whose service it could not start again" {
    const T = struct {
        var used_up: u32 = 0;
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            const works = env.iteration % 2 == 1;
            try c.start(1, if (works) .{ .name = "busy", .run = busy } else v1);
            try env.awaitHeal();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(env.processAlive(c.slots[1].process.?));
            if (!works) try testing.expect(up(env, 1));
            try testing.expect(env.sim.procs_next[1] <= 9);
            if (env.sim.procs_next[1] >= 8) used_up += 1;
        }
    };
    T.used_up = 0;
    const s10 = 10 * std.time.ns_per_s;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 300, .nodes = 2, .chaos = .{ .duration_min_ns = s10, .duration_max_ns = s10, .nemesis = .{
        .partitions = false,
        .crashes = true,
        .process_kills = true,
        .recovery_crashes = true,
    } } });
    try testing.expect(T.used_up > 0);
}

test "whoever waits for a killed service's end does not wait for the next one's" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{ .down_max_ns = 0 });
            defer c.deinit();
            try c.start(1, v1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            env.killProcess(c.slots[1].process.?);
            var recover = try env.io.concurrent(C.recover, .{ &c, 1 });
            defer recover.cancel(env.io) catch {};
            var upgrade = try env.io.concurrent(C.upgrade, .{ &c, 1, v2, .kill });
            defer upgrade.cancel(env.io) catch {};
            try upgrade.await(env.io);
            const from = env.nowNs();
            try recover.await(env.io);
            try testing.expect(env.nowNs() - from < 10 * ms);
            try testing.expectEqualStrings("two", c.running(1).?.name);
        }
    }.run, .{ .iterations = 300, .nodes = 2 });
}

test "a nemesis leaves the test the processes for its own upgrades" {
    const s10 = 10 * std.time.ns_per_s;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            defer c.deinit();
            try c.start(1, v1);
            for (0..5) |i| {
                try env.io.sleep(.fromSeconds(2), .awake);
                try c.upgradeEach(if (i % 2 == 0) v2 else v1);
            }
            try env.awaitHeal();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expect(up(env, 1));
        }
    }.run, .{ .iterations = 40, .nodes = 2, .chaos = .{ .duration_min_ns = s10, .duration_max_ns = s10, .nemesis = .{
        .crashes = true,
        .process_kills = true,
        .recovery_crashes = true,
    } } });
}

/// Its cluster is gone when it returns.
fn briefly(env: *Env, log: *Log, by_stop: bool) !void {
    var c: C = .init(env, log, .{});
    try c.start(1, v1);
    try testing.expect(env.sim.services != null);
    try env.io.sleep(.fromMilliseconds(1), .awake);
    if (by_stop) try c.stop(1, .kill) else c.deinit();
    try testing.expect(env.sim.services == null and c.running(1) == null);
}

test "a cluster that ended is not asked for its services again, and one that did not start has none" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            try briefly(env, &log, true);
            try briefly(env, &log, false);
            var c: C = .init(env, &log, .{});
            defer c.deinit();
            try testing.expectError(error.NoSuchNode, c.start(9, v1));
            try testing.expect(env.sim.services == null);
            try c.start(1, v1);
            // The other has the restarts now, and keeps them.
            var other: C = .init(env, &log, .{});
            defer other.deinit();
            try other.start(0, v2);
            try c.stop(1, .kill);
            try testing.expect(env.sim.services.?.ctx == @as(*anyopaque, @ptrCast(&other)));
            try c.start(1, v1);
            try c.upgradeEach(v2);
            try testing.expectEqualStrings("two", c.running(1).?.name);
        }
    }.run, .{ .iterations = 50, .nodes = 2 });
}

fn once(log: *Log, _: *Env, node: NodeId) anyerror!void {
    log.started[node] += 1;
}

fn idle(env: *Env) !void {
    while (true) try env.io.sleep(.fromMilliseconds(10), .awake);
}

test "the kill of another process does not start a service again that returned; its machine's crash does" {
    const T = struct {
        var killed: u32 = 0;
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            defer c.deinit();
            try c.start(1, .{ .name = "once", .run = once });
            const other = try env.spawnProcess(1, idle, .{env});
            try env.awaitHeal();
            killed += @intFromBool(!env.processAlive(other));
            try testing.expectEqual(1, log.started[1]);
            env.crashNode(1, .process_crash);
            try c.recover(1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectEqual(2, log.started[1]);
        }
    };
    T.killed = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 50, .nodes = 2, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{ .partitions = false, .process_kills = true } } });
    try testing.expect(T.killed > 0);
}

test "a cluster's options: how it stops, and the nodes in their order" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{ .stop = .kill, .any_order = false });
            defer c.deinit();
            for (1..4) |n| try c.start(@intCast(n), v1);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            // The last is stopped while the others are upgraded.
            var upgrade = try env.io.concurrent(C.upgradeEach, .{ &c, v2 });
            defer upgrade.cancel(env.io) catch {};
            try c.stop(3, .kill);
            try upgrade.await(env.io);
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectEqual(1, log.first.?);
            // Killed, a service does not run its defers.
            for (1..4) |n| try testing.expectEqual(0, log.ended[n]);
            try testing.expect(c.running(3) == null and log.version[3] == 1);
        }
    }.run, .{ .iterations = 50, .nodes = 4 });
}

test "a nemesis's own way to replace a process goes before the cluster's" {
    const T = struct {
        var asked: u32 = 0;
        fn replace(_: *Env, _: tardis.ProcessId) anyerror!void {
            asked += 1;
        }
        fn run(env: *Env) !void {
            var log: Log = .{};
            var c: C = .init(env, &log, .{});
            defer c.deinit();
            try c.start(1, v1);
            asked = 0;
            try env.awaitHeal();
            try testing.expectEqual(asked == 0, c.running(1) != null);
            try testing.expect(log.started[1] <= 1); // nor did the cluster too
        }
    };
    try tardis.check(testing.allocator, T.run, .{ .iterations = 30, .nodes = 2, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{ .partitions = false, .process_kills = true, .process_killed = T.replace } } });
}

test "a cluster the test never let go of is not asked in the next run" {
    try tardis.check(testing.allocator, struct {
        var left: C = undefined;
        var log: Log = .{};
        fn run(env: *Env) !void {
            try testing.expect(env.sim.services == null);
            log = .{};
            left = .init(env, &log, .{});
            try left.start(1, v1);
            try testing.expect(env.sim.services != null);
        }
    }.run, .{ .iterations = 5, .nodes = 2 });
}
