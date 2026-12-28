//! Going on from the middle of a run (revision 224, plan5.md item 18).
//!
//! A bug behind a rare state costs, from the start, the chance of the state
//! times the chance of the bug in it. `Explore.branching` pays the first
//! once: when a run reaches something for the first time (an `env.cover`
//! point, a `sometimes` that held, or a new pair of events), the place is
//! kept, and later runs go there again and on from it with fresh draws.
//!
//! No state is copied. A run is its draws, so a place is the run that
//! reached it and how many draws it had made by then: the new run makes the
//! same draws up to that one, and draws from another seed after it. That is
//! a `decide.Forced` with a key of its own kind (`decide.branchKey`), so a
//! replay token, the regressions file and a kept failure hold it as they
//! hold any forced decision.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");
const explore = @import("explore.zig");

/// A run branches at most so often, each at a place the branch before led to.
pub const branches_max = explore.forced_max;

/// What one run reached, each at the first time.
pub const Reached = struct {
    points: [points_max]Point = undefined,
    len: usize = 0,
    events: usize = 0,
    /// Draws the run had made when the body returned.
    drawn: u64 = std.math.maxInt(u64),
    slots: [slots_max]Slot = @splat(.{}),
    run: u32 = 0,

    pub const points_max = 512;
    /// Of them kept for what the test names.
    const points_named = 128;
    const slots_max = 2 * points_max;
    const Slot = struct { feature: u64 = 0, run: u32 = 0 };

    pub const Point = struct {
        feature: u64,
        /// Draws the run had made.
        draws: u64,
        /// The test named it (`cover`, `sometimes`).
        named: bool,
    };

    pub fn begin(r: *Reached) void {
        r.len = 0;
        r.events = 0;
        r.drawn = std.math.maxInt(u64);
        r.run +%= 1;
        if (r.run == 0) {
            r.slots = @splat(.{});
            r.run = 1;
        }
    }

    pub fn note(r: *Reached, feature: u64, draws: u64, named: bool) void {
        if (r.len == points_max or (!named and r.events == points_max - points_named)) return;
        var i: usize = @intCast(decide.splitmix64(feature) % slots_max);
        while (r.slots[i].run == r.run) : (i = (i + 1) % slots_max) {
            if (r.slots[i].feature == feature) return;
        }
        r.slots[i] = .{ .feature = feature, .run = r.run };
        r.points[r.len] = .{ .feature = feature, .draws = draws, .named = named };
        r.len += 1;
        r.events += @intFromBool(!named);
    }

    pub fn slice(r: *const Reached) []const Point {
        return r.points[0..r.len];
    }
};

pub const Plan = struct { seed: u64, iteration: u32, forced: []const decide.Forced };

const Place = struct {
    named: bool,
    persona_index: u8,
    seed: u64,
    iteration: u32,
    draws: u64,
    /// Runs that came here; runs that went on from here.
    seen: u32 = 1,
    picks: u32 = 0,
    branches: [branches_max]decide.Forced = undefined,
    branches_len: u8 = 0,
};

pub const Branching = struct {
    gpa: Allocator,
    places: std.AutoArrayHashMapUnmanaged(u64, Place) = .empty,
    rng: decide.Decider,
    reached: *Reached,
    plan_buf: [branches_max]decide.Forced = undefined,
    /// Runs that began at a place.
    branched: u32 = 0,
    named: u32 = 0,

    pub const places_max = 4096;
    /// The newest place is the first choice for so many runs.
    const newest_picks = 64;

    pub fn init(gpa: Allocator, campaign_seed: u64) !Branching {
        const reached = try gpa.create(Reached);
        reached.* = .{};
        return .{ .gpa = gpa, .rng = .init(decide.mix(campaign_seed, 0x6272_616E)), .reached = reached };
    }

    pub fn deinit(b: *Branching) void {
        b.places.deinit(b.gpa);
        b.gpa.destroy(b.reached);
    }

    /// The next run on this persona; null for one from the start. The
    /// plan's keys stay valid until the next call.
    pub fn next(b: *Branching, persona_index: u8) ?Plan {
        const p = b.pick(persona_index) orelse return null;
        p.picks +|= 1;
        b.branched += 1;
        const n = p.branches_len;
        @memcpy(b.plan_buf[0..n], p.branches[0..n]);
        // Never 0, which reads as "nothing special" in a token.
        b.plan_buf[n] = .{ .key = decide.branchKey(p.draws).?, .value = b.rng.next(.swarm) | 1 };
        return .{ .seed = p.seed, .iteration = p.iteration, .forced = b.plan_buf[0 .. n + 1] };
    }

    /// Of eight runs, one from the start and one from any place; the rest
    /// from places the test named: half of them from the newest, for it is
    /// where no run went on yet, and half from the one least gone on from.
    /// A test that names none has half its runs from the start.
    fn pick(b: *Branching, persona_index: u8) ?*Place {
        const turn = b.rng.uniform(.swarm, 8);
        if (turn == 0) return null;
        const named = b.least(persona_index, true) orelse
            return if (turn < 4) null else b.least(persona_index, false);
        if (turn == 1) return b.least(persona_index, false) orelse named;
        if (turn < 5) {
            const places = b.places.values();
            var i = places.len;
            while (i > 0) {
                i -= 1;
                const p = &places[i];
                if (p.named and p.persona_index == persona_index) {
                    if (p.picks < newest_picks) return p;
                    break;
                }
            }
        }
        return named;
    }

    /// The place gone on from least, the newest among equals.
    fn least(b: *Branching, persona_index: u8, named: bool) ?*Place {
        var found: ?*Place = null;
        for (b.places.values()) |*p| {
            if (p.named != named or p.persona_index != persona_index) continue;
            if (found) |f| if (p.picks > f.picks) continue;
            found = p;
        }
        return found;
    }

    /// Takes in what a run that passed has reached.
    pub fn observe(b: *Branching, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced) !void {
        for (b.reached.slice()) |r| {
            // A run that went on from here would be the same run again.
            if (r.draws >= b.reached.drawn) continue;
            const key = decide.mix(r.feature, @as(u64, persona_index) << 1 | @intFromBool(r.named));
            if (b.places.getPtr(key)) |p| {
                // Any way there may be a dead end, so every run that came
                // here is the one kept with the same chance.
                p.seen +|= 1;
                if (b.rng.uniform(.swarm, p.seen) != 0) continue;
                const picks = p.picks;
                const seen = p.seen;
                if (place(r, persona_index, seed, iteration, forced)) |new| {
                    p.* = new;
                    p.picks = picks;
                    p.seen = seen;
                }
                continue;
            }
            // Room is left for what the test names.
            if (b.places.count() >= if (r.named) @as(usize, places_max) else places_max / 2) continue;
            const new = place(r, persona_index, seed, iteration, forced) orelse continue;
            try b.places.put(b.gpa, key, new);
            b.named += @intFromBool(r.named);
        }
    }

    /// Null when a run could not branch there: it would be one branch too
    /// many, or too late in the run.
    fn place(r: Reached.Point, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced) ?Place {
        var p: Place = .{ .named = r.named, .persona_index = persona_index, .seed = seed, .iteration = iteration, .draws = r.draws };
        const at = decide.branchKey(r.draws) orelse return null;
        for (forced) |f| {
            // A branch the run had not come to yet is not the way here.
            if (f.key >= at) continue;
            if (p.branches_len == branches_max - 1) return null;
            p.branches[p.branches_len] = f;
            p.branches_len += 1;
        }
        return p;
    }
};

const testing = std.testing;

test "branching: a place is the draws before it, and a new seed after" {
    var b: Branching = try .init(testing.allocator, 1);
    defer b.deinit();
    b.reached.begin();
    b.reached.note(7, 30, true);
    b.reached.note(7, 40, true);
    b.reached.note(8, 50, false);
    try testing.expectEqual(2, b.reached.slice().len);
    const before = [_]decide.Forced{ .{ .key = decide.branchKey(10).?, .value = 5 }, .{ .key = decide.branchKey(35).?, .value = 6 } };
    try b.observe(0, 99, 3, &before);
    var seen: usize = 0;
    for (0..100) |_| {
        try testing.expectEqual(null, b.next(1));
        const p = b.next(0) orelse continue;
        try testing.expectEqual(99, p.seed);
        try testing.expectEqual(3, p.iteration);
        try testing.expectEqual(before[0], p.forced[0]);
        if (p.forced.len == 2) {
            // The branch at 35 came after it was reached.
            try testing.expectEqual(decide.branchKey(30).?, p.forced[1].key);
            seen |= 1;
        } else {
            try testing.expectEqual(before[1], p.forced[1]);
            try testing.expectEqual(decide.branchKey(50).?, p.forced[2].key);
            seen |= 2;
        }
    }
    try testing.expectEqual(3, seen);
}

test "branching: one branch more than fits is no place" {
    var b: Branching = try .init(testing.allocator, 1);
    defer b.deinit();
    var forced: [branches_max]decide.Forced = undefined;
    for (&forced, 0..) |*f, i| f.* = .{ .key = decide.branchKey(i).?, .value = 1 };
    b.reached.begin();
    b.reached.note(1, 100, true);
    b.reached.note(2, branches_max - 1, true);
    try b.observe(0, 1, 0, &forced);
    try testing.expectEqual(1, b.places.count());
    for (0..20) |_| if (b.next(0)) |p| try testing.expectEqual(branches_max, p.forced.len);
}

test "branching: what a run reached is told once, and the next begins anew" {
    var r: Reached = .{};
    for (0..3) |_| {
        r.begin();
        for (0..2 * Reached.points_max) |i| r.note(i / 2, i, false);
        // The rest is kept for what the test names.
        try testing.expectEqual(384, r.slice().len);
        for (r.slice(), 0..) |p, i| try testing.expectEqual(Reached.Point{ .feature = i, .draws = 2 * i, .named = false }, p);
    }
}

test "branching: any run that came to a place may be the one kept" {
    var kept: [8]u32 = @splat(0);
    for (0..400) |campaign| {
        var b: Branching = try .init(testing.allocator, campaign);
        defer b.deinit();
        for (0..kept.len) |run| {
            b.reached.begin();
            b.reached.note(7, 30, true);
            try b.observe(0, run, 0, &.{});
        }
        try testing.expectEqual(1, b.places.count());
        kept[@intCast(b.places.values()[0].seed)] += 1;
    }
    // Fifty each, more or less.
    for (kept) |n| try testing.expect(n > 25 and n < 85);
}

test "branching: the newest place first, then the one least gone on from, each persona its own" {
    var b: Branching = try .init(testing.allocator, 1);
    defer b.deinit();
    for (0..10) |i| {
        b.reached.begin();
        b.reached.note(i, 30, true);
        try b.observe(@intCast(i % 2), i, 0, &.{});
    }
    var picks: [10]u32 = @splat(0);
    for (0..100) |_| if (b.next(1)) |p| {
        picks[@intCast(p.seed)] += 1;
    };
    for (picks, 0..) |n, i| try testing.expectEqual(i % 2 == 1, n > 0);
    // Three runs in eight, and the other four places share as many.
    for (0..4) |i| try testing.expect(picks[9] > 25 and picks[9] > picks[2 * i + 1] + 8);
    for (0..1000) |_| if (b.next(1)) |p| {
        picks[@intCast(p.seed)] += 1;
    };
    // The newest had its turns; all have come level.
    for (0..5) |i| try testing.expect(picks[2 * i + 1] > 150);
}

test "branching: events do not take the room of what the test names" {
    var b: Branching = try .init(testing.allocator, 1);
    defer b.deinit();
    for (0..12) |run| {
        b.reached.begin();
        for (0..384) |i| b.reached.note(run * 384 + i, i, false);
        try b.observe(0, run, 0, &.{});
    }
    try testing.expectEqual(Branching.places_max / 2, b.places.count());
    b.reached.begin();
    b.reached.note(1 << 40, 3, true);
    try b.observe(0, 99, 0, &.{});
    try testing.expectEqual(1, b.named);
}

test "branching: a place nothing is drawn after is none" {
    var b: Branching = try .init(testing.allocator, 1);
    defer b.deinit();
    b.reached.begin();
    b.reached.note(1, 29, true);
    b.reached.note(2, 30, true);
    b.reached.drawn = 30;
    try b.observe(0, 1, 0, &.{});
    try testing.expectEqual(1, b.places.count());
    try testing.expectEqual(29, b.places.values()[0].draws);
}

test "branching: many events leave room for a named place in the run" {
    var r: Reached = .{};
    r.begin();
    for (0..1000) |i| r.note(i, i, false);
    r.note(5000, 1000, true);
    try testing.expect(r.slice()[r.len - 1].named);
    for (0..1000) |i| r.note(6000 + i, i, true);
    try testing.expectEqual(Reached.points_max, r.len);
}
