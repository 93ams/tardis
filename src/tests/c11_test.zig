//! `Options.atomics = .c11` (`src/sim/weak.zig`, revision 217) against the
//! model's own definition. `allowed` works out which outcomes of a small
//! program RC11 allows (Lahav and others, "Repairing Sequential Consistency
//! in C/C++11", 2017), by trying every way its loads may read and its
//! stores be ordered and keeping those the axioms accept. It shares no code
//! with the simulation, which only ever runs the program forward.
//! Its release sequences are C++20's (P0982), as compilers have them: the
//! read-modify-writes only, not later stores of the same thread.

const std = @import("std");
const tardis = @import("../root.zig");
const weak = @import("../sim/weak.zig");
const Env = tardis.Env;
const Io = std.Io;
const testing = std.testing;
const gpa = testing.allocator;
const Order = std.builtin.AtomicOrder;

const Op = struct {
    kind: enum { load, store, add },
    location: u1,
    order: Order,
    value: u5 = 0,

    fn reads(o: Op) bool {
        return o.kind != .store;
    }
    fn writes(o: Op) bool {
        return o.kind != .load;
    }
    fn acquires(o: Op) bool {
        return o.reads() and (o.order == .acquire or o.order == .acq_rel or o.order == .seq_cst);
    }
    fn releases(o: Op) bool {
        return o.writes() and (o.order == .release or o.order == .acq_rel or o.order == .seq_cst);
    }
};

const Program = struct {
    threads: []const []const Op,
};

/// What every load read, thread by thread, and what the two atomics held
/// at the end: five bits each.
const Outcome = u64;

const Outcomes = std.AutoArrayHashMapUnmanaged(Outcome, void);

// ----------------------------------------------------------------------
// The axioms

const events_max = 12;
const Set = u16;
const Relation = [events_max]Set;

const empty: Relation = @splat(0);

fn has(r: *const Relation, a: usize, b: usize) bool {
    return r[a] >> @intCast(b) & 1 == 1;
}

fn add(r: *Relation, a: usize, b: usize) void {
    r[a] |= @as(Set, 1) << @intCast(b);
}

fn join(a: Relation, b: Relation) Relation {
    var r = a;
    for (&r, b) |*x, y| x.* |= y;
    return r;
}

/// a ; b
fn then(a: Relation, b: Relation) Relation {
    var r = empty;
    for (0..events_max) |x| for (0..events_max) |y| {
        if (has(&a, x, y)) r[x] |= b[y];
    };
    return r;
}

fn closure(a: Relation) Relation {
    var r = a;
    for (0..events_max) |k| for (0..events_max) |x| {
        if (has(&r, x, k)) r[x] |= r[k];
    };
    return r;
}

fn irreflexive(r: Relation) bool {
    for (0..events_max) |x| if (has(&r, x, x)) return false;
    return true;
}

const Search = struct {
    ops: [events_max]Op = undefined,
    n: usize = 0,
    sb: Relation = empty,
    /// The store each load reads.
    from: [events_max]u8 = @splat(0),
    /// The stores to each location, in modification order.
    order: [2][events_max]u8 = undefined,
    order_len: [2]usize = .{ 0, 0 },
    found: *Outcomes,

    fn sameLocation(s: *const Search, r: Relation, same: bool) Relation {
        var out = empty;
        for (0..s.n) |x| for (0..s.n) |y| {
            if (has(&r, x, y) and (s.ops[x].location == s.ops[y].location) == same) add(&out, x, y);
        };
        return out;
    }

    /// Every load reads something, every location's stores have an order.
    fn judge(s: *Search) !void {
        const n = s.n;
        var rf = empty;
        for (0..n) |r| if (s.ops[r].reads()) add(&rf, s.from[r], r);
        // No value out of nothing.
        if (!irreflexive(closure(join(s.sb, rf)))) return;
        var mo = empty;
        for (s.order, s.order_len) |o, len| for (0..len) |i| for (i + 1..len) |j| add(&mo, o[i], o[j]);
        var fr = empty;
        for (0..n) |r| if (s.ops[r].reads()) for (0..n) |w| {
            if (w != r and has(&mo, s.from[r], w)) add(&fr, r, w);
        };
        // A read-modify-write stands right after what it read.
        for (s.order, s.order_len) |o, len| for (0..len) |i| {
            if (s.ops[o[i]].kind == .add and (i == 0 or o[i - 1] != s.from[o[i]])) return;
        };
        var sw = empty;
        for (0..n) |r| {
            if (!s.ops[r].acquires()) continue;
            var w: usize = s.from[r];
            while (true) {
                if (s.ops[w].releases()) add(&sw, w, r);
                if (s.ops[w].kind != .add) break;
                w = s.from[w];
            }
        }
        const hb = closure(join(s.sb, sw));
        const eco = closure(join(join(rf, mo), fr));
        if (!irreflexive(hb) or !irreflexive(then(hb, eco))) return;
        const apart = s.sameLocation(s.sb, false);
        const scb = join(join(join(s.sb, then(then(apart, hb), apart)), s.sameLocation(hb, true)), join(mo, fr));
        var psc = empty;
        for (2..n) |x| for (2..n) |y| {
            if (s.ops[x].order == .seq_cst and s.ops[y].order == .seq_cst and has(&scb, x, y)) add(&psc, x, y);
        };
        if (!irreflexive(closure(psc))) return;
        // The values, now that no load waits for itself.
        var out: Outcome = 0;
        for (2..n) |r| if (s.ops[r].reads()) {
            out = out << 5 | s.valueOf(s.from[r]);
        };
        for (s.order, s.order_len) |o, len| out = out << 5 | s.valueOf(o[len - 1]);
        try s.found.put(gpa, out, {});
    }

    fn valueOf(s: *const Search, w: usize) u5 {
        const o = s.ops[w];
        return if (o.kind == .add) s.valueOf(s.from[w]) + o.value else o.value;
    }

    fn orders(s: *Search, location: usize, left: Set) anyerror!void {
        if (left == 0) return if (location == 0) s.orders(1, s.storesTo(1)) else s.judge();
        for (0..s.n) |w| {
            const bit = @as(Set, 1) << @intCast(w);
            if (left & bit == 0) continue;
            s.order[location][s.order_len[location]] = @intCast(w);
            s.order_len[location] += 1;
            try s.orders(location, left & ~bit);
            s.order_len[location] -= 1;
        }
    }

    fn storesTo(s: *const Search, location: usize) Set {
        var set: Set = 0;
        for (2..s.n) |w| if (s.ops[w].writes() and s.ops[w].location == location) {
            set |= @as(Set, 1) << @intCast(w);
        };
        return set;
    }

    fn reads(s: *Search, r: usize) anyerror!void {
        if (r == s.n) return s.orders(0, s.storesTo(0));
        if (!s.ops[r].reads()) return s.reads(r + 1);
        for (0..s.n) |w| {
            if (w == r or !s.ops[w].writes() or s.ops[w].location != s.ops[r].location) continue;
            s.from[r] = @intCast(w);
            try s.reads(r + 1);
        }
    }
};

fn allowed(p: Program) !Outcomes {
    var found: Outcomes = .empty;
    errdefer found.deinit(gpa);
    var s: Search = .{ .found = &found };
    // The two atomics' first values, before everything.
    for (0..2) |l| {
        s.ops[l] = .{ .kind = .store, .location = @intCast(l), .order = .monotonic };
        s.order[l][0] = @intCast(l);
        s.order_len[l] = 1;
    }
    s.n = 2;
    for (p.threads) |ops| {
        const first = s.n;
        for (ops) |o| {
            s.ops[s.n] = o;
            for (first..s.n) |before| add(&s.sb, before, s.n);
            for (0..2) |l| add(&s.sb, l, s.n);
            s.n += 1;
        }
    }
    try s.reads(2);
    return found;
}

// ----------------------------------------------------------------------
// The simulation

const Value = tardis.atomic.Value(u32);

const Machine = struct {
    var program: Program = undefined;
    var seen: *Outcomes = undefined;

    const Shared = struct {
        at: [2]Value = @splat(.init(0)),
        read: [4][4]u5 = undefined,
    };

    fn runs(s: *Shared, t: usize) void {
        var n: usize = 0;
        for (program.threads[t]) |o| {
            const a = &s.at[o.location];
            const got: ?u32 = switch (o.kind) {
                .load => switch (o.order) {
                    inline .monotonic, .acquire, .seq_cst => |order| a.load(order),
                    else => unreachable,
                },
                .store => blk: {
                    switch (o.order) {
                        inline .monotonic, .release, .seq_cst => |order| a.store(o.value, order),
                        else => unreachable,
                    }
                    break :blk null;
                },
                .add => switch (o.order) {
                    inline .monotonic, .acquire, .release, .acq_rel, .seq_cst => |order| a.fetchAdd(o.value, order),
                    else => unreachable,
                },
            };
            if (got) |v| {
                s.read[t][n] = @intCast(v);
                n += 1;
            }
        }
    }

    fn body(env: *Env) !void {
        var s: Shared = .{};
        var group: Io.Group = .init;
        for (0..program.threads.len) |t| try group.concurrent(env.io, runs, .{ &s, t });
        try group.await(env.io);
        var out: Outcome = 0;
        for (program.threads, 0..) |ops, t| {
            var n: usize = 0;
            for (ops) |o| if (o.reads()) {
                out = out << 5 | s.read[t][n];
                n += 1;
            };
        }
        for (&s.at) |*a| out = out << 5 | @as(u5, @intCast(a.load(.monotonic)));
        try seen.put(gpa, out, {});
    }

    fn outcomes(p: Program, iterations: u32) !Outcomes {
        var found: Outcomes = .empty;
        errdefer found.deinit(gpa);
        program = p;
        seen = &found;
        try tardis.check(gpa, body, .{ .iterations = iterations, .atomics = .c11, .preempt_ppm = 500_000, .determinism_check_every = 0, .swarm = false, .report = false });
        return found;
    }
};

/// The simulation gives every outcome RC11 allows, and no other.
fn expectExactly(p: Program, iterations: u32) !void {
    var may = try allowed(p);
    defer may.deinit(gpa);
    var does = try Machine.outcomes(p, iterations);
    defer does.deinit(gpa);
    for (does.keys()) |o| if (!may.contains(o)) {
        std.debug.print("not allowed: {o}\n", .{o});
        return error.NotAllowed;
    };
    for (may.keys()) |o| if (!does.contains(o)) {
        std.debug.print("never seen: {o}, of {d}\n", .{ o, may.count() });
        return error.NeverSeen;
    };
}

fn expectOutcome(p: Program, reads: []const u5, possible: bool) !void {
    var may = try allowed(p);
    defer may.deinit(gpa);
    const some = for (may.keys()) |o| {
        var rest = o >> 10;
        var i = reads.len;
        while (i > 0) : (rest >>= 5) {
            i -= 1;
            if (rest & 31 != reads[i]) break;
        } else break true;
    } else false;
    try testing.expectEqual(possible, some);
}

fn ld(location: u1, order: Order) Op {
    return .{ .kind = .load, .location = location, .order = order };
}
fn st(location: u1, value: u5, order: Order) Op {
    return .{ .kind = .store, .location = location, .value = value, .order = order };
}
fn fa(location: u1, value: u5, order: Order) Op {
    return .{ .kind = .add, .location = location, .value = value, .order = order };
}

const Named = struct { program: Program, reads: []const u5, possible: bool };

fn named(comptime release: Order, comptime acquire: Order) [8]Named {
    const relaxed = release == .monotonic;
    const sc = release == .seq_cst;
    return .{
        // Message passing: the flag seen and the message not.
        .{ .program = .{ .threads = &.{ &.{ st(0, 1, .monotonic), st(1, 1, release) }, &.{ ld(1, acquire), ld(0, .monotonic) } } }, .reads = &.{ 1, 0 }, .possible = relaxed },
        // Store buffering: neither sees the other's store.
        .{ .program = .{ .threads = &.{ &.{ st(0, 1, release), ld(1, acquire) }, &.{ st(1, 1, release), ld(0, acquire) } } }, .reads = &.{ 0, 0 }, .possible = !sc },
        // Load buffering: each reads the store the other makes after its
        // load. ARM and C11 allow it, RC11 does not.
        .{ .program = .{ .threads = &.{ &.{ ld(0, acquire), st(1, 1, release) }, &.{ ld(1, acquire), st(0, 1, release) } } }, .reads = &.{ 1, 1 }, .possible = false },
        // Two stores seen in two orders.
        .{ .program = .{ .threads = &.{ &.{st(0, 1, release)}, &.{st(1, 1, release)}, &.{ ld(0, acquire), ld(1, acquire) }, &.{ ld(1, acquire), ld(0, acquire) } } }, .reads = &.{ 1, 0, 1, 0 }, .possible = !sc },
        // The same with read-modify-writes for the stores.
        .{ .program = .{ .threads = &.{ &.{ fa(0, 1, if (relaxed) .monotonic else if (sc) .seq_cst else .acq_rel), ld(1, acquire) }, &.{ fa(1, 1, if (relaxed) .monotonic else if (sc) .seq_cst else .acq_rel), ld(0, acquire) } } }, .reads = &.{ 0, 0, 0, 0 }, .possible = !sc },
        // `.seq_cst` loads of what others stored with less.
        .{ .program = .{ .threads = &.{ &.{st(0, 1, .release)}, &.{st(1, 1, .release)}, &.{ ld(0, acquire), ld(1, acquire) }, &.{ ld(1, acquire), ld(0, acquire) } } }, .reads = &.{ 1, 0, 1, 0 }, .possible = true },
        // Two loads of one atomic never go back.
        .{ .program = .{ .threads = &.{ &.{ st(0, 1, release), st(0, 2, release) }, &.{ ld(0, acquire), ld(0, acquire) } } }, .reads = &.{ 2, 1 }, .possible = false },
        // What one read and passed on, the third sees.
        .{ .program = .{ .threads = &.{ &.{st(0, 1, release)}, &.{ ld(0, acquire), st(1, 1, release) }, &.{ ld(1, acquire), ld(0, acquire) } } }, .reads = &.{ 1, 1, 0 }, .possible = relaxed },
    };
}

test "c11: the litmus tests MP, SB, LB, IRIW, CoRR and WRC, in three orderings" {
    inline for (.{ .{ .monotonic, .monotonic }, .{ .release, .acquire }, .{ .seq_cst, .seq_cst } }) |orders| {
        for (comptime named(orders[0], orders[1])) |l| {
            try expectOutcome(l.program, l.reads, l.possible);
            try expectExactly(l.program, 8000);
        }
    }
}

test "c11: stores of two threads overtake each other, and a release passes through a read-modify-write" {
    // Both first stores win: 1 and 1 at the end.
    try expectExactly(.{ .threads = &.{ &.{ st(0, 1, .release), st(1, 2, .release) }, &.{ st(1, 1, .release), st(0, 2, .release) } } }, 8000);
    try expectExactly(.{ .threads = &.{ &.{ st(0, 1, .seq_cst), st(1, 2, .seq_cst) }, &.{ st(1, 1, .seq_cst), st(0, 2, .seq_cst) } } }, 8000);
    const passes: Program = .{ .threads = &.{ &.{ st(0, 1, .monotonic), st(1, 1, .release) }, &.{fa(1, 1, .monotonic)}, &.{ ld(1, .acquire), ld(0, .monotonic) } } };
    try expectOutcome(passes, &.{ 1, 2, 0 }, false);
    try expectExactly(passes, 8000);
}

fn drawn(r: std.Random, ops: *[4][3]Op, threads: *[4][]const Op) Program {
    const count = r.intRangeAtMost(usize, 2, 4);
    var value: u5 = 1;
    for (0..count) |t| {
        const len: usize = if (count == 2) r.intRangeAtMost(usize, 2, 3) else if (count == 3) 2 else r.intRangeAtMost(usize, 1, 2);
        for (ops[t][0..len]) |*o| {
            const location = r.int(u1);
            switch (r.uintLessThan(u8, 9)) {
                0...3 => o.* = ld(location, ([_]Order{ .monotonic, .acquire, .seq_cst })[r.uintLessThan(usize, 3)]),
                4...7 => {
                    o.* = st(location, value, ([_]Order{ .monotonic, .release, .seq_cst })[r.uintLessThan(usize, 3)]);
                    value += 1;
                },
                else => o.* = fa(location, 8, ([_]Order{ .monotonic, .acquire, .release, .acq_rel, .seq_cst })[r.uintLessThan(usize, 5)]),
            }
        }
        threads[t] = ops[t][0..len];
    }
    return .{ .threads = threads[0..count] };
}

test "c11: random programs do what RC11 allows and nothing else" {
    var prng: std.Random.DefaultPrng = .init(0xC11);
    var ops: [4][3]Op = undefined;
    var threads: [4][]const Op = undefined;
    var may_total: usize = 0;
    var seen_total: usize = 0;
    const programs = 120;
    for (0..programs) |_| {
        const p = drawn(prng.random(), &ops, &threads);
        // Two of 8 and seven stores fit five bits.
        var adds: usize = 0;
        for (p.threads) |t| for (t) |o| {
            adds += @intFromBool(o.kind == .add);
        };
        if (adds > 2) continue;
        var may = try allowed(p);
        defer may.deinit(gpa);
        var does = try Machine.outcomes(p, 1000);
        defer does.deinit(gpa);
        for (does.keys()) |o| if (!may.contains(o)) {
            std.debug.print("not allowed: {o}\n", .{o});
            for (p.threads) |t| {
                for (t) |x| std.debug.print("{t}({d}, {d}, {t}) ", .{ x.kind, x.location, x.value, x.order });
                std.debug.print("\n", .{});
            }
            return error.NotAllowed;
        };
        may_total += may.count();
        seen_total += does.count();
    }
    // Rare ones need more runs than this; most are seen.
    try testing.expect(seen_total * 10 > may_total * 8);
}

// ----------------------------------------------------------------------
// Programs as people write them

/// One task fills in a record and raises a flag; another waits for it.
fn published(comptime raise: Order, comptime look: Order) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            record: Value = .init(0),
            ready: Value = .init(0),

            fn publish(s: *@This()) void {
                s.record.store(7, .monotonic);
                s.ready.store(1, raise);
            }
        };
        fn run(env: *Env) !void {
            var s: Shared = .{};
            var f = try env.io.concurrent(Shared.publish, .{&s});
            defer f.await(env.io);
            while (s.ready.load(look) == 0) std.atomic.spinLoopHint();
            if (s.record.load(.monotonic) != 7) return error.RecordNotSeen;
        }
    }.run;
}

const quiet: tardis.Options = .{ .iterations = 300, .atomics = .c11, .report = false };

test "c11: a flag raised without release, or read without acquire, is found" {
    try tardis.check(gpa, published(.release, .acquire), quiet);
    try testing.expectError(error.RecordNotSeen, tardis.check(gpa, published(.monotonic, .acquire), quiet));
    try testing.expectError(error.RecordNotSeen, tardis.check(gpa, published(.release, .monotonic), quiet));
    // x86 does not show it.
    var tso = quiet;
    tso.atomics = .tso;
    try tardis.check(gpa, published(.monotonic, .monotonic), tso);
}

test "c11: an exhaustive search finds the flag raised without release" {
    // A run's settings are decisions too, and would use up the depth.
    var o = quiet;
    o.swarm = false;
    const bad = try tardis.exhaustive(gpa, published(.monotonic, .acquire), o, .{ .depth_max = 10 });
    try testing.expectEqual(error.RecordNotSeen, bad.failure.?);
    const good = try tardis.exhaustive(gpa, published(.release, .acquire), o, .{ .depth_max = 10 });
    try testing.expectEqual(null, good.failure);
}

/// Counters behind what orders tasks: `.monotonic` is enough for them.
fn behindLocks(env: *Env) !void {
    const Shared = struct {
        lock: tardis.sync.Mutex = .init,
        rw: tardis.sync.RwLock = .init,
        n: Value = .init(0),
        m: Value = .init(0),
        k: Value = .init(0),

        fn work(s: *@This(), io: Io) !void {
            if (s.n.load(.monotonic) == 5) return error.OlderThanTheStart;
            for (0..2) |_| {
                try s.lock.lock(io);
                s.n.store(s.n.load(.monotonic) + 1, .monotonic);
                s.lock.unlock(io);
                try s.rw.lock(io);
                s.m.store(s.m.load(.monotonic) + 1, .monotonic);
                s.rw.unlock(io);
                while (!s.lock.tryLock()) _ = s.k.load(.monotonic);
                s.k.store(s.k.load(.monotonic) + 1, .monotonic);
                s.lock.unlock(io);
            }
        }
    };
    var s: Shared = .{};
    // Before they start: both see it.
    s.n.store(5, .monotonic);
    s.n.store(0, .monotonic);
    var a = try env.io.concurrent(Shared.work, .{ &s, env.io });
    var b = try env.io.concurrent(Shared.work, .{ &s, env.io });
    try a.await(env.io);
    try b.await(env.io);
    try testing.expectEqual(4, s.n.load(.monotonic));
    try testing.expectEqual(4, s.m.load(.monotonic));
    try testing.expectEqual(4, s.k.load(.monotonic));
}

test "c11: the locks of tardis.sync, a spawn and an await order what tasks see" {
    try tardis.check(gpa, behindLocks, quiet);
}

fn weakSwap(env: *Env) !void {
    _ = env;
    var v: Value = .init(3);
    if (v.cmpxchgWeak(3, 4, .acq_rel, .monotonic)) |was| {
        try testing.expectEqual(3, was);
        return error.FailedForNoReason;
    }
    try testing.expectEqual(4, v.load(.monotonic));
    try testing.expectEqual(null, v.cmpxchgStrong(4, 5, .acq_rel, .monotonic));
}

test "c11: only a weak compare and swap fails without a reason" {
    try testing.expectError(error.FailedForNoReason, tardis.check(gpa, weakSwap, quiet));
    var tso = quiet;
    tso.atomics = .tso;
    try tardis.check(gpa, weakSwap, tso);
}

/// More atomics than have a history, and more stores than one keeps.
fn many(env: *Env) !void {
    const Shared = struct {
        all: [weak.locations_max + 8]Value = @splat(.init(0)),

        fn fill(s: *@This()) void {
            for (&s.all) |*v| v.store(1, .monotonic);
            for (2..2 + 2 * weak.history_max) |n| s.all[0].store(@intCast(n), .monotonic);
            s.all[s.all.len - 1].store(2, .release);
        }
    };
    const s = try env.allocator.create(Shared);
    defer env.allocator.destroy(s);
    s.* = .{};
    // In order, so that it is the last that have no history.
    for (&s.all) |*v| _ = v.load(.monotonic);
    var f = try env.io.concurrent(Shared.fill, .{s});
    defer f.await(env.io);
    while (s.all[s.all.len - 1].load(.acquire) != 2) std.atomic.spinLoopHint();
    for (s.all[1 .. s.all.len - 1]) |*v| try testing.expectEqual(1, v.load(.monotonic));
    try testing.expectEqual(1 + 2 * weak.history_max, s.all[0].load(.monotonic));
}

test "c11: past its limits the model is only stronger" {
    var o = quiet;
    o.iterations = 10;
    try tardis.check(gpa, many, o);
}

/// Uses up the atomics that have a history, at other addresses each time.
fn usesUp(env: *Env) !void {
    const n = weak.locations_max - 8;
    const all = try env.allocator.alloc(Value, n * (env.iteration + 1));
    defer env.allocator.free(all);
    @memset(all, .init(0));
    for (all[n * env.iteration ..]) |*v| _ = v.load(.monotonic);
    if (env.iteration == 0) return;
    return published(.monotonic, .acquire)(env);
}

test "c11: a run begins with no history of the last one" {
    var o = quiet;
    o.iterations = 4;
    o.preempt_ppm = 500_000;
    o.shrink = false;
    try testing.expectError(error.RecordNotSeen, tardis.check(gpa, usesUp, o));
}

// ----------------------------------------------------------------------
// What orders tasks, and memory used again (found by review)

const Pair = struct {
    x: Value = .init(0),
    y: Value = .init(0),

    fn first(s: *Pair) void {
        s.x.store(1, .monotonic);
    }
};

/// The task awaited has already ended, so the await does not wait.
fn awaited(comptime how: enum { future, group, cancel }) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var s: Pair = .{};
            var g: Io.Group = .init;
            var f: ?Io.Future(void) = null;
            if (how == .future) f = try env.io.concurrent(Pair.first, .{&s}) else try g.concurrent(env.io, Pair.first, .{&s});
            _ = s.y.load(.monotonic);
            const ran = s.x.load(.monotonic) == 1;
            switch (how) {
                .future => f.?.await(env.io),
                .group => try g.await(env.io),
                .cancel => g.cancel(env.io),
            }
            if (how == .cancel and !ran) return;
            if (s.x.load(.monotonic) != 1) return error.Stale;
        }
    }.run;
}

const often: tardis.Options = .{ .iterations = 1500, .atomics = .c11, .preempt_ppm = 500_000 };

test "c11: what a task did is seen once it is awaited" {
    try tardis.check(gpa, awaited(.future), often);
    try tardis.check(gpa, awaited(.group), often);
    try tardis.check(gpa, awaited(.cancel), often);
}

/// One task hands something over by `tardis.sync`, another takes it.
fn handed(comptime by: enum { event, looked, semaphore, queue, condition }) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            x: Value = .init(0),
            y: Value = .init(0),
            event: tardis.sync.Event = .unset,
            sem: tardis.sync.Semaphore = .{},
            lock: tardis.sync.Mutex = .init,
            cond: tardis.sync.Condition = .init,
            there: bool = false,
            queue: tardis.sync.Queue(u8),

            fn gives(s: *@This(), io: Io) !void {
                s.x.store(1, .monotonic);
                switch (by) {
                    .event, .looked => s.event.set(io),
                    .semaphore => s.sem.post(io),
                    .queue => try s.queue.putOne(io, 1),
                    .condition => {
                        try s.lock.lock(io);
                        s.there = true;
                        s.lock.unlock(io);
                        s.cond.signal(io);
                    },
                }
            }
        };
        fn run(env: *Env) !void {
            const io = env.io;
            var buf: [2]u8 = undefined;
            var s: Shared = .{ .queue = .init(&buf) };
            var f = try io.concurrent(Shared.gives, .{ &s, io });
            defer f.await(io) catch {};
            _ = s.y.load(.monotonic);
            switch (by) {
                .event => try s.event.wait(io),
                .looked => while (!s.event.isSet()) {
                    _ = s.y.load(.monotonic);
                },
                .semaphore => try s.sem.wait(io),
                .queue => _ = try s.queue.getOne(io),
                .condition => {
                    try s.lock.lock(io);
                    defer s.lock.unlock(io);
                    while (!s.there) try s.cond.wait(io, &s.lock);
                },
            }
            if (s.x.load(.monotonic) != 1) return error.Stale;
        }
    }.run;
}

test "c11: an event, a semaphore, a queue and a condition of tardis.sync order tasks" {
    try tardis.check(gpa, handed(.event), often);
    try tardis.check(gpa, handed(.looked), often);
    try tardis.check(gpa, handed(.semaphore), often);
    try tardis.check(gpa, handed(.queue), often);
    try tardis.check(gpa, handed(.condition), often);
}

fn usesMemory(env: *Env, y: *Value) !void {
    for (0..4) |_| {
        const p = try env.allocator.create(Value);
        defer env.allocator.destroy(p);
        p.* = .init(0);
        if (p.load(.monotonic) != 0) return error.Stale;
        p.store(1, .monotonic);
        p.store(0, .monotonic);
        _ = y.load(.monotonic);
    }
}

fn heapAgain(env: *Env) !void {
    var y: Value = .init(0);
    var a = try env.io.concurrent(usesMemory, .{ env, &y });
    var b = try env.io.concurrent(usesMemory, .{ env, &y });
    const first = a.await(env.io);
    try b.await(env.io);
    try first;
}

/// Sees nothing in order with who hands it `at`.
fn looksAt(at: *tardis.atomic.Value(?*Value)) !void {
    const p = while (true) {
        if (at.load(.monotonic)) |p| break p;
    };
    if (p.load(.monotonic) != 0) return error.Stale;
}

/// The allocator gives the same place again once enough blocks have been
/// freed after it, if it is the last it gave.
fn placeAgain(env: *Env) !void {
    var at: tardis.atomic.Value(?*Value) = .init(null);
    var looks = try env.io.concurrent(looksAt, .{&at});
    const blocks = try gpa.alloc(*Value, 5000);
    defer gpa.free(blocks);
    for (blocks) |*b| b.* = try env.allocator.create(Value);
    const last = blocks[blocks.len - 1];
    last.* = .init(0);
    last.store(1, .monotonic);
    last.store(0, .monotonic);
    env.allocator.destroy(last);
    for (blocks[0 .. blocks.len - 1]) |b| env.allocator.destroy(b);
    const again = try env.allocator.create(Value);
    defer env.allocator.destroy(again);
    again.* = .init(0);
    same_places += @intFromBool(again == last);
    at.store(again, .monotonic);
    try looks.await(env.io);
}
var same_places: u32 = 0;

fn onStack(env: *Env) !void {
    var v: Value = .init(0);
    var other: Value = .init(0);
    if (v.load(.monotonic) != 0) return error.Stale;
    while (true) {
        v.store(1, .monotonic);
        v.store(0, .monotonic);
        _ = other.load(.monotonic);
        if (env.iteration == 1 << 30) break;
    }
}

fn stackAgain(comptime crash: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var y: Value = .init(0);
            for (0..4) |_| {
                const p: ?tardis.ProcessId = if (crash) null else try env.spawnProcess(1, onStack, .{env});
                if (crash) try env.spawnOn(1, onStack, .{env});
                for (0..6) |_| _ = y.load(.monotonic);
                if (p) |process| env.killProcess(process) else env.crashNode(1, .process_crash);
            }
        }
    }.run;
}

test "c11: an atomic in memory used again has no history" {
    var o = often;
    o.nodes = 2;
    try tardis.check(gpa, heapAgain, o);
    same_places = 0;
    o.iterations = 40;
    try tardis.check(gpa, placeAgain, o);
    try testing.expect(same_places >= 40);
    o.iterations = often.iterations;
    try tardis.check(gpa, stackAgain(false), o);
    try tardis.check(gpa, stackAgain(true), o);
}

/// The message is changed, not only read, by whoever saw the flag.
fn changed(comptime raise: Order, comptime how: enum { add, swap, exchange }) fn (*Env) anyerror!void {
    return struct {
        fn first(s: *Pair) void {
            s.x.store(1, .monotonic);
            s.y.store(1, raise);
        }
        fn run(env: *Env) !void {
            var s: Pair = .{};
            var f = try env.io.concurrent(first, .{&s});
            defer f.await(env.io);
            while (s.y.load(.acquire) == 0) {}
            const got = switch (how) {
                .add => s.x.fetchAdd(8, .monotonic),
                .swap => s.x.swap(8, .monotonic),
                .exchange => s.x.cmpxchgStrong(5, 6, .monotonic, .monotonic).?,
            };
            if (got == 0) return error.OldValueSeen;
        }
    }.run;
}

test "c11: a read-modify-write, or a compare and swap that fails, may read an old value too" {
    var o = often;
    o.report = false;
    inline for (.{ .add, .swap, .exchange }) |how| {
        try tardis.check(gpa, changed(.release, how), o);
        try testing.expectError(error.OldValueSeen, tardis.check(gpa, changed(.monotonic, how), o));
    }
    // The value left is the one the order of stores ends in.
    try expectExactly(.{ .threads = &.{ &.{ st(0, 1, .monotonic), st(1, 1, .monotonic) }, &.{ ld(1, .acquire), fa(0, 8, .monotonic) } } }, 8000);
    try expectExactly(.{ .threads = &.{ &.{ st(0, 1, .monotonic), fa(0, 8, .monotonic) }, &.{ fa(0, 16, .seq_cst), ld(0, .monotonic) } } }, 8000);
}

/// However old what they read is, no two read-modify-writes read the same.
fn counts(comptime how: enum { add, strong, weak }) fn (*Env) anyerror!void {
    return struct {
        fn work(v: *Value) void {
            for (0..3) |_| switch (how) {
                .add => _ = v.fetchAdd(1, .monotonic),
                .strong, .weak => {
                    var was = v.load(.monotonic);
                    while ((if (how == .weak) v.cmpxchgWeak(was, was + 1, .monotonic, .monotonic) else v.cmpxchgStrong(was, was + 1, .monotonic, .monotonic))) |now| was = now;
                },
            };
        }
        fn run(env: *Env) !void {
            var v: Value = .init(0);
            var g: Io.Group = .init;
            for (0..3) |_| try g.concurrent(env.io, work, .{&v});
            try g.await(env.io);
            try testing.expectEqual(9, v.load(.monotonic));
        }
    }.run;
}

test "c11: counting by read-modify-writes loses nothing" {
    var o = often;
    o.iterations = 500;
    try tardis.check(gpa, counts(.add), o);
    try tardis.check(gpa, counts(.strong), o);
    try tardis.check(gpa, counts(.weak), o);
}

test "c11: memory given out anew begins a history of its own" {
    const w = try weak.Weak.create(gpa, 2);
    defer w.destroy();
    const at = w.locate(0x1000, 0).?;
    _ = w.store(0, at, 0, 1, .monotonic);
    _ = w.store(0, at, 0, 0, .monotonic);
    try testing.expectEqual(3, w.readable(1, at, .monotonic));
    // Another block, and one that ends where this atomic begins.
    w.forget(0x1008, 64);
    w.forget(0x0ff8, 8);
    try testing.expectEqual(3, w.readable(1, w.locate(0x1000, 0).?, .monotonic));
    // Its own: small, or large.
    for ([_]usize{ 1, 4096 }) |len| {
        w.forget(0x1000, len);
        try testing.expectEqual(at, w.locate(0x1000, 0).?);
        try testing.expectEqual(1, w.readable(1, at, .monotonic));
        _ = w.store(0, at, 0, 1, .monotonic);
        try testing.expectEqual(at, w.locate(0x1000, 1).?);
        try testing.expectEqual(2, w.readable(1, at, .monotonic));
        _ = w.store(0, at, 0, 0, .monotonic);
    }
}

fn takesAndGivesBack(l: *Value, n: *u32) void {
    for (0..3) |_| {
        while (l.fetchAdd(1, .seq_cst) != 0) _ = l.fetchSub(1, .seq_cst);
        n.* += 1;
        tardis.yield();
        _ = l.fetchSub(1, .seq_cst);
    }
}

fn backsOff(env: *Env) !void {
    var l: Value = .init(0);
    var n: u32 = 0;
    var g: std.Io.Group = .init;
    for (0..3) |_| try g.concurrent(env.io, takesAndGivesBack, .{ &l, &n });
    try g.await(env.io);
    try testing.expectEqual(9, n);
}

test "a lock that takes, looks and gives back is had in the end, whatever the schedule" {
    for ([_]@FieldType(tardis.Options, "atomics"){ .tso, .c11 }) |atomics| {
        try tardis.check(gpa, backsOff, .{ .iterations = 200, .schedule = .pct, .atomics = atomics });
        try tardis.check(gpa, backsOff, .{ .iterations = 200, .preempt_ppm = 0, .atomics = atomics });
    }
}
