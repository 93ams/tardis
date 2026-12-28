//! `elle` at every level against a second oracle, written by a reviewer from
//! the published definitions without sight of the first (revision 227; the
//! first is in `levels_test.zig`). The histories are odder too: sessions that
//! overlap or are not given, aborted, unknown and empty transactions, lists
//! and registers together, reads of garbage, real time.

const std = @import("std");
const elle = @import("../check/elle.zig");
const testing = std.testing;
const Op = elle.Op;
const Level = elle.Level;
const N = 7;
const Kinds = 4; // keys 0,1 lists; 2,3 registers

const G = struct {
    arena: std.heap.ArenaAllocator,
    h: elle.History,
    fn deinit(g: *G) void {
        g.h.deinit();
        g.arena.deinit();
    }
};
const St = struct {
    v: [Kinds][32]u64 = undefined,
    n: [Kinds]usize = @splat(0),
    fn w(s: *St, op: Op) void {
        switch (op) {
            .append => |x| {
                s.v[x.key][s.n[x.key]] = x.value;
                s.n[x.key] += 1;
            },
            .write => |x| {
                s.v[x.key][0] = x.value;
                s.n[x.key] = 1;
            },
            else => {},
        }
    }
    fn fits(s: *const St, op: Op) bool {
        return switch (op) {
            .read => |x| std.mem.eql(u64, x.values, s.v[x.key][0..s.n[x.key]]),
            .read_reg => |x| if (x.value) |v| s.n[x.key] == 1 and s.v[x.key][0] == v else s.n[x.key] == 0,
            else => true,
        };
    }
};
const Mode = struct { odd: bool, regs: bool, lists: bool, rt: bool };

fn gen(gpa: std.mem.Allocator, rng: std.Random, m: Mode) !G {
    var g: G = .{ .arena = .init(gpa), .h = .init(gpa) };
    const a = g.arena.allocator();
    const n = 1 + rng.uintLessThan(usize, N);
    const sessions = 1 + rng.uintLessThan(usize, 4);
    var states: [N * 2 + 2]St = undefined;
    var ns: usize = 1;
    states[0] = .{};
    const sloppy = rng.uintLessThan(u8, 4);
    var value: u64 = 1;
    const Active = struct { start: u64, view: St, writes: std.ArrayList(Op), ops: std.ArrayList(Op), left: usize };
    var act: [4]?Active = @splat(null);
    const nosess = rng.uintLessThan(u8, 3) == 0;
    var begun: usize = 0;
    while (true) {
        const s = rng.uintLessThan(usize, sessions);
        if (act[s] == null) {
            if (begun == n) {
                var any = false;
                for (act) |x| any = any or x != null;
                if (!any) break;
                continue;
            }
            begun += 1;
            const st = g.h.begin();
            const vi = if (rng.uintLessThan(u8, 4) < sloppy) rng.uintLessThan(usize, ns) else ns - 1;
            act[s] = .{ .start = st, .view = states[vi], .writes = .empty, .ops = .empty, .left = if (rng.uintLessThan(u8, 12) == 0) 0 else 1 + rng.uintLessThan(usize, 4) };
            continue;
        }
        const t = &act[s].?;
        if (t.left > 0) {
            t.left -= 1;
            const k: u64 = if (m.regs and m.lists) rng.uintLessThan(u64, 4) else if (m.regs) 2 + rng.uintLessThan(u64, 2) else rng.uintLessThan(u64, 2);
            if (rng.uintLessThan(u8, 5) < 2) {
                const op: Op = if (k < 2) .{ .append = .{ .key = k, .value = value } } else .{ .write = .{ .key = k, .value = value } };
                value += 1;
                t.view.w(op);
                try t.writes.append(a, op);
                try t.ops.append(a, op);
            } else {
                var v = t.view;
                if (sloppy == 3 and rng.uintLessThan(u8, 6) == 0) {
                    v = states[rng.uintLessThan(usize, ns)];
                    for (t.writes.items) |x| v.w(x);
                }
                if (k < 2) {
                    var xs = try a.dupe(u64, v.v[k][0..v.n[k]]);
                    if (m.odd and xs.len > 1 and rng.uintLessThan(u8, 12) == 0) std.mem.swap(u64, &xs[rng.uintLessThan(usize, xs.len)], &xs[rng.uintLessThan(usize, xs.len)]);
                    if (m.odd and xs.len > 0 and rng.uintLessThan(u8, 60) == 0) xs[rng.uintLessThan(usize, xs.len)] = 900;
                    try t.ops.append(a, .{ .read = .{ .key = k, .values = xs } });
                } else try t.ops.append(a, .{ .read_reg = .{ .key = k, .value = if (v.n[k] == 0) null else v.v[k][0] } });
            }
            continue;
        }
        const roll = rng.uintLessThan(u8, 10);
        const status: elle.Status = if (!m.odd or roll < 6) .committed else if (roll < 7) .aborted else .unknown;
        const took = status == .committed or (status == .unknown and rng.boolean()) or (status == .aborted and rng.uintLessThan(u8, 8) == 0);
        if (took) {
            // Sometimes on an old state: diverging copies.
            var b = if (sloppy == 3 and rng.uintLessThan(u8, 5) == 0) states[rng.uintLessThan(usize, ns)] else states[ns - 1];
            for (t.writes.items) |x| b.w(x);
            states[ns] = b;
            ns += 1;
        }
        if (nosess or (m.odd and rng.uintLessThan(u8, 8) == 0)) try g.h.finish(t.start, status, t.ops.items) else try g.h.finishIn(@intCast(s), t.start, status, t.ops.items);
        act[s] = null;
    }
    return g;
}

const Answer = std.EnumArray(Level, bool);

/// Cerone, Bernardi, Gotsman (CONCUR 2015): some arbitration AR (a total order) and
/// visibility VIS. For a prefix-closed VIS each transaction sees a prefix of AR.
/// causal: hb = (so + wr + rt)+ ; (Biswas/Enea) CC with one AR; weak: AR per transaction.
const Oracle = struct {
    txns: []const elle.Txn,
    n: usize,
    rt: bool,
    in: [N]bool = undefined,
    must: [N][N]bool = @splat(@splat(false)), // must[a][b]: a visible to b
    hb: [N][N]bool = undefined,
    weak: [N]bool = @splat(false),
    ans: Answer = .initFill(false),
    perm: [N]usize = undefined,
    m: usize = 0,

    fn writes(t: elle.Txn, key: u64, value: ?u64) bool {
        for (t.ops) |op| switch (op) {
            inline .append, .write => |x| if (x.key == key and (value == null or value.? == x.value)) return true,
            else => {},
        };
        return false;
    }
    fn reads(o: *Oracle, t: usize, upto: []const usize, hb: bool) bool {
        if (o.txns[t].status != .committed) return true;
        var s: St = .{};
        for (upto) |u| if (!hb or o.hb[u][t]) for (o.txns[u].ops) |op| s.w(op);
        for (o.txns[t].ops) |op| {
            if (!s.fits(op)) return false;
            s.w(op);
        }
        return true;
    }
    fn conflict(o: *Oracle, a: usize, b: usize) bool {
        for (o.txns[a].ops) |op| switch (op) {
            inline .append, .write => |x| if (writes(o.txns[b], x.key, null)) return true,
            else => {},
        };
        return false;
    }
    fn full(o: *Oracle) void {
        const p = o.perm[0..o.m];
        var ser = true;
        var si = true;
        for (p, 0..) |t, i| {
            for (p[i..]) |u| if (u != t and o.must[u][t]) {
                ser = false;
                si = false;
            };
            if (ser and !o.reads(t, p[0..i], false)) ser = false;
            if (si) {
                var k = i + 1;
                var good = false;
                while (k > 0) {
                    k -= 1;
                    // sees p[0..k]; what is in p[k..i] is unseen: not required, no conflict
                    if (k < i and (o.must[p[k]][t] or o.conflict(p[k], t))) break;
                    if (o.reads(t, p[0..k], false)) {
                        good = true;
                        break;
                    }
                }
                si = good;
            }
        }
        if (ser) o.ans.set(.serializable, true);
        if (si) o.ans.set(.snapshot_isolation, true);
        // causal
        for (p, 0..) |t, i| for (p[i..]) |u| if (o.hb[u][t]) return;
        var conv = true;
        for (p) |t| if (o.reads(t, p, true)) {
            o.weak[t] = true;
        } else {
            conv = false;
        };
        if (conv) o.ans.set(.convergent_causal, true);
    }
    fn go(o: *Oracle, used: u32) void {
        var all = true;
        for (0..o.n) |t| {
            if (!o.in[t] or used >> @intCast(t) & 1 != 0) continue;
            all = false;
            o.perm[o.m] = t;
            o.m += 1;
            o.go(used | @as(u32, 1) << @intCast(t));
            o.m -= 1;
        }
        if (all) o.full();
    }
    fn run(o: *Oracle) Answer {
        const T = o.txns;
        for (0..o.n) |a| for (0..o.n) |b| if (a != b and T[a].status == .committed) {
            if (T[a].session != null and T[b].session != null and T[a].session.? == T[b].session.? and T[a].start < T[b].start) o.must[a][b] = true;
            if (o.rt and T[a].end < T[b].start) o.must[a][b] = true;
        };
        for (0..@as(usize, 1) << @intCast(o.n)) |mask| {
            var skip = false;
            for (0..o.n) |t| {
                o.in[t] = mask >> @intCast(t) & 1 != 0;
                switch (T[t].status) {
                    .committed => skip = skip or !o.in[t],
                    .aborted => skip = skip or o.in[t],
                    .unknown => {},
                }
            }
            if (skip) continue;
            o.hb = o.must;
            for (0..o.n) |b| if (T[b].status == .committed) for (T[b].ops) |op| for (0..o.n) |a| if (a != b) switch (op) {
                .read_reg => |x| if (x.value) |v| if (writes(T[a], x.key, v)) {
                    o.hb[a][b] = true;
                },
                .read => |x| for (x.values) |v| if (writes(T[a], x.key, v)) {
                    o.hb[a][b] = true;
                },
                else => {},
            };
            for (0..o.n) |k| for (0..o.n) |a| for (0..o.n) |b| if (o.hb[a][k] and o.hb[k][b]) {
                o.hb[a][b] = true;
            };
            o.weak = @splat(false);
            o.go(0);
            var weak = true;
            for (0..o.n) |t| if (o.in[t] and !o.weak[t]) {
                weak = false;
            };
            if (weak) o.ans.set(.causal, true);
        }
        return o.ans;
    }
};

fn show(h: *const elle.History) void {
    for (h.txns.items, 0..) |t, i| {
        std.debug.print("  T{d} s={any} {t} [{d},{d}]:", .{ i, t.session, t.status, t.start, t.end });
        for (t.ops) |op| switch (op) {
            .append => |x| std.debug.print(" app({d},{d})", .{ x.key, x.value }),
            .write => |x| std.debug.print(" w({d},{d})", .{ x.key, x.value }),
            .read => |x| std.debug.print(" list({d},{any})", .{ x.key, x.values }),
            .read_reg => |x| std.debug.print(" r({d},{any})", .{ x.key, x.value }),
        };
        std.debug.print("\n", .{});
    }
}
/// By hand: 100_000.
const rounds = 250;

test "elle: odd histories are judged as by another's reading of the definitions" {
    for ([_]Mode{
        .{ .odd = false, .regs = true, .lists = false, .rt = false },
        .{ .odd = false, .regs = false, .lists = true, .rt = false },
        .{ .odd = false, .regs = true, .lists = true, .rt = true },
        .{ .odd = true, .regs = true, .lists = false, .rt = false },
        .{ .odd = true, .regs = false, .lists = true, .rt = false },
        .{ .odd = true, .regs = true, .lists = true, .rt = false },
        .{ .odd = true, .regs = true, .lists = false, .rt = true },
        .{ .odd = true, .regs = false, .lists = true, .rt = true },
    }, 0..) |m, mi| {
        var prng: std.Random.DefaultPrng = .init(0x5eed00 + mi);
        var missed: u32 = 0;
        var refused: u32 = 0;
        for (0..rounds) |_| {
            var g = try gen(testing.allocator, prng.random(), m);
            defer g.deinit();
            var o: Oracle = .{ .txns = g.h.txns.items, .n = g.h.txns.items.len, .rt = m.rt };
            const allowed = o.run();
            for (std.enums.values(Level)) |l| {
                const report = try elle.check(testing.allocator, &g.h, .{ .level = l, .realtime = m.rt });
                refused += @intFromBool(!allowed.get(l));
                if (report.ok() == allowed.get(l)) continue;
                // Only one thing may be passed that is not allowed.
                if (report.ok() and l == .snapshot_isolation) {
                    missed += 1;
                    continue;
                }
                std.debug.print("{t}, allowed {}\n", .{ l, allowed.get(l) });
                show(&g.h);
                report.print(&g.h);
                return error.Misjudged;
            }
        }
        try testing.expect(refused > rounds / 10);
        try testing.expect(missed < 3);
    }
}

// --- what the review found --------------------------------------------------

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

const Txn = struct { ?u32, elle.Status, []const Op };

fn judge(txns: []const Txn, options: elle.Options) !elle.Report {
    var h: elle.History = .init(testing.allocator);
    defer h.deinit();
    for (txns) |t| if (t[0]) |s| try h.finishIn(s, h.begin(), t[1], t[2]) else try h.finish(h.begin(), t[1], t[2]);
    return elle.check(testing.allocator, &h, options);
}

test "elle: found by review, refused at every level" {
    for ([_]struct { elle.Anomaly, []const Txn }{
        .{ .garbage_read, &.{.{ 0, .committed, &.{list(1, &.{99})} }} },
        .{ .aborted_read, &.{ .{ 0, .aborted, &.{app(1, 1)} }, .{ 0, .committed, &.{app(1, 2)} }, .{ 1, .committed, &.{list(1, &.{ 1, 2 })} } } },
        .{ .incompatible_order, &.{ .{ 0, .committed, &.{ app(1, 1), app(1, 2), app(1, 3) } }, .{ 1, .committed, &.{list(1, &.{ 2, 1, 3 })} } } },
        .{ .internal, &.{.{ 0, .committed, &.{ list(1, &.{5}), app(1, 5) } }} },
        .{ .duplicate_element, &.{ .{ 0, .committed, &.{app(1, 1)} }, .{ 1, .committed, &.{list(1, &.{ 1, 1 })} } } },
    }) |c| for (std.enums.values(Level)) |l| {
        errdefer std.debug.print("{t} at {t}\n", .{ c[0], l });
        try testing.expect((try judge(c[1], .{ .level = l })).found.contains(c[0]));
    };
    // One of unknown outcome that was seen: by its order, and by the clock.
    for (std.enums.values(Level)) |l| {
        try testing.expect(!(try judge(&.{
            .{ 0, .committed, &.{w(1, 1)} },
            .{ 0, .unknown, &.{ w(1, 2), w(2, 2) } },
            .{ 1, .committed, &.{ r(2, 2), r(1, 1) } },
        }, .{ .level = l })).ok());
        const late: []const Txn = &.{
            .{ null, .committed, &.{app(1, 1)} },
            .{ null, .unknown, &.{app(1, 2)} },
            .{ null, .committed, &.{list(1, &.{ 2, 1 })} },
        };
        try testing.expect((try judge(late, .{ .level = l })).ok());
        try testing.expect(!(try judge(late, .{ .level = l, .realtime = true })).ok());
    }
}

test "elle: of two that miss each other, one may write what the other writes" {
    for ([_][2][]const Op{
        .{ &.{ list(1, &.{}), app(2, 1), app(3, 1) }, &.{ list(2, &.{}), app(1, 1), app(3, 2) } },
        .{ &.{ r(1, null), w(2, 1), w(3, 1) }, &.{ r(2, null), w(1, 1), w(3, 2) } },
    }) |both| {
        const report = try judge(&.{ .{ 0, .committed, both[0] }, .{ 1, .committed, both[1] } }, .{ .level = .snapshot_isolation });
        // Neither read what the other wrote over: no update is lost.
        try testing.expect(report.found.contains(.g_single) and !report.found.contains(.lost_update));
        // Without the third key it is write skew, which is allowed.
        try testing.expect((try judge(&.{ .{ 0, .committed, both[0][0..2] }, .{ 1, .committed, both[1][0..2] } }, .{ .level = .snapshot_isolation })).ok());
    }
}

test "elle: a report names what it shows" {
    const lost = try judge(&.{ .{ 0, .committed, &.{ list(1, &.{}), app(1, 1) } }, .{ 1, .committed, &.{ list(1, &.{}), app(1, 2) } } }, .{ .level = .snapshot_isolation });
    try testing.expectEqual(elle.Anomaly.lost_update, lost.cycle_kind.?);
    // One anti-dependency, and no other name for it.
    for ([_]Level{ .serializable, .snapshot_isolation }) |l| {
        const skew = try judge(&.{ .{ 0, .committed, &.{ app(1, 1), app(2, 1) } }, .{ 1, .committed, &.{ list(1, &.{1}), list(2, &.{}) } } }, .{ .level = l });
        try testing.expectEqual(1, skew.found.count());
        try testing.expect(skew.found.contains(.g_single));
    }
    // The write named is one of those that have no place, not any.
    const torn = try judge(&.{
        .{ 0, .committed, &.{ w(1, 1), w(2, 1) } },
        .{ 1, .committed, &.{ w(1, 2), w(2, 2) } },
        .{ 2, .committed, &.{w(3, 1)} },
        .{ 3, .committed, &.{ w(3, 2), w(4, 1) } },
        .{ 4, .committed, &.{ r(4, 1), r(1, 1), r(2, 2), r(3, 1) } },
    }, .{ .level = .causal });
    try testing.expect(torn.misfit.?.writer < 2);
    // Forty in a row by the clock: the cycle shows the first and the last.
    var txns: [40]Txn = @splat(.{ null, .committed, &.{} });
    txns[0][2] = &.{app(1, 1)};
    txns[39][2] = &.{list(1, &.{})};
    const stale = try judge(&txns, .{ .realtime = true });
    try testing.expectEqual(elle.Anomaly.realtime, stale.cycle_kind.?);
    try testing.expectEqual(2, stale.cycle_len);
}

/// Counts what is held at once.
const Meter = struct {
    now: usize = 0,
    peak: usize = 0,

    fn allocator(m: *Meter) std.mem.Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(p: *anyopaque, n: usize, al: std.mem.Alignment, ra: usize) ?[*]u8 {
        const m: *Meter = @ptrCast(@alignCast(p));
        m.now += n;
        m.peak = @max(m.peak, m.now);
        return testing.allocator.rawAlloc(n, al, ra);
    }
    fn free(p: *anyopaque, b: []u8, al: std.mem.Alignment, ra: usize) void {
        const m: *Meter = @ptrCast(@alignCast(p));
        m.now -= b.len;
        testing.allocator.rawFree(b, al, ra);
    }
};

test "elle: a long history takes megabytes, at every level" {
    var h: elle.History = .init(testing.allocator);
    defer h.deinit();
    var prng: std.Random.DefaultPrng = .init(1);
    var kept: [20]?u64 = @splat(null);
    for (0..1500) |i| {
        const k = prng.random().uintLessThan(usize, kept.len);
        const q = prng.random().uintLessThan(usize, kept.len);
        try h.finishIn(@intCast(i % 8), h.begin(), .committed, &.{ r(k, kept[k]), r(q, kept[q]), w(k, i) });
        kept[k] = i;
    }
    for (std.enums.values(Level)) |l| {
        var m: Meter = .{};
        try testing.expect((try elle.check(m.allocator(), &h, .{ .level = l, .realtime = true })).ok());
        errdefer std.debug.print("{t}: {d} bytes\n", .{ l, m.peak });
        try testing.expect(m.peak < 20 << 20);
        try testing.expectEqual(0, m.now);
    }
}
