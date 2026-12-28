//! What a nemesis can do since revision 208: each action is found by a
//! check that needs it, and none of them comes unasked.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;
const Nemesis = tardis.Nemesis;

/// What the body of a run watches for.
const Seen = struct {
    one_way: bool = false,
    slow: bool = false,
    full: bool = false,
    killed: bool = false,
    node_0: bool = false,
    recovery_cut: bool = false,
    own: bool = false,

    fn any(s: Seen) bool {
        inline for (@typeInfo(Seen).@"struct".field_names) |f| if (@field(s, f)) return true;
        return false;
    }
};
var seen: Seen = .{};
var recovering = false;

var restarts: u32 = 0;

fn restart(env: *Env, node: tardis.NodeId) anyerror!void {
    if (node == 1) restarts += 1;
    if (node != 0) try env.spawnOn(node, recover, .{env});
}

/// A service whose start takes ten file operations.
fn recover(env: *Env) anyerror!void {
    if (recovering) seen.recovery_cut = true;
    recovering = true;
    for (0..5) |_| {
        const f = try Io.Dir.cwd().createFile(env.io, "state", .{});
        defer f.close(env.io);
        try f.sync(env.io);
    }
    recovering = false;
}

fn lives(env: *Env) void {
    env.io.sleep(.fromSeconds(1000), .awake) catch {};
}

fn killed(env: *Env, process: tardis.ProcessId) anyerror!void {
    try testing.expect(!env.processAlive(process) or process.number > 0);
    seen.killed = true;
    _ = try env.spawnProcess(process.node, lives, .{env});
}

fn own(env: *Env) anyerror!void {
    _ = try env.fuzz(u8);
    seen.own = true;
}

/// Writes a new page, and says how long that took; null: no room.
fn newPage(env: *Env, i: usize) !?u64 {
    const started = env.nowNs();
    const crashes = env.nodeCrashCount(0);
    const f = try Io.Dir.cwd().createFile(env.io, "pages", .{ .truncate = false });
    defer f.close(env.io);
    f.writePositionalAll(env.io, "x", i * 4096) catch |err| switch (err) {
        error.NoSpaceLeft => return null,
        // Its node crashed under it, and closed the file.
        else => return if (env.nodeCrashCount(0) != crashes) 0 else err,
    };
    return env.nowNs() - started;
}

fn body(env: *Env) !void {
    seen = .{};
    recovering = false;
    restarts = 0;
    _ = try env.spawnProcess(1, lives, .{env});
    for (0..20) |i| {
        try env.io.sleep(.fromMilliseconds(50), .awake);
        const net = &env.sim.net;
        if (net.reachable(0, 1, false) != net.reachable(1, 0, false)) seen.one_way = true;
        if (try newPage(env, i)) |ns| {
            if (ns > 20 * std.time.ns_per_ms) seen.slow = true;
        } else seen.full = true;
        if (env.nodeCrashCount(0) > 0) seen.node_0 = true;
    }
    try env.awaitHeal();
    // Whatever it did is over, and the run is whole.
    const f = try Io.Dir.cwd().createFile(env.io, "after", .{});
    defer f.close(env.io);
    const started = env.nowNs();
    try f.writePositionalAll(env.io, "x", 0);
    try testing.expect(env.nowNs() - started < std.time.ns_per_ms);
    try testing.expect(env.sim.net.reachable(0, 1, false) and env.sim.net.reachable(1, 0, false));
    try testing.expect(!env.crashArmed());
    // Each crash was answered, one that cut off a recovery too.
    try env.io.sleep(.fromMilliseconds(5), .awake);
    if (restarting) try testing.expectEqual(env.nodeCrashCount(1), restarts);
    if (seen.any()) return error.Seen;
}

var restarting = false;

fn options(n: Nemesis) tardis.Options {
    restarting = n.restart != null;
    return .{
        .iterations = 100,
        .nodes = 2,
        .report = false,
        .leak_check = false,
        .chaos = .{ .nemesis = n, .duration_min_ns = std.time.ns_per_s, .duration_max_ns = 2 * std.time.ns_per_s },
    };
}

fn expectFound(comptime field: []const u8, n: Nemesis) !void {
    // One failing run, and what it saw is what was asked for.
    var o = options(n);
    o.shrink = false;
    try testing.expectError(error.Seen, tardis.check(testing.allocator, body, o));
    try testing.expect(@field(seen, field));
    @field(seen, field) = false;
    try testing.expect(!seen.any());
}

test "a nemesis that names no new action does none of them" {
    try tardis.check(testing.allocator, body, options(.{ .crashes = true, .clock_steps = true, .restart = restart }));
}

test "each new action is found by a check that needs it" {
    try expectFound("one_way", .{ .partitions = false, .one_way = true });
    try expectFound("slow", .{ .slow_disks = true });
    try expectFound("full", .{ .full_disks = true });
    try expectFound("killed", .{ .process_kills = true, .process_killed = killed });
    try expectFound("node_0", .{ .crashes = true, .node_0 = true });
    try expectFound("recovery_cut", .{ .crashes = true, .restart = restart, .recovery_crashes = true });
    try expectFound("own", .{ .actions = &.{own} });
}

test "all of them at once repeat, shrink and replay" {
    const all: Nemesis = .{ .crashes = true, .clock_steps = true, .restart = restart, .node_0 = true, .recovery_crashes = true, .one_way = true, .slow_disks = true, .full_disks = true, .process_kills = true, .process_killed = killed, .actions = &.{own} };
    var o = options(all);
    o.determinism_check_every = 1;
    var report: tardis.ShrinkReport = .{};
    o.shrink_report = &report;
    try testing.expectError(error.Seen, tardis.check(testing.allocator, body, o));
    try testing.expect(report.shrunk);
    o.shrink_report = null;
    o.replay = report.token();
    try testing.expectError(error.Seen, tardis.check(testing.allocator, body, o));
    // And runs that see nothing wrong end well, whatever came.
    o.replay = null;
    o.iterations = 200;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            body(env) catch |err| if (err != error.Seen) return err;
        }
    }.run, o);
}

test "a full disk refuses new pages and lets the file's own be written over" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "f", .{});
            defer f.close(env.io);
            try f.writePositionalAll(env.io, "a", 0);
            env.fillDisk(0, true);
            try f.writePositionalAll(env.io, "b", 0);
            try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(env.io, "c", 4096));
            env.fillDisk(1, true);
            env.fillDisk(0, false);
            try f.writePositionalAll(env.io, "c", 4096);
            env.healDisks();
            try testing.expect(!env.sim.nodes[1].vfs.full);
        }
    }.run, .{ .iterations = 5, .nodes = 2 });
}

test "a run does not begin with the disk the last one left" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "f", .{});
            defer f.close(env.io);
            const started = env.nowNs();
            try f.writePositionalAll(env.io, "a", 0);
            try testing.expect(env.nowNs() - started < std.time.ns_per_ms);
            env.slowDisk(0, 50 * std.time.ns_per_ms);
            env.fillDisk(0, true);
        }
    }.run, .{ .iterations = 5 });
}

fn nothing(_: *Env, _: tardis.NodeId) anyerror!void {}

test "crashes of node 0 at the very time of the heal do not keep it from coming" {
    const ms = std.time.ns_per_ms;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.awaitHeal();
            try testing.expect(env.nowNs() >= 500 * ms and env.nowNs() < 503 * ms);
        }
    }.run, .{ .iterations = 300, .nodes = 2, .chaos = .{ .duration_min_ns = 500 * ms, .duration_max_ns = 500 * ms, .nemesis = .{
        .interval_min_ns = 10 * ms,
        .interval_max_ns = 10 * ms,
        .crashes = true,
        .node_0 = true,
    } } });
}

test "after crashAndReboot, awaitHeal still returns" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.crashAndReboot(.power_loss);
            try env.awaitHeal();
            try testing.expect(env.nowNs() <= std.time.ns_per_s + 2 * std.time.ns_per_ms);
        }
    }.run, .{ .iterations = 50, .nodes = 2, .chaos = .{ .duration_max_ns = std.time.ns_per_s } });
}

/// A file operation now and then, for an armed crash to come at.
fn busy(env: *Env) anyerror!void {
    while (true) {
        if (Io.Dir.cwd().createFile(env.io, "busy", .{})) |f| f.close(env.io) else |_| {}
        try env.io.sleep(.fromMilliseconds(3), .awake);
    }
}

fn busyAgain(env: *Env, node: tardis.NodeId) anyerror!void {
    try env.spawnOn(node, busy, .{env});
}

test "chaos never takes back a crash the test armed, nor leaves one of its own behind" {
    const T = struct {
        var ours: u32 = 0;
        fn run(env: *Env) !void {
            for (1..3) |n| try busyAgain(env, @intCast(n));
            try env.io.sleep(.fromMilliseconds(400), .awake);
            env.crashAt(.{ .node = 2, .after_file_ops = 1000 });
            try env.awaitHeal();
            // 1000 operations take longer than chaos lasts.
            try testing.expect(env.crashArmed());
            ours += 1;
        }
        fn reboot(env: *Env) !void {
            for (1..3) |n| try busyAgain(env, @intCast(n));
            try env.io.sleep(.fromMilliseconds(300), .awake);
            try env.crashAndReboot(.power_loss);
            for (1..3) |n| try busyAgain(env, @intCast(n));
            const was = env.nodeCrashCount(1) + env.nodeCrashCount(2);
            try env.io.sleep(.fromSeconds(1), .awake);
            try testing.expectEqual(was, env.nodeCrashCount(1) + env.nodeCrashCount(2));
        }
    };
    T.ours = 0;
    const o: tardis.Options = .{ .iterations = 200, .nodes = 3, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{
        .partitions = false,
        .crashes = true,
        .recovery_crashes = true,
        .restart = busyAgain,
    } } };
    try tardis.check(testing.allocator, T.run, o);
    try testing.expect(T.ours >= 200);
    try tardis.check(testing.allocator, T.reboot, o);
}

fn processAgain(env: *Env, p: tardis.ProcessId) anyerror!void {
    _ = try env.spawnProcess(p.node, busy, .{env});
}

test "a killed process that could not be replaced is not killed" {
    const T = struct {
        var used_up: u32 = 0;
        fn run(env: *Env) !void {
            const first = try env.spawnProcess(1, busy, .{env});
            _ = first;
            try env.awaitHeal();
            if (env.sim.procs_next[1] == 16) used_up += 1;
            var alive: u32 = 0;
            for (1..16) |n| alive += @intFromBool(env.processAlive(.{ .node = 1, .number = @intCast(n) }));
            try testing.expectEqual(1, alive);
        }
    };
    T.used_up = 0;
    const s20 = 20 * std.time.ns_per_s;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 20, .nodes = 2, .chaos = .{ .duration_min_ns = s20, .duration_max_ns = s20, .nemesis = .{
        .partitions = false,
        .process_kills = true,
        .process_killed = processAgain,
    } } });
    try testing.expect(T.used_up > 0);
}

test "a slow or a full disk of the setup is so in every run of a warm start; a nemesis heals disks" {
    var report: tardis.WarmReport = .{};
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try testing.expectEqual(5, env.sim.nodes[0].disk_extra_ns);
            try testing.expectError(error.NoSpaceLeft, env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" }));
        }
    }.run, .{ .iterations = 20, .warm_report = &report, .setup = struct {
        fn setup(env: *Env) anyerror!void {
            env.slowDisk(0, 5);
            env.fillDisk(0, true);
        }
    }.setup });
    // The security layer's own state is not in a warm start.
    if (!tardis.security_by_default) try testing.expect(report.restores > 0);
    const T = struct {
        var healed: u32 = 0;
        fn run(env: *Env) !void {
            var full = false;
            while (env.sim.chaos_active) : (try env.io.sleep(.fromMilliseconds(5), .awake)) {
                const now = env.sim.nodes[1].vfs.full;
                if (full and !now and env.sim.chaos_active) healed += 1;
                full = now;
            }
        }
    };
    T.healed = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 50, .nodes = 2, .chaos = .{ .nemesis = .{ .partitions = false, .full_disks = true } } });
    try testing.expect(T.healed > 5);
}

test "a crash of node 0 is a power loss in some runs, a process crash in others" {
    const T = struct {
        var kept: u32 = 0;
        var lost: u32 = 0;
        fn run(env: *Env) !void {
            try env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" });
            while (env.nodeCrashCount(0) == 0 and env.sim.chaos_active) try env.io.sleep(.fromMilliseconds(5), .awake);
            if (env.nodeCrashCount(0) == 0) return;
            var buf: [4]u8 = undefined;
            const got = env.dir.readFile(env.io, "a", &buf) catch "";
            if (got.len == 1) kept += 1 else lost += 1;
        }
    };
    T.kept = 0;
    T.lost = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 200, .nodes = 1, .chaos = .{ .nemesis = .{ .partitions = false, .crashes = true, .node_0 = true } } });
    // A power loss keeps it in some runs too.
    try testing.expect(T.lost > 20 and T.kept > 20);
}
