//! `elle` at the levels below serializable (revision 227): the published
//! anomalies, and random histories against the definitions themselves, tried
//! by hand: every order of the transactions, or of their begins and commits.

const std = @import("std");
const testing = std.testing;
const elle = @import("../check/elle.zig");
const Op = elle.Op;
const Level = elle.Level;
const Anomaly = elle.Anomaly;

fn w(key: u64, value: u64) Op {
    return .{ .write = .{ .key = key, .value = value } };
}
fn r(key: u64, value: ?u64) Op {
    return .{ .read_reg = .{ .key = key, .value = value } };
}
fn app(key: u64, value: u64) Op {
    return .{ .append = .{ .key = key, .value = value } };
}
fn list(key: u64, values: []const u64) Op {
    return .{ .read = .{ .key = key, .values = values } };
}

const T = struct { u32, []const Op };

fn build(h: *elle.History, txns: []const T) !void {
    for (txns) |t| try h.finishIn(t[0], h.begin(), .committed, t[1]);
}

/// What each level says of a history: `.ok`, or the anomaly it has to name.
const Case = struct {
    name: []const u8,
    txns: []const T,
    serializable: ?Anomaly = null,
    snapshot_isolation: ?Anomaly = null,
    causal: ?Anomaly = null,
    convergent_causal: ?Anomaly = null,
};

const cases = [_]Case{
    .{ .name = "one after another", .txns = &.{ .{ 0, &.{ w(1, 1), w(2, 1) } }, .{ 1, &.{ r(1, 1), w(1, 2) } }, .{ 0, &.{ r(1, 2), r(2, 1) } } } },
    // Berenson et al., "A Critique of ANSI SQL Isolation Levels" (1995).
    .{
        .name = "write skew (A5B)",
        .txns = &.{ .{ 0, &.{ r(1, null), r(2, null), w(1, 1) } }, .{ 1, &.{ r(1, null), r(2, null), w(2, 1) } } },
        .serializable = .g2,
    },
    .{
        .name = "write skew on lists",
        .txns = &.{ .{ 0, &.{ list(1, &.{}), list(2, &.{}), app(1, 1) } }, .{ 1, &.{ list(1, &.{}), list(2, &.{}), app(2, 1) } }, .{ 2, &.{ list(1, &.{1}), list(2, &.{1}) } } },
        .serializable = .g2,
    },
    .{
        .name = "lost update (P4)",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 1, &.{ r(1, 1), w(1, 2) } }, .{ 2, &.{ r(1, 1), w(1, 3) } } },
        .serializable = .lost_update,
        .snapshot_isolation = .lost_update,
    },
    .{
        .name = "lost update of a list nobody reads after",
        .txns = &.{ .{ 1, &.{ list(1, &.{}), app(1, 2) } }, .{ 2, &.{ list(1, &.{}), app(1, 3) } } },
        .serializable = .g2,
        .snapshot_isolation = .lost_update,
    },
    .{
        .name = "read skew (A5A)",
        .txns = &.{ .{ 0, &.{ w(1, 1), w(2, 1) } }, .{ 1, &.{ r(1, 1), r(2, null) } } },
        .serializable = .g_single,
        .snapshot_isolation = .g_single,
        .causal = .stale_read,
        .convergent_causal = .stale_read,
    },
    .{
        .name = "read skew on lists",
        .txns = &.{ .{ 0, &.{ app(1, 1), app(2, 1) } }, .{ 1, &.{ list(1, &.{1}), list(2, &.{}) } }, .{ 2, &.{list(2, &.{1})} } },
        .serializable = .g_single,
        .snapshot_isolation = .g_single,
        .causal = .stale_read,
        .convergent_causal = .stale_read,
    },
    // Fekete, O'Neil and O'Neil, "A Read-Only Transaction Anomaly Under
    // Snapshot Isolation" (2004). Checking is 1, savings 2.
    .{
        .name = "a read-only transaction that sees one of two",
        .txns = &.{ .{ 1, &.{ r(1, null), r(2, null), w(1, 11) } }, .{ 2, &.{ r(2, null), w(2, 20) } }, .{ 3, &.{ r(1, null), r(2, 20) } } },
        .serializable = .g2,
    },
    // Cerone, Bernardi and Gotsman, "A Framework for Transactional
    // Consistency Models with Atomic Visibility" (2015), figure 2.
    .{
        .name = "long fork",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 1, &.{w(2, 1)} }, .{ 2, &.{ r(1, 1), r(2, null) } }, .{ 3, &.{ r(1, null), r(2, 1) } } },
        .serializable = .g2,
        .snapshot_isolation = .g_nonadjacent,
    },
    .{
        .name = "fractured read",
        .txns = &.{ .{ 0, &.{ w(1, 1), w(2, 1) } }, .{ 1, &.{ w(1, 2), w(2, 2) } }, .{ 2, &.{ r(1, 1), r(2, 2) } } },
        .serializable = .g0,
        .snapshot_isolation = .g0,
        .causal = .fractured_read,
        .convergent_causal = .fractured_read,
    },
    .{
        .name = "causality violation",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 1, &.{ r(1, 1), w(2, 1) } }, .{ 2, &.{ r(2, 1), r(1, null) } } },
        .serializable = .g_single,
        .snapshot_isolation = .g_single,
        .causal = .stale_read,
        .convergent_causal = .stale_read,
    },
    // Terry et al., "Session Guarantees for Weakly Consistent Replicated
    // Data" (1994).
    .{
        .name = "a client that does not read what it wrote",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 0, &.{r(1, null)} } },
        .serializable = .session,
        .snapshot_isolation = .session,
        .causal = .stale_read,
        .convergent_causal = .stale_read,
    },
    .{
        .name = "a client that reads the newer, then the older",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 0, &.{w(1, 2)} }, .{ 1, &.{r(1, 2)} }, .{ 1, &.{r(1, 1)} } },
        .serializable = .session,
        .snapshot_isolation = .session,
        .causal = .stale_read,
        .convergent_causal = .stale_read,
    },
    // Bouajjani et al. (2017), figure 3: causal without convergence.
    .{
        .name = "two clients that see two writes in different orders",
        .txns = &.{ .{ 0, &.{w(1, 1)} }, .{ 1, &.{w(1, 2)} }, .{ 2, &.{r(1, 1)} }, .{ 2, &.{r(1, 2)} }, .{ 3, &.{r(1, 2)} }, .{ 3, &.{r(1, 1)} } },
        .serializable = .g0,
        .snapshot_isolation = .g0,
        .convergent_causal = .divergence,
    },
    .{
        .name = "two orders of a list",
        .txns = &.{ .{ 0, &.{app(1, 1)} }, .{ 1, &.{app(1, 2)} }, .{ 2, &.{list(1, &.{ 1, 2 })} }, .{ 3, &.{list(1, &.{ 2, 1 })} } },
        .serializable = .incompatible_order,
        .snapshot_isolation = .incompatible_order,
        .convergent_causal = .divergence,
    },
    .{
        .name = "a list in an order that causes come after",
        .txns = &.{ .{ 0, &.{app(1, 1)} }, .{ 1, &.{ list(1, &.{1}), app(1, 2) } }, .{ 2, &.{list(1, &.{ 2, 1 })} } },
        .serializable = .incompatible_order,
        .snapshot_isolation = .incompatible_order,
        .causal = .fractured_read,
        .convergent_causal = .fractured_read,
    },
    .{
        .name = "each read the other's write",
        .txns = &.{ .{ 0, &.{ w(1, 1), r(2, 1) } }, .{ 1, &.{ w(2, 1), r(1, 1) } } },
        .serializable = .g1c,
        .snapshot_isolation = .g1c,
        .causal = .g1c,
        .convergent_causal = .g1c,
    },
    .{
        .name = "a list without what the transaction appended",
        .txns = &.{.{ 0, &.{ app(1, 1), list(1, &.{}) } }},
        .serializable = .internal,
        .snapshot_isolation = .internal,
        .causal = .internal,
        .convergent_causal = .internal,
    },
};

test "elle: the published anomalies, at each level" {
    for (cases) |c| {
        var h: elle.History = .init(testing.allocator);
        defer h.deinit();
        try build(&h, c.txns);
        inline for (@typeInfo(Level).@"enum".field_names) |name| {
            const want: ?Anomaly = @field(c, name);
            const report = try elle.check(testing.allocator, &h, .{ .level = @field(Level, name) });
            errdefer {
                std.debug.print("{s}, {s}: ", .{ c.name, name });
                report.print(&h);
            }
            try testing.expectEqual(want == null, report.ok());
            if (want) |a| try testing.expect(report.found.contains(a));
        }
    }
}

// --- the definitions, tried by hand ----------------------------------------

const txns_max = 5;
const ops_max = 4;
const keys = 2;

const Small = struct {
    n: usize,
    ops: [txns_max][ops_max]Op,
    len: [txns_max]usize,
    session: [txns_max]u32,
    lists: bool,
    room: [txns_max][ops_max][txns_max * ops_max]u64 = undefined,

    fn of(s: *const Small, t: usize) []const Op {
        return s.ops[t][0..s.len[t]];
    }

    /// Reads by `t` as of `state`, with its own writes on it.
    fn fits(s: *const Small, t: usize, state: *const State) bool {
        var own = state.*;
        for (s.of(t)) |op| switch (op) {
            .write => |x| own.set(x.key, x.value, false),
            .append => |x| own.set(x.key, x.value, true),
            .read_reg => |x| {
                const v = &own.values[x.key];
                const have: ?u64 = if (own.len[x.key] == 0) null else v[own.len[x.key] - 1];
                if (!std.meta.eql(have, x.value)) return false;
            },
            .read => |x| if (!std.mem.eql(u64, x.values, own.values[x.key][0..own.len[x.key]])) return false,
        };
        return true;
    }

    fn apply(s: *const Small, t: usize, state: *State) void {
        for (s.of(t)) |op| switch (op) {
            .write => |x| state.set(x.key, x.value, false),
            .append => |x| state.set(x.key, x.value, true),
            else => {},
        };
    }

    fn writesSame(s: *const Small, a: usize, b: usize) bool {
        for (s.of(a)) |x| for (s.of(b)) |y| switch (x) {
            inline .write, .append => |p| switch (y) {
                inline .write, .append => |q| if (p.key == q.key) return true,
                else => {},
            },
            else => {},
        };
        return false;
    }

    /// `b` read what `a` wrote, or is a later one of its session.
    fn leads(s: *const Small, a: usize, b: usize) bool {
        if (a == b) return false;
        if (s.session[a] == s.session[b] and a < b) return true;
        for (s.of(a)) |x| for (s.of(b)) |y| switch (y) {
            .read_reg => |rd| switch (x) {
                .write => |wr| if (wr.key == rd.key and rd.value != null and rd.value.? == wr.value) return true,
                else => {},
            },
            .read => |rd| switch (x) {
                .append => |ap| if (ap.key == rd.key and std.mem.indexOfScalar(u64, rd.values, ap.value) != null) return true,
                else => {},
            },
            else => {},
        };
        return false;
    }
};

const State = struct {
    values: [keys][txns_max * ops_max]u64 = undefined,
    len: [keys]usize = @splat(0),

    fn set(s: *State, key: u64, value: u64, append: bool) void {
        if (!append) s.len[key] = 0;
        s.values[key][s.len[key]] = value;
        s.len[key] += 1;
    }
};

/// Some order of `left` after `state` in which every read fits.
fn serial(s: *const Small, left: u8, state: State) bool {
    if (left == 0) return true;
    for (0..s.n) |t| {
        if (left >> @intCast(t) & 1 == 0) continue;
        // Its session's earlier ones first.
        var ready = true;
        for (0..t) |u| ready = ready and !(s.session[u] == s.session[t] and left >> @intCast(u) & 1 != 0);
        if (!ready or !s.fits(t, &state)) continue;
        var next = state;
        s.apply(t, &next);
        if (serial(s, left & ~(@as(u8, 1) << @intCast(t)), next)) return true;
    }
    return false;
}

const Open = struct { begun: u8 = 0, ended: u8 = 0, state: State = .{}, seen: [txns_max]State = undefined };

/// Some order of begins and commits: each reads as of its begin, and none
/// commits a key that another committed since it began.
fn snapshots(s: *const Small, o: *const Open, overlap: [txns_max]u8) bool {
    if (o.ended == (@as(u8, 1) << @intCast(s.n)) - 1) return true;
    for (0..s.n) |t| {
        const me = @as(u8, 1) << @intCast(t);
        if (o.ended & me != 0) continue;
        var next = o.*;
        var over = overlap;
        if (o.begun & me == 0) {
            var ready = true;
            for (0..t) |u| ready = ready and !(s.session[u] == s.session[t] and o.ended >> @intCast(u) & 1 == 0);
            if (!ready or !s.fits(t, &o.state)) continue;
            next.begun |= me;
            over[t] = 0;
        } else {
            var clash = false;
            for (0..s.n) |u| clash = clash or (over[t] >> @intCast(u) & 1 != 0 and s.writesSame(t, u));
            if (clash) continue;
            s.apply(t, &next.state);
            next.ended |= me;
            for (0..s.n) |u| if (o.begun >> @intCast(u) & 1 != 0) {
                over[u] |= me;
            };
        }
        if (snapshots(s, &next, over)) return true;
    }
    return false;
}

const Past = [txns_max]u8;

fn closed(s: *const Small) ?Past {
    var p: Past = @splat(0);
    for (0..s.n) |a| for (0..s.n) |b| if (s.leads(a, b)) {
        p[b] |= @as(u8, 1) << @intCast(a);
    };
    for (0..s.n) |k| for (0..s.n) |b| if (p[b] >> @intCast(k) & 1 != 0) {
        p[b] |= p[k];
    };
    for (0..s.n) |t| if (p[t] >> @intCast(t) & 1 != 0) return null;
    return p;
}

/// Each transaction has an order of its past, or (`one`) of a single order
/// of all: its past in it gives it its reads.
fn causes(s: *const Small, p: *const Past, order: *[txns_max]u8, n: usize, one: ?usize) bool {
    const reader = one orelse s.n;
    const members: u8 = if (one) |t| p[t] else (@as(u8, 1) << @intCast(s.n)) - 1;
    if (n == @popCount(members)) {
        for (0..s.n) |t| {
            if (one != null and t != reader) continue;
            var state: State = .{};
            for (order[0..n]) |u| if (p[t] >> @intCast(u) & 1 != 0) s.apply(u, &state);
            if (!s.fits(t, &state)) return false;
        }
        return true;
    }
    outer: for (0..s.n) |t| {
        if (members >> @intCast(t) & 1 == 0) continue;
        var had: u8 = 0;
        for (order[0..n]) |u| {
            if (u == t) continue :outer;
            had |= @as(u8, 1) << @intCast(u);
        }
        if (p[t] & ~had != 0) continue;
        order[n] = @intCast(t);
        if (causes(s, p, order, n + 1, one)) return true;
    }
    return false;
}

fn allows(s: *const Small, level: Level) bool {
    switch (level) {
        .serializable => return serial(s, (@as(u8, 1) << @intCast(s.n)) - 1, .{}),
        .snapshot_isolation => return snapshots(s, &.{}, @splat(0)),
        .causal, .convergent_causal => {
            const p = closed(s) orelse return false;
            var order: [txns_max]u8 = undefined;
            if (level == .convergent_causal) return causes(s, &p, &order, 0, null);
            for (0..s.n) |t| if (!causes(s, &p, &order, 0, t)) return false;
            return true;
        },
    }
}

/// Reads of what may be there, drawn from a store that is not careful.
fn draw(random: std.Random, s: *Small, lists: bool) void {
    s.lists = lists;
    s.n = 2 + random.uintLessThan(usize, txns_max - 1);
    var kept: State = .{};
    var older: [4]State = @splat(.{});
    var value: u64 = 1;
    const care = random.uintLessThan(u8, 4);
    for (0..s.n) |t| {
        s.session[t] = random.uintLessThan(u32, 3);
        s.len[t] = 1 + random.uintLessThan(usize, ops_max - 1);
        // As of now, or as of some while ago.
        var view = if (random.uintLessThan(u8, 3) <= care) kept else older[random.uintLessThan(usize, older.len)];
        for (s.ops[t][0..s.len[t]], 0..) |*op, i| {
            const key = random.uintLessThan(u64, keys);
            if (random.boolean()) {
                op.* = if (lists) app(key, value) else w(key, value);
                view.set(key, value, lists);
                kept.set(key, value, lists);
                value += 1;
            } else {
                if (random.uintLessThan(u8, 8) == 0) view = older[random.uintLessThan(usize, older.len)];
                const have = view.values[key][0..view.len[key]];
                if (lists) {
                    @memcpy(s.room[t][i][0..have.len], have);
                    op.* = list(key, s.room[t][i][0..have.len]);
                } else op.* = r(key, if (have.len == 0) null else have[have.len - 1]);
            }
        }
        older[random.uintLessThan(usize, older.len)] = kept;
    }
}

/// By hand: more, and from elsewhere.
const rounds = 5_000;
const seed = 0x227;
const loud = false;

test "elle: random histories are judged as by the definitions" {
    var prng: std.Random.DefaultPrng = .init(seed);
    const Tally = struct { allowed: u32 = 0, refused: u32 = 0, missed: u32 = 0 };
    var tally: [2]std.EnumArray(Level, Tally) = @splat(.initFill(.{}));
    for (0..rounds) |i| {
        const lists = i % 2 == 0;
        var s: Small = undefined;
        draw(prng.random(), &s, lists);
        var h: elle.History = .init(testing.allocator);
        defer h.deinit();
        for (0..s.n) |t| try h.finishIn(s.session[t], h.begin(), .committed, s.of(t));
        for (std.enums.values(Level)) |level| {
            const allowed = allows(&s, level);
            const report = try elle.check(testing.allocator, &h, .{ .level = level });
            errdefer {
                std.debug.print("round {d}, {t}: allowed {}\n", .{ i, level, allowed });
                for (h.txns.items, 0..) |t, j| std.debug.print("  T{d} client {d}: {any}\n", .{ j, t.session.?, t.ops });
                report.print(&h);
            }
            const x = tally[@intFromBool(lists)].getPtr(level);
            if (allowed) x.allowed += 1 else x.refused += 1;
            // Never refused without cause.
            if (allowed) try testing.expect(report.ok());
            if (!allowed and report.ok()) {
                x.missed += 1;
                // Exact, but where the order of writes nobody saw decides.
                if (level == .causal or level == .convergent_causal) return error.Missed;
            }
        }
    }
    if (loud) for (tally, [_][]const u8{ "registers", "lists" }) |t, name| for (std.enums.values(Level)) |level|
        std.debug.print("{s}, {t}: {any}\n", .{ name, level, t.get(level) });
    for (&tally) |*t| for (std.enums.values(Level)) |level| {
        const x = t.get(level);
        try testing.expect(x.allowed > rounds / 20 and x.refused > rounds / 20);
        try testing.expect(x.missed * 300 < x.refused);
    };
}

test "elle: a transaction of unknown outcome counts once somebody saw it" {
    const Seen = struct { seen: bool, level: Level, ok: bool };
    for ([_]Seen{
        .{ .seen = false, .level = .causal, .ok = true },
        .{ .seen = true, .level = .causal, .ok = false },
        .{ .seen = false, .level = .snapshot_isolation, .ok = true },
        .{ .seen = true, .level = .snapshot_isolation, .ok = false },
    }) |c| {
        var h: elle.History = .init(testing.allocator);
        defer h.deinit();
        try h.finishIn(0, h.begin(), .unknown, &.{ w(1, 1), w(2, 1) });
        // The client goes on, and need not see what may not have happened,
        // or not yet.
        try h.finishIn(0, h.begin(), .committed, &.{r(1, null)});
        // Another sees one half of it.
        try h.finishIn(1, h.begin(), .committed, &.{ r(1, if (c.seen) 1 else null), r(2, null) });
        const report = try elle.check(testing.allocator, &h, .{ .level = c.level });
        try testing.expectEqual(c.ok, report.ok());
    }
    // One that did not happen was seen.
    for (std.enums.values(Level)) |level| for ([_]bool{ false, true }) |lists| {
        var h: elle.History = .init(testing.allocator);
        defer h.deinit();
        try h.finishIn(0, h.begin(), .aborted, &.{if (lists) app(1, 1) else w(1, 1)});
        try h.finishIn(1, h.begin(), .committed, &.{if (lists) list(1, &.{1}) else r(1, 1)});
        try testing.expect((try elle.check(testing.allocator, &h, .{ .level = level })).found.contains(.aborted_read));
    };
}

test "elle: real time at every level, and sessions only where they are given" {
    for (std.enums.values(Level)) |level| {
        var h: elle.History = .init(testing.allocator);
        defer h.deinit();
        try h.finish(h.begin(), .committed, &.{w(1, 1)});
        try h.finish(h.begin(), .committed, &.{r(1, null)});
        try testing.expect((try elle.check(testing.allocator, &h, .{ .level = level })).ok());
        const real = try elle.check(testing.allocator, &h, .{ .level = level, .realtime = true });
        try testing.expect(real.found.contains(if (level == .causal or level == .convergent_causal) .stale_read else .realtime));
        try testing.expectError(error.TransactionalAnomaly, elle.expectConsistent(testing.allocator, &h, .{ .level = level, .realtime = true }, false));
    }
}

// --- a store ----------------------------------------------------------------

const tardis = @import("../root.zig");
const Env = tardis.Env;

/// A store that keeps every version: a transaction reads as of its begin,
/// and commits if nobody has written its keys since (or without looking).
fn Versions(comptime looks: bool) type {
    return struct {
        const Self = @This();
        const Version = struct { value: u64, at: u64 };
        kept: [2][64]Version = undefined,
        len: [2]usize = @splat(0),
        now: u64 = 0,
        next: u64 = 0,
        history: elle.History,

        fn read(s: *Self, key: usize, as_of: u64) ?u64 {
            var i = s.len[key];
            while (i > 0) {
                i -= 1;
                if (s.kept[key][i].at <= as_of) return s.kept[key][i].value;
            }
            return null;
        }

        fn client(s: *Self, env: *Env, me: u32) !void {
            for (0..4) |_| {
                const start = s.history.begin();
                const as_of = s.now;
                const key = (try env.fuzz(u8)) % 2;
                var ops: [3]Op = undefined;
                for (0..2) |k| {
                    ops[k] = r(k, s.read(k, as_of));
                    try env.io.sleep(.fromMicroseconds(1 + (try env.fuzz(u8)) % 3), .awake);
                }
                s.next += 1;
                ops[2] = w(key, s.next);
                const last = s.len[key];
                const clash = looks and last > 0 and s.kept[key][last - 1].at > as_of;
                if (!clash) {
                    s.now += 1;
                    s.kept[key][last] = .{ .value = s.next, .at = s.now };
                    s.len[key] += 1;
                }
                try s.history.finishIn(me, start, if (clash) .aborted else .committed, &ops);
            }
        }

        fn body(env: *Env) !void {
            var s: Self = .{ .history = .init(env.allocator) };
            defer s.history.deinit();
            var tasks: [3]std.Io.Future(@typeInfo(@TypeOf(client)).@"fn".return_type.?) = undefined;
            for (&tasks, 0..) |*t, i| t.* = try env.io.concurrent(client, .{ &s, env, @as(u32, @intCast(i)) });
            for (&tasks) |*t| try t.await(env.io);
            try elle.expectConsistent(env.allocator, &s.history, .{ .level = promised, .realtime = true }, false);
        }
    };
}
var promised: Level = .serializable;

test "elle: a store of versions is snapshot isolated, not serializable, and without its last look neither" {
    const o: tardis.Options = .{ .iterations = 200, .report = false };
    promised = .snapshot_isolation;
    try tardis.check(testing.allocator, Versions(true).body, o);
    try testing.expectError(error.TransactionalAnomaly, tardis.check(testing.allocator, Versions(false).body, o));
    promised = .serializable;
    try testing.expectError(error.TransactionalAnomaly, tardis.check(testing.allocator, Versions(true).body, o));
    promised = .convergent_causal;
    try tardis.check(testing.allocator, Versions(false).body, o);
}
