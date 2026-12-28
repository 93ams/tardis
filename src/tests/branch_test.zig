//! `Explore.branching`: going on from the middle of a run (`plan5.md` item
//! 18; revision 224).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

fn with(explore: tardis.Explore, iterations: u32, report: ?*tardis.ExploreReport) tardis.Options {
    return .{ .iterations = iterations, .explore = explore, .determinism_check_every = 0, .report = false, .explore_report = report };
}

/// A state one run in 1,000 comes to, and in it a mistake one in 200 makes:
/// one run in 200,000 does both. The first says when it is there.
fn rareThenRare(env: *Env) !void {
    const io = env.io;
    for (0..20) |_| _ = try env.fuzz(u8);
    env.sometimes("a leader", true);
    if (try env.fuzz(u32) % 1000 != 7) return;
    env.cover("two leaders", 1);
    // What follows takes some draws of its own.
    for (0..5) |_| {
        try io.sleep(.fromMicroseconds(1 + try env.fuzz(u16) % 50), .awake);
    }
    try env.always("both wrote", try env.fuzz(u32) % 200 != 3);
}

test "branching: a bug behind a rare state is found in fewer runs than from the start" {
    var report: tardis.ExploreReport = .{};
    var shrunk: tardis.ShrinkReport = .{};
    var o = with(.branching, 10_000, &report);
    o.shrink_report = &shrunk;
    var total: u32 = 0;
    for (0..5) |i| {
        o.campaign_seed = i;
        try testing.expectError(error.AssertionFailed, tardis.check(gpa, rareThenRare, o));
        total += report.failed_at.?;
        try testing.expect(report.places_named >= 2 and report.branched_runs > 0);
        // Two decisions are left: the one before the branch and the one after.
        try testing.expect(shrunk.shrunk and shrunk.after == 2);
        try testing.expectError(error.AssertionFailed, tardis.check(gpa, rareThenRare, .{ .replay = shrunk.token(), .report = false, .shrink = false }));
    }
    if (loud) std.debug.print("branching: {d} runs for five\n", .{total});
    // From the start, no campaign finds it in as many runs as all of them took.
    o.explore = .random;
    o.iterations = total;
    for (0..5) |i| {
        o.campaign_seed = i;
        try tardis.check(gpa, rareThenRare, o);
    }
}

const loud = false;

/// Twelve steps of one in eight, each of which can only be made after the
/// one before.
fn stairs(env: *Env) !void {
    for (0..12) |step| {
        if (try env.fuzz(u32) % 8 != 5) return;
        env.cover("step", step);
    }
    return error.AtTheTop;
}

test "branching: from place to place, and the run as found replays too" {
    var log: tardis.FailureLog = .{};
    var report: tardis.ExploreReport = .{};
    var o = with(.branching, 4000, &report);
    o.shrink = false;
    o.keep_going = &log;
    try testing.expectError(error.AtTheTop, tardis.check(gpa, stairs, o));
    if (loud) std.debug.print("stairs: first at {d}\n", .{log.entries[0].iteration});
    const token = log.entries[0].token();
    try testing.expect(std.mem.indexOf(u8, token, ":*:6272616e") != null);
    try testing.expectError(error.AtTheTop, tardis.check(gpa, stairs, .{ .replay = token, .report = false, .shrink = false }));
    try tardis.check(gpa, stairs, with(.random, 4000, null));
}

/// Names no place: the events lead.
fn unnamed(env: *Env) !void {
    const io = env.io;
    var n: u32 = 0;
    while (try env.fuzz(u32) % 6 == 5) : (n += 1) {
        var name: [2]u8 = .{ 'f', 'a' + @as(u8, @intCast(@min(n, 20))) };
        try env.dir.writeFile(io, .{ .sub_path = &name, .data = "x" });
        if (n == 7) return error.EightFiles;
    }
}

test "branching: without named places it goes on from new events" {
    var report: tardis.ExploreReport = .{};
    var o = with(.branching, 6000, &report);
    o.faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 };
    o.swarm = false;
    try testing.expectError(error.EightFiles, tardis.check(gpa, unnamed, o));
    if (loud) std.debug.print("unnamed: {d} runs\n", .{report.failed_at.?});
    try testing.expectEqual(0, report.places_named);
    o.explore = .random;
    try tardis.check(gpa, unnamed, o);
}

/// Setup draws, the network, a crash and more than one persona.
fn everything(env: *Env) !void {
    const io = env.io;
    const crashes = env.crashCount();
    env.dir.writeFile(io, .{ .sub_path = "a", .data = "hello" }) catch {};
    if (try env.fuzz(u8) % 16 == 3) {
        env.cover("crash", env.crashCount());
        try env.crashAndReboot(.power_loss);
    }
    var g: Io.Group = .init;
    for (0..2) |i| try g.concurrent(io, struct {
        fn f(e: *Env, me: usize) void {
            for (0..3) |_| {
                e.io.sleep(.fromMicroseconds(1 + @as(u32, e.fuzz(u8) catch 0)), .awake) catch return;
                e.cover("task", me);
            }
        }
    }.f, .{ env, i });
    try g.await(io);
    env.cover("crashed", env.crashCount() - crashes);
}

test "branching: runs repeat, on every persona and after setup" {
    var o = with(.branching, 300, null);
    o.determinism_check_every = 1;
    o.personas = &.{ .linux_ext4, .linux_xfs, .macos_apfs };
    o.setup = struct {
        fn f(env: *Env) !void {
            for (0..10) |_| _ = try env.fuzz(u8);
            env.cover("setup", 1);
            try env.dir.writeFile(env.io, .{ .sub_path = "s", .data = "x" });
        }
    }.f;
    try tardis.check(gpa, everything, o);
}

const Seen = struct { iteration: u32, persona: tardis.Persona, same: u32 = 0 };
var seen: std.AutoArrayHashMapUnmanaged(u64, Seen) = .empty;

/// A run that goes on from a place is, up to there, the run that came to it:
/// the iteration it is told of and the persona too.
fn whose(env: *Env) !void {
    const e = try seen.getOrPut(gpa, env.seed);
    if (!e.found_existing) e.value_ptr.* = .{ .iteration = env.iteration, .persona = env.persona };
    try testing.expectEqual(e.value_ptr.iteration, env.iteration);
    try testing.expectEqual(e.value_ptr.persona, env.persona);
    e.value_ptr.same += 1;
    _ = try env.fuzz(u64);
    env.cover("began", 1);
    _ = try env.fuzz(u64);
}

test "branching: up to the place it is the same run, of the same iteration and persona" {
    defer seen.clearAndFree(gpa);
    var o = with(.branching, 200, null);
    o.shrink = false;
    o.personas = &.{ .linux_ext4, .linux_xfs };
    try tardis.check(gpa, whose, o);
    var most: u32 = 0;
    for (seen.values()) |s| most = @max(most, s.same);
    try testing.expect(most > 10);
}

/// Needs three rare steps. How much is drawn between them does not matter,
/// and a run with less of it comes to each step after fewer draws.
fn between(env: *Env) !void {
    for (0..3) |step| {
        for (0..try env.fuzz(u8) % 32) |_| _ = try env.fuzz(u16);
        if (try env.fuzz(u32) % 40 != 5) return;
        env.cover("step", step);
        if (try env.fuzz(u8) % 2 == 0) _ = try env.fuzz(u8);
    }
    return error.Third;
}

test "branching: what is found shrinks to the steps that matter" {
    for (0..5) |campaign| {
        var shrunk: tardis.ShrinkReport = .{};
        var o = with(.branching, 4000, null);
        o.campaign_seed = campaign;
        o.shrink_report = &shrunk;
        try testing.expectError(error.Third, tardis.check(gpa, between, o));
        if (loud) std.debug.print("between: {any} {d} -> {d}\n", .{ shrunk.shrunk, shrunk.before, shrunk.after });
        try testing.expect(shrunk.shrunk and shrunk.after < 15);
        try testing.expectError(error.Third, tardis.check(gpa, between, .{ .replay = shrunk.token(), .report = false, .shrink = false }));
    }
}

/// How often each campaign finds it, and how many runs drew something new.
fn compare(comptime body: fn (*Env) anyerror!void, setup: ?*const fn (*Env) anyerror!void) ![2]u32 {
    var found: [2]u32 = @splat(0);
    for (0..20) |campaign| for ([_]tardis.Explore{ .random, .branching }, 0..) |explore, i| {
        var o = with(explore, 1000, null);
        o.campaign_seed = campaign;
        o.shrink = false;
        o.setup = setup;
        setups.clearRetainingCapacity();
        tardis.check(gpa, body, o) catch |err| switch (err) {
            error.Bug => found[i] += 1,
            else => return err,
        };
        if (setup != null) try testing.expectEqual(1, setups.count());
    };
    if (loud) std.debug.print("found {any}\n", .{found});
    return found;
}
var setups: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;

fn oneIn500(env: *Env) !void {
    var h: u64 = 0;
    for (0..4) |_| h = tardis.decide.mix(h, try env.fuzz(u64));
    if (h % 500 == 3) return error.Bug;
    // Nothing is drawn after it: there is nothing to go on from.
    env.cover("done", 1);
}

fn drawingSetup(env: *Env) !void {
    var h: u64 = 0;
    env.cover("setup", 1);
    for (0..10) |i| {
        try env.dir.writeFile(env.io, .{ .sub_path = &.{'a' + @as(u8, @intCast(i))}, .data = "x" });
        h = tardis.decide.mix(h, try env.fuzz(u64));
    }
    try setups.put(gpa, h, {});
}

test "branching: a last place, and one in setup, cost no runs" {
    defer setups.clearAndFree(gpa);
    for ([_][2]u32{ try compare(oneIn500, null), try compare(oneIn500, drawingSetup) }) |found| {
        try testing.expect(found[0] >= 12);
        try testing.expect(found[1] + 5 >= found[0]);
    }
}

test "branching: the report is of the last campaign" {
    var report: tardis.ExploreReport = .{};
    try testing.expectError(error.Bug, tardis.check(gpa, struct {
        fn f(_: *Env) !void {
            return error.Bug;
        }
    }.f, with(.branching, 5, &report)));
    try testing.expectEqual(0, report.failed_at);
    try tardis.check(gpa, struct {
        fn f(_: *Env) !void {}
    }.f, with(.branching, 5, &report));
    try testing.expectEqual(null, report.failed_at);
}
