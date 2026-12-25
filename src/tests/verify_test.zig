//! Verdicts and bounded preemptions (plan4.md M2 and P4).

const std = @import("std");
const tardis = @import("../root.zig");
const testing = std.testing;
const Env = tardis.Env;
const Kind = tardis.Verdict.Kind;
const Reason = tardis.Verdict.Reason;
const gpa = testing.allocator;

/// Nothing is drawn but the scheduler's choices and preemptions.
const quiet: tardis.Options = .{
    .swarm = false,
    .async_inline_ppm = 0,
    .faults = .{
        .short_io_ppm = 0,
        .spurious_wakeup_ppm = 0,
        .io_latency_min_ns = 0,
        .io_latency_max_ns = 0,
        .datagram_loss_ppm = 0,
        .datagram_duplicate_ppm = 0,
    },
    .net = .{ .latency_min_ns = 100_000, .latency_max_ns = 100_000 },
    .report = false,
};

fn reasons(list: []const Reason) std.EnumSet(Reason) {
    var set: std.EnumSet(Reason) = .empty;
    for (list) |r| set.insert(r);
    return set;
}

fn with(o: tardis.Options, comptime name: []const u8, value: anytype) tardis.Options {
    var c = o;
    @field(c, name) = value;
    return c;
}

// --- a counter two tasks add to -------------------------------------------

/// Two tasks each add 1 to a counter, `atomic` in one step or by a load and
/// a store, with `extra` operations before.
fn Counter(comptime whole: bool, comptime extra: u32) type {
    return struct {
        const Shared = struct { n: tardis.atomic.Value(u32) = .init(0), pad: tardis.atomic.Value(u32) = .init(0) };

        fn add(c: *Shared) void {
            for (0..extra) |_| _ = c.pad.load(.seq_cst);
            if (whole) {
                _ = c.n.fetchAdd(1, .seq_cst);
            } else {
                const seen = c.n.load(.seq_cst);
                c.n.store(seen + 1, .seq_cst);
            }
        }

        fn body(env: *Env) !void {
            const io = env.io;
            var c: Shared = .{};
            var a = try io.concurrent(add, .{&c});
            var b = try io.concurrent(add, .{&c});
            a.await(io);
            b.await(io);
            env.sometimes("both added", c.n.load(.seq_cst) == 2);
            try env.always("no update is lost", c.n.load(.seq_cst) == 2);
        }
    };
}

test "verify: a counter added to in one step is proved" {
    const v = try tardis.verify(gpa, Counter(true, 0).body, quiet, .{});
    try testing.expectEqual(Kind.proved_within_bounds, v.verdict);
    try testing.expectEqual(@as(usize, 0), v.reasons.count());
    try testing.expect(v.search.complete and !v.search.depth_bounded);
    try testing.expectEqual(@as(u32, 1), v.witnesses_hit);
    try testing.expect(v.counterexample == null);
}

test "verify: a lost update is disproved by one preemption, and its token replays" {
    const v = try tardis.verify(gpa, Counter(false, 0).body, quiet, .{ .preemptions_max = 1 });
    try testing.expectEqual(Kind.disproved, v.verdict);
    const c = &v.counterexample.?;
    try testing.expectEqual(@as(anyerror, error.AssertionFailed), c.err);
    try testing.expect(c.uses.contains(.preemption));
    try testing.expectEqual(@as(u32, 1), c.preemptions);
    try testing.expectEqual(@as(u32, 0), c.faults);
    try testing.expect(!c.simulator_limit);
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, Counter(false, 0).body, with(quiet, "replay", @as(?[]const u8, c.token()))));

    // No preemption, no lost update: the bound is what the claim rests on,
    // and the verdict says so.
    const none = try tardis.verify(gpa, Counter(false, 0).body, quiet, .{ .preemptions_max = 0 });
    try testing.expectEqual(Kind.proved_within_bounds, none.verdict);
    try testing.expect(none.search.preemption_bounded);
}

fn executions(comptime extra: u32, k: ?u16, depth: u16) !tardis.ExhaustiveResult {
    const r = try tardis.exhaustive(gpa, Counter(true, extra).body, quiet, .{ .depth_max = depth, .preemptions_max = k, .executions_max = 1 << 18 });
    try testing.expectEqual(@as(?anyerror, null), r.failure);
    return r;
}

test "exhaustive: with preemptions bounded the executions grow as a power of the length" {
    // Measured. Doubling the length of a run about doubles the executions
    // at one preemption, and about multiplies them by four at two.
    inline for (.{
        .{ 1, 8, 150 },   .{ 1, 16, 278 },    .{ 1, 32, 534 },
        .{ 2, 8, 4_477 }, .{ 2, 16, 15_533 },
    }) |row| {
        const k, const n, const want = row;
        const r = try executions(n, k, 24);
        try testing.expect(r.complete and !r.depth_bounded and r.preemption_bounded);
        try testing.expectEqual(@as(u32, want), r.executions);
    }
    // Every preemption point a decision like any other: not even the
    // shortest fits.
    const all = try executions(8, null, 12);
    try testing.expect(all.depth_bounded);
}

/// The orders in which three tasks' two steps each can fall.
var orders: std.AutoHashMapUnmanaged(u32, void) = .empty;

fn threeTasks(env: *Env) !void {
    const io = env.io;
    const S = struct {
        step: tardis.atomic.Value(u32) = .init(0),
        order: u32 = 1,
        fn run(s: *@This(), id: u32) void {
            for (0..2) |_| {
                _ = s.step.fetchAdd(1, .seq_cst);
                s.order = s.order * 4 + id;
            }
        }
    };
    var s: S = .{};
    var a = try io.concurrent(S.run, .{ &s, 1 });
    var b = try io.concurrent(S.run, .{ &s, 2 });
    var c = try io.concurrent(S.run, .{ &s, 3 });
    a.await(io);
    b.await(io);
    c.await(io);
    try orders.put(gpa, s.order, {});
}

test "exhaustive: the orders a preemption bound gives are the ones counted by hand" {
    defer orders.deinit(gpa);
    // The orders of aabbcc are 6! / (2! 2! 2!) = 90. Three tasks without a
    // preemption run one after another: 3! = 6. Each preemption cuts one
    // task's stretch: 18 orders have four stretches, 36 five, 30 six.
    for ([_]usize{ 6, 6 + 18, 6 + 18 + 36, 90 }, 0..) |want, k| {
        for ([_]bool{ false, true }) |merge| {
            orders.clearRetainingCapacity();
            // More tasks than `outcomes_max`: each is picked all the same.
            const r = try tardis.exhaustive(gpa, threeTasks, quiet, .{ .depth_max = 40, .outcomes_max = 2, .preemptions_max = @intCast(k), .merge = merge });
            try testing.expectEqual(@as(?anyerror, null), r.failure);
            try testing.expect(r.complete and !r.depth_bounded);
            try testing.expectEqual(want, orders.count());
            if (merge and k > 0 and !tardis.security_by_default) try testing.expect(r.merged > 0);
        }
    }
}

test "exhaustive: reducing is refused under a bound" {
    try testing.expectError(error.ReduceWithBound, tardis.exhaustive(gpa, Counter(true, 0).body, quiet, .{ .reduce = true, .preemptions_max = 1 }));
    try testing.expectError(error.ReduceWithBound, tardis.exhaustive(gpa, Counter(true, 0).body, quiet, .{ .reduce = true, .faults_max = 1 }));
}

// --- faults ----------------------------------------------------------------

/// Writes a file, trying `tries` times. It fails when every try does.
fn Writer(comptime tries: u32) type {
    return struct {
        fn body(env: *Env) !void {
            const io = env.io;
            var f = try env.dir.createFile(io, "f", .{});
            defer f.close(io);
            var done = false;
            for (0..tries) |_| {
                f.writePositionalAll(io, "x", 0) catch continue;
                done = true;
                break;
            }
            try env.always("written", done);
        }
    };
}

const io_errors: tardis.Options = blk: {
    var o = quiet;
    o.faults.io_error_ppm = 10_000;
    break :blk o;
};

test "verify: faults are bounded, and a counterexample names what it needs" {
    const ok = try tardis.verify(gpa, Writer(3).body, io_errors, .{ .faults_max = 2 });
    try testing.expectEqual(Kind.proved_within_bounds, ok.verdict);
    try testing.expect(ok.search.fault_bounded);

    const bad = try tardis.verify(gpa, Writer(3).body, io_errors, .{ .faults_max = 3 });
    try testing.expectEqual(Kind.disproved, bad.verdict);
    const c = &bad.counterexample.?;
    try testing.expectEqual(@as(u32, 3), c.faults);
    try testing.expect(c.uses.eql(.initOne(.io_error)));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, Writer(3).body, with(io_errors, "replay", @as(?[]const u8, c.token()))));
}

// --- what keeps a verdict from being a proof --------------------------------

fn wide(env: *Env) !void {
    try testing.expect(try env.fuzz(u32) >= 0);
}

fn neverHolds(env: *Env) !void {
    env.sometimes("the case came up", false);
}

fn nothing(_: *Env) !void {}

var flips: u32 = 0;
fn flaky(env: *Env) !void {
    flips += 1;
    env.io.sleep(.fromNanoseconds(flips), .awake) catch {};
}

fn exhausted(_: *Env) !void {
    return error.LinearizabilityUnknown;
}

fn expectVerdict(want: Kind, why: []const Reason, v: tardis.Verdict) !void {
    try testing.expectEqual(want, v.verdict);
    try testing.expect(v.reasons.eql(reasons(why)));
}

test "verify: each thing left out is named" {
    try expectVerdict(.not_refuted, &.{.wide_draw}, try tardis.verify(gpa, wide, quiet, .{}));
    try expectVerdict(.not_refuted, &.{.witness_missing}, try tardis.verify(gpa, neverHolds, quiet, .{}));
    try expectVerdict(.not_refuted, &.{.determinism_unchecked}, try tardis.verify(gpa, nothing, with(quiet, "determinism_check_every", @as(u32, 0)), .{}));
    try expectVerdict(.not_refuted, &.{.executions_max}, try tardis.verify(gpa, Counter(true, 0).body, quiet, .{ .executions_max = 3 }));
    try expectVerdict(.not_refuted, &.{.depth_max}, try tardis.verify(gpa, Counter(true, 0).body, quiet, .{ .depth_max = 1 }));
    try expectVerdict(.inconclusive, &.{.inconclusive_run}, try tardis.verify(gpa, exhausted, quiet, .{}));
    try expectVerdict(.inconclusive, &.{.not_deterministic}, try tardis.verify(gpa, flaky, quiet, .{}));

    const named = try tardis.verify(gpa, nothing, quiet, .{ .witnesses = &.{"never declared"} });
    try expectVerdict(.not_refuted, &.{.witness_missing}, named);
    try testing.expectEqualStrings("never declared", named.witnessesMissing()[0]);
}

// --- latency classes ---------------------------------------------------------

/// How long the write below took, in each execution.
var took: std.AutoArrayHashMapUnmanaged(i96, void) = .empty;

fn oneMillisecond(io: std.Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

fn writeDuringSleep(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "f", .{});
    defer f.close(io);
    var t = try io.concurrent(oneMillisecond, .{io});
    const start = std.Io.Clock.awake.now(io);
    try io.sleep(.fromNanoseconds(10), .awake); // the other task sleeps by now
    try f.writePositionalAll(io, "x", 0); // takes 1 us to 10 ms
    try took.put(gpa, start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, {});
    t.await(io);
}

const wide_latency: tardis.Options = blk: {
    var o = quiet;
    o.faults.io_latency_min_ns = 1_000;
    o.faults.io_latency_max_ns = 10_000_000;
    break :blk o;
};

test "verify: latency classes make a range enumerable, with what is due before, at and after" {
    defer took.deinit(gpa);
    const range = try tardis.verify(gpa, writeDuringSleep, wide_latency, .{ .depth_max = 24 });
    try testing.expectEqual(Kind.not_refuted, range.verdict);
    try testing.expect(range.reasons.eql(reasons(&.{.wide_draw})));
    try testing.expect(range.search.unenumerated_classes.eql(.initOne(.latency)));

    took.clearRetainingCapacity();
    // Five latencies are more than `outcomes_max`, which does not apply.
    const v = try tardis.verify(gpa, writeDuringSleep, with(wide_latency, "latency_classes", true), .{ .depth_max = 24, .outcomes_max = 2, .preemptions_max = 0 });
    try testing.expectEqual(Kind.proved_within_bounds, v.verdict);
    const ms = 1_000_000;
    const want = [_]i96{ 10 + 1_000, ms - 1, ms, ms + 1, 10 + 10 * ms };
    for (want) |ns| try testing.expect(took.contains(ns));
    try testing.expectEqual(want.len, took.count());
}

/// Two increments that overlap only when the write ends as the sleep does.
fn tie(env: *Env) !void {
    const io = env.io;
    const S = struct {
        fn late(i: std.Io, n: *tardis.atomic.Value(u32)) void {
            oneMillisecond(i);
            add(n);
        }
        fn add(n: *tardis.atomic.Value(u32)) void {
            const seen = n.load(.seq_cst);
            n.store(seen + 1, .seq_cst);
        }
    };
    var f = try env.dir.createFile(io, "f", .{});
    defer f.close(io);
    var n: tardis.atomic.Value(u32) = .init(0);
    var t = try io.concurrent(S.late, .{ io, &n });
    try io.sleep(.fromNanoseconds(10), .awake);
    try f.writePositionalAll(io, "x", 0);
    S.add(&n);
    t.await(io);
    try env.always("no update is lost", n.load(.seq_cst) == 2);
}

test "verify: a bug that needs two things due at once is found, and replays" {
    const o = with(wide_latency, "latency_classes", true);
    const v = try tardis.verify(gpa, tie, o, .{ .depth_max = 24, .preemptions_max = 1 });
    try testing.expectEqual(Kind.disproved, v.verdict);
    const c = &v.counterexample.?;
    try testing.expect(c.uses.contains(.latency) and c.uses.contains(.preemption));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, tie, with(o, "replay", @as(?[]const u8, c.token()))));
}

// --- what a body may read, and other options ---------------------------------

fn onlyFirst(env: *Env) !void {
    if (env.iteration == 0) return Counter(false, 0).body(env);
}

fn notFirst(env: *Env) !void {
    if (env.iteration != 0) return error.NotFirst;
}

test "verify: every execution is iteration 0, as a replay is" {
    const v = try tardis.verify(gpa, onlyFirst, quiet, .{});
    try testing.expectEqual(Kind.disproved, v.verdict);
    try testing.expectEqual(Kind.proved_within_bounds, (try tardis.verify(gpa, notFirst, quiet, .{})).verdict);
}

test "verify: priorities are refused, since a token of the search would not replay under them" {
    try testing.expectError(error.UnsupportedSchedule, tardis.verify(gpa, nothing, with(quiet, "schedule", .pct), .{}));
}

/// Loses what it wrote and did not sync.
fn unsynced(env: *Env) !void {
    const io = env.io;
    {
        var f = try env.dir.createFile(io, "f", .{});
        defer f.close(io);
        try f.writePositionalAll(io, "x", 0);
    }
    try env.crashAndReboot(.power_loss);
    var f = env.dir.openFile(io, "f", .{}) catch return error.Lost;
    f.close(io);
}

test "verify: a loss in a crash is named, and replays" {
    const v = try tardis.verify(gpa, unsynced, quiet, .{ .outcomes_max = 16 });
    try testing.expectEqual(Kind.disproved, v.verdict);
    const c = &v.counterexample.?;
    try testing.expectEqual(@as(anyerror, error.Lost), c.err);
    try testing.expect(c.uses.eql(.initOne(.crash_survival)));
    try testing.expectError(error.Lost, tardis.check(gpa, unsynced, with(quiet, "replay", @as(?[]const u8, c.token()))));
}

test "verify: a rate that always strikes is said, and draws past draws_max are no wide draw" {
    var o = quiet;
    o.faults.io_error_ppm = 1_000_000;
    const v = try tardis.verify(gpa, Writer(1).body, o, .{ .faults_max = 0 });
    try testing.expectEqual(Kind.disproved, v.verdict);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try v.write(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "faults.io_error_ppm is 1,000,000") != null);
    try expectVerdict(.not_refuted, &.{.depth_max}, try tardis.verify(gpa, Counter(true, 0).body, quiet, .{ .draws_max = 5 }));
}

// --- merging and weak stores ---------------------------------------------------

/// Both loads, and who was done first.
var outcomes: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;

fn storeBuffers(env: *Env) !void {
    const io = env.io;
    const S = struct {
        flags: [2]tardis.atomic.Value(u32) = @splat(.init(0)),
        saw: [2]u32 = undefined,
        first: ?u32 = null,
        fn run(s: *@This(), e: *Env, me: u32) void {
            s.flags[me].store(1, .monotonic);
            s.saw[me] = s.flags[1 - me].load(.monotonic);
            var f = e.dir.createFile(e.io, if (me == 0) "a" else "b", .{}) catch return;
            f.close(e.io);
            if (s.first == null) s.first = me;
        }
    };
    var s: S = .{};
    var a = try io.concurrent(S.run, .{ &s, env, 0 });
    var b = try io.concurrent(S.run, .{ &s, env, 1 });
    a.await(io);
    b.await(io);
    try outcomes.put(gpa, s.saw[0] * 4 + s.saw[1] * 2 + (s.first orelse 9), {});
}

test "exhaustive: merging loses no outcome of weak stores (revision 196)" {
    defer outcomes.deinit(gpa);
    var seen: [2]usize = undefined;
    for ([_]bool{ false, true }, &seen) |merge, *n| {
        outcomes.clearRetainingCapacity();
        const r = try tardis.exhaustive(gpa, storeBuffers, quiet, .{ .depth_max = 40, .preemptions_max = 2, .merge = merge });
        try testing.expectEqual(@as(?anyerror, null), r.failure);
        try testing.expect(r.complete);
        n.* = outcomes.count();
    }
    try testing.expectEqual(@as(usize, 8), seen[0]);
    try testing.expectEqual(seen[0], seen[1]);
}

// --- the report ---------------------------------------------------------------

test "verify: the verdict in words and as JSON" {
    const v = try tardis.verify(gpa, Counter(false, 0).body, quiet, .{ .preemptions_max = 1 });
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try v.write(&out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "verdict: disproved") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "it needs: preemption") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), v.counterexample.?.token()) != null);

    out.clearRetainingCapacity();
    try v.writeJson(&out.writer);
    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, out.written(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("disproved", root.get("verdict").?.string);
    try testing.expectEqualStrings(v.counterexample.?.token(), root.get("counterexample").?.object.get("token").?.string);
    const a = root.get("assumptions").?.object;
    try testing.expectEqual(@as(i64, 1), a.get("preemptions_max").?.integer);
    try testing.expectEqual(@as(i64, 100_000), a.get("net").?.object.get("latency_max_ns").?.integer);
}
