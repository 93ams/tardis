//! `Options.explain` (revision 209): what a shrunk failure needs, and what
//! told it from the nearest run that passes.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;

fn explained(comptime body: fn (*Env) anyerror!void, options: tardis.Options, want: anyerror) !tardis.explain.Explanation {
    var report: tardis.ShrinkReport = .{};
    var o = options;
    o.report = false;
    o.explain = true;
    o.shrink_report = &report;
    try testing.expectError(want, tardis.check(testing.allocator, body, o));
    // The token is the shrunk run's still.
    o.replay = report.token();
    o.explain = null;
    const e = report.explanation.?;
    o.shrink_report = null;
    try testing.expectError(want, tardis.check(testing.allocator, body, o));
    var last: ?u8 = null;
    for (e.slice(), 0..) |*d, i| {
        if (d.next) |*n| try testing.expectEqual(d.task, n.task);
        if (d.without == .passes and !tardis.explain.setting(d.class)) last = @intCast(i);
    }
    if (last) |i| try testing.expectEqual(i, e.told_apart);
    return e;
}

fn unsynced(env: *Env) !void {
    const io = env.io;
    {
        const f = try env.dir.createFile(io, "a", .{});
        defer f.close(io);
        try f.sync(io);
        const d = try env.dir.openFile(io, ".", .{ .allow_directory = true });
        defer d.close(io);
        try d.sync(io);
        try f.writePositionalAll(io, "data", 0);
    }
    try env.crashAndReboot(.power_loss);
    var buf: [8]u8 = undefined;
    if (!std.mem.eql(u8, try env.dir.readFile(io, "a", &buf), "data")) return error.Lost;
}

test "a missing sync: what the crash left tells the runs apart" {
    const e = try explained(unsynced, .{ .iterations = 200 }, error.Lost);
    const d = e.decision().?;
    try testing.expectEqual(.crash_survival, d.class);
    try testing.expectEqual(.passes, d.without);
    // Without any decision it keeps the run passes: none is idle.
    for (e.slice()) |*x| try testing.expectEqual(.passes, x.without);
    try testing.expect(d.events_before > 0);
}

fn alwaysWrong(_: *Env) !void {
    return error.Wrong;
}

test "a failure that needs nothing says so" {
    const e = try explained(alwaysWrong, .{ .iterations = 3 }, error.Wrong);
    try testing.expectEqual(0, e.len);
    try testing.expectEqual(null, e.decision());
}

fn race(env: *Env) !void {
    var n: u32 = 0;
    var g: Io.Group = .init;
    defer g.cancel(env.io);
    for (0..2) |_| try g.concurrent(env.io, add, .{&n});
    try g.await(env.io);
    if (n != 2) return error.LostUpdate;
}

var before_draw: u64 = 0;

fn oneInput(env: *Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" });
    before_draw = env.sim.trace.count;
    if (try env.fuzz(u8) > 10) return error.Big;
}

test "where a decision is made: after the events the two runs share" {
    const e = try explained(oneInput, .{ .iterations = 100, .swarm = false, .faults = .{ .short_io_ppm = 0 } }, error.Big);
    try testing.expectEqual(1, e.len);
    try testing.expectEqual(before_draw, e.slice()[0].events_before);
}

/// Two short writes, both needed.
fn twice(env: *Env) !void {
    const f = try env.dir.createFile(env.io, "a", .{});
    defer f.close(env.io);
    const n = try f.writePositional(env.io, &.{"12345678"}, 0);
    const m = try f.writePositional(env.io, &.{"12345678"}, 0);
    if (n < 8 and m < 8) return error.BothShort;
}

test "of two faults the last is named, since the runs share more before it" {
    const e = try explained(twice, .{ .iterations = 500, .swarm = false }, error.BothShort);
    try testing.expectEqual(2, e.len);
    try testing.expectEqual(1, e.told_apart);
    try testing.expect(e.slice()[0].events_before < e.slice()[1].events_before);
}

fn add(n: *u32) void {
    const was = n.*;
    tardis.yield();
    n.* = was + 1;
}

test "a race: a switch between tasks" {
    const e = try explained(race, .{ .iterations = 200 }, error.LostUpdate);
    const class = e.decision().?.class;
    try testing.expect(class == .preemption or class == .task_order);
}

fn inputLast(env: *Env) !void {
    const f = try env.dir.createFile(env.io, "a", .{ .read = true });
    defer f.close(env.io);
    const n = try f.writePositional(env.io, &.{"12345678"}, 0);
    if (try env.fuzz(u8) > 10 and n < 8) return error.Short;
}

test "an input drawn after the fault is not what is named" {
    const e = try explained(inputLast, .{ .iterations = 500 }, error.Short);
    try testing.expectEqual(.input, e.slice()[e.len - 1].class);
    try testing.expectEqual(.passes, e.slice()[e.len - 1].without);
    const d = e.decision().?;
    try testing.expectEqual(.short_io, d.class);
    try testing.expectEqual(.write, d.next.?.kind);
    // The class was on in this run, and it is said which.
    var on = false;
    for (e.slice()) |*x| if (x.class == .swarm) {
        try testing.expectEqual(.short_io, x.swarm.?);
        on = true;
    };
    try testing.expect(on);
}

fn otherwise(env: *Env) !void {
    const a = try env.fuzz(bool);
    if (try env.fuzz(bool)) return if (a) error.Both else error.One;
}

test "without a decision a run may fail in another way: that is no passing run" {
    // Of the runs that fail with `Both`, the first input only chooses
    // which way.
    const e = try explained(otherwise, .{ .seed = seed: {
        for (0..200) |s| if (tardis.check(testing.allocator, otherwise, .{ .seed = s, .report = false, .shrink = false })) |_| {} else |err| {
            if (err == error.Both) break :seed s;
        };
        unreachable;
    } }, error.Both);
    try testing.expectEqual(2, e.len);
    try testing.expectEqual(.other, e.slice()[0].without);
    try testing.expectEqual(.passes, e.slice()[1].without);
    try testing.expectEqual(1, e.told_apart);
}

var runs: u32 = 0;

fn counted(env: *Env) !void {
    runs += 1;
    if (try env.fuzz(u8) > 10) return error.Big;
}

test "a failure that is not printed is not explained unless asked" {
    var report: tardis.ShrinkReport = .{};
    var o: tardis.Options = .{ .iterations = 100, .report = false, .shrink_report = &report };
    runs = 0;
    try testing.expectError(error.Big, tardis.check(testing.allocator, counted, o));
    try testing.expectEqual(null, report.explanation);
    const before = runs;
    runs = 0;
    o.explain = true;
    try testing.expectError(error.Big, tardis.check(testing.allocator, counted, o));
    // Once as shrunk, once without its only decision.
    try testing.expectEqual(before + 2, runs);
    try testing.expectEqual(1, report.explanation.?.len);
}

test "a fault class turned on for the run was drawn before the run's first event" {
    const e = try explained(inputLast, .{ .iterations = 500 }, error.Short);
    var seen = false;
    for (e.slice()) |*x| if (x.class == .swarm) {
        seen = true;
        try testing.expectEqual(0, x.time_ns);
        try testing.expectEqual(0, x.events_before);
        try testing.expectEqual(0, x.task);
    };
    try testing.expect(seen);
}

fn crashedLater(env: *Env) !void {
    const io = env.io;
    {
        const f = try env.dir.createFile(io, "a", .{});
        defer f.close(io);
        try f.sync(io);
        const d = try env.dir.openFile(io, ".", .{ .allow_directory = true });
        defer d.close(io);
        try d.sync(io);
        try f.writePositionalAll(io, "data", 0);
    }
    env.crashAt(.{ .mode = .power_loss, .within = 4 });
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, struct {
        fn f(e: *Env) void {
            for (0..4) |_| if (e.dir.openFile(e.io, "a", .{})) |x| x.close(e.io) else |_| {};
        }
    }.f, .{env});
    try g.await(io);
    if (env.crashArmed()) return;
    var buf: [8]u8 = undefined;
    if (!std.mem.eql(u8, try Io.Dir.cwd().readFile(io, "a", &buf), "data")) return error.Lost;
}

test "directed exploration's choice of what a crash leaves is named as that" {
    const e = try explained(crashedLater, .{ .iterations = 200, .explore = .directed }, error.Lost);
    var survival = false;
    for (e.slice()) |*x| survival = survival or x.class == .crash_survival;
    try testing.expect(survival);
}

test "with no time left nothing is tried, and it is said so" {
    var buf: [2048]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    var ring: [1]tardis.trace.Event = undefined;
    const t: tardis.trace.Trace = .init(&ring);
    var e: tardis.explain.Explanation = .{ .len = 1 };
    e.decisions[0] = .{ .key = 1, .time_ns = 0, .task = 0, .node = 0, .events_before = 0 };
    try tardis.explain.write(&e, &w, &t, null, error.Wrong);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "not tried") != null);
}

fn oneOrTheOther(env: *Env) !void {
    env.calls().expect(.sync, .{}, .{ .at_least = 1 });
    env.calls().expect(.rename, .{}, .{ .at_least = 1 });
    if (!try env.fuzz(bool)) return; // the first one is short
    const f = try env.dir.createFile(env.io, "a", .{});
    defer f.close(env.io);
    try f.sync(env.io);
}

test "another expectation broken is another failure, though the error is the same" {
    var i: u64 = 0;
    // A campaign whose first failure is the second expectation.
    const e = while (i < 200) : (i += 1) {
        const e = try explained(oneOrTheOther, .{ .seed = i, .iterations = 1 }, error.ExpectationFailed);
        if (e.len > 0) break e;
    } else return error.NotFound;
    try testing.expectEqual(1, e.len);
    try testing.expectEqual(.other, e.slice()[0].without);
}
