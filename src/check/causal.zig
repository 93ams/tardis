//! Causal consistency of transactions, for `elle.check` (plan5.md item 21,
//! revision 227).
//!
//! What a transaction saw, and what its session did before it, it came
//! after; so did all that came after it (`co`: session order and
//! write-read edges, closed). A history is causally consistent if each
//! transaction's reads fit some order of what it came after:
//!
//! * of a register, the last write to the key in that order;
//! * of a list, every append to the key in it, in that order.
//!
//! Sessions may disagree on the order of writes neither of which came
//! after the other. With convergence they may not: one order has to do for
//! all. That is the definition of Biswas and Enea ("On the Complexity of
//! Checking Transactional Consistency", OOPSLA 2019); the first is weak
//! causal consistency of Bouajjani et al. ("On Verifying Causal
//! Consistency", POPL 2017), by transactions. Values are unique per key, so
//! both are decided exactly, not guessed: a read names its writer, and for
//! each other writer of the key that came before the reader there is one
//! place it can have.

const std = @import("std");
const Allocator = std.mem.Allocator;
const elle = @import("elle.zig");
const Edge = elle.Edge;

/// For each transaction, those it came after.
pub const Past = struct {
    n: u32,
    words: usize,
    bits: []u64,

    pub fn initEmpty(a: Allocator, n: u32) !Past {
        const words = (@as(usize, n) + 63) / 64;
        return .{ .n = n, .words = words, .bits = try a.alloc(u64, n * words) };
    }

    /// Over `edges`; false if they have a cycle. `a`: scratch.
    pub fn fill(p: Past, a: Allocator, edges: []const Edge) !bool {
        @memset(p.bits, 0);
        const g: elle.Graph = try .init(a, p.n, edges);
        const waits = try a.alloc(u32, p.n);
        @memset(waits, 0);
        for (edges) |e| waits[e.to] += 1;
        var ready: std.ArrayList(u32) = try .initCapacity(a, p.n);
        for (waits, 0..) |w, v| if (w == 0) ready.appendAssumeCapacity(@intCast(v));
        var done: usize = 0;
        while (done < ready.items.len) : (done += 1) {
            const v = ready.items[done];
            for (g.out(v)) |e| {
                if (!p.before(v, e.to)) {
                    for (p.row(e.to), p.row(v)) |*to, from| to.* |= from;
                    p.row(e.to)[v / 64] |= @as(u64, 1) << @intCast(v % 64);
                }
                waits[e.to] -= 1;
                if (waits[e.to] == 0) ready.appendAssumeCapacity(e.to);
            }
        }
        return done == p.n;
    }

    fn row(p: Past, v: u32) []u64 {
        return p.bits[v * p.words ..][0..p.words];
    }

    /// `first` came before `then`.
    pub fn before(p: Past, first: u32, then: u32) bool {
        return p.row(then)[first / 64] >> @intCast(first % 64) & 1 != 0;
    }
};

/// Some transactions none of which came before another, to leave out those
/// that did: a chain of edges says it already. It may forget, which leaves
/// an edge too many.
pub const Few = struct {
    items: [32]u32 = undefined,
    len: usize = 0,

    pub fn clear(f: *Few) void {
        f.len = 0;
    }

    pub fn add(f: *Few, t: u32) void {
        if (f.len == f.items.len) return;
        f.items[f.len] = t;
        f.len += 1;
    }

    /// One of them (moved by `by`) came after `t`, or before.
    pub fn any(f: *const Few, past: Past, comptime what: enum { after, before }, t: u32, by: u32) bool {
        for (f.items[0..f.len]) |x| if (if (what == .after) past.before(t, x + by) else past.before(x + by, t)) return true;
        return false;
    }
};

/// Who wrote what. Only transactions that took effect (`took`).
const Writes = struct {
    by: std.AutoHashMapUnmanaged(elle.KeyValue, u32) = .empty,
    of: std.AutoHashMapUnmanaged(u64, std.ArrayList(u32)) = .empty,

    fn add(w: *Writes, a: Allocator, key: u64, value: u64, t: u32) !void {
        try w.by.put(a, .{ .key = key, .value = value }, t);
        const of = try w.of.getOrPut(a, key);
        if (!of.found_existing) of.value_ptr.* = .empty;
        const items = of.value_ptr.items;
        if (items.len == 0 or items[items.len - 1] != t) try of.value_ptr.append(a, t);
    }
};

/// Adds what it finds to `report`. `base`: session order, write-read edges
/// and, if asked for, real time. `took`: whose writes are there.
pub fn check(a: Allocator, txns: []const elle.Txn, took: []const bool, base: []const Edge, convergent: bool, report: *elle.Report) !void {
    const n: u32 = @intCast(txns.len);
    const past: Past = try .initEmpty(a, n);
    if (!try past.fill(a, base)) return elle.cycles(a, n, base, .serializable, report);

    var writes: Writes = .{};
    for (txns, took, 0..) |t, there, i| if (there) for (t.ops) |op| switch (op) {
        inline .append, .write => |w| try writes.add(a, w.key, w.value, @intCast(i)),
        else => {},
    };

    // `base` once more, without what a chain of the rest says.
    var few: Few = .{};
    var least: std.ArrayList(Edge) = .empty;
    {
        const from = try a.dupe(Edge, base);
        std.mem.sort(Edge, from, {}, struct {
            fn less(_: void, x: Edge, y: Edge) bool {
                return if (x.to == y.to) x.from > y.from else x.to < y.to;
            }
        }.less);
        for (from, 0..) |e, i| {
            if (i == 0 or from[i - 1].to != e.to) few.clear() else if (from[i - 1].from == e.from) continue;
            if (few.any(past, .after, e.from, 0)) continue;
            few.add(e.from);
            try least.append(a, e);
        }
    }
    var ring: Ring = try .init(a, n, least.items);

    // The places that reads give to writes: one reader's, and everyone's.
    var mine: std.ArrayList(Edge) = .empty;
    var all: std.AutoArrayHashMapUnmanaged(Edge, void) = .empty;
    var values: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (txns, 0..) |t, i| {
        if (t.status != .committed) continue;
        const reader: u32 = @intCast(i);
        mine.clearRetainingCapacity();
        for (t.ops, 0..) |op, o| switch (op) {
            .read_reg => |rd| {
                if (wroteBefore(t.ops[0..o], rd.key)) continue; // its own: `internal`
                const others = (writes.of.get(rd.key) orelse continue).items;
                const from: ?u32 = if (rd.value) |v| writes.by.get(.{ .key = rd.key, .value = v }) orelse continue else null;
                // The last ones will do.
                few.clear();
                var k = others.len;
                while (k > 0) {
                    k -= 1;
                    const other = others[k];
                    if (other == reader or other == from or !past.before(other, reader)) continue;
                    if (few.any(past, .after, other, 0)) continue;
                    few.add(other);
                    if (from == null or past.before(from.?, other)) {
                        stale(report, reader, rd.key, other);
                    } else if (!past.before(other, from.?)) try mine.append(a, .{ .from = other, .to = from.?, .kind = .ww });
                }
            },
            .read => |rd| {
                values.clearRetainingCapacity();
                var last: ?u32 = null;
                for (rd.values) |v| {
                    try values.put(a, v, {});
                    const w = writes.by.get(.{ .key = rd.key, .value = v }) orelse continue;
                    if (last) |l| if (l != w and !past.before(l, w)) try mine.append(a, .{ .from = l, .to = w, .kind = .ww });
                    last = w;
                }
                const others = writes.of.get(rd.key) orelse continue;
                for (others.items) |other| {
                    if (other == reader or !past.before(other, reader)) continue;
                    for (txns[other].ops) |w| switch (w) {
                        .append => |ap| if (ap.key == rd.key and !values.contains(ap.value)) stale(report, reader, rd.key, other),
                        else => {},
                    };
                }
            },
            else => {},
        };
        if (mine.items.len == 0) continue;
        if (convergent) for (mine.items) |e| try all.put(a, e, {});
        if (!try ring.closes(a, mine.items)) continue;
        report.found.insert(.fractured_read);
        if (report.misfit != null) continue;
        var writer = mine.items[mine.items.len - 1].from;
        try mine.appendSlice(a, base);
        try elle.cycles(a, n, mine.items, .{ .only = .fractured_read }, report);
        for (report.cycle[0..report.cycle_len], report.cycle_edges[0..report.cycle_len]) |v, kind| if (kind == .ww) {
            writer = v;
        };
        report.misfit = .{ .reader = reader, .key = null, .writer = writer };
    }
    if (!convergent or !report.ok() or !try ring.closes(a, all.keys())) return;
    mine.clearRetainingCapacity();
    try mine.appendSlice(a, all.keys());
    try mine.appendSlice(a, base);
    try elle.cycles(a, n, mine.items, .{ .only = .divergence }, report);
}

/// Whether some edges make a cycle with those it was made for.
const Ring = struct {
    g: elle.Graph,
    waits: []u32,
    left: []u32,
    /// The added edges that leave a vertex: the first, and after each the next.
    first: []u32,
    next: std.ArrayList(u32) = .empty,
    ready: std.ArrayList(u32),

    const none = std.math.maxInt(u32);

    fn init(a: Allocator, n: u32, edges: []const Edge) !Ring {
        const waits = try a.alloc(u32, n);
        @memset(waits, 0);
        for (edges) |e| waits[e.to] += 1;
        return .{
            .g = try .init(a, n, edges),
            .waits = waits,
            .left = try a.alloc(u32, n),
            .first = try a.alloc(u32, n),
            .ready = try .initCapacity(a, n),
        };
    }

    fn closes(r: *Ring, a: Allocator, added: []const Edge) !bool {
        @memcpy(r.left, r.waits);
        @memset(r.first, none);
        try r.next.resize(a, added.len);
        for (added, r.next.items, 0..) |e, *next, i| {
            r.left[e.to] += 1;
            next.* = r.first[e.from];
            r.first[e.from] = @intCast(i);
        }
        r.ready.clearRetainingCapacity();
        for (r.left, 0..) |w, v| if (w == 0) r.ready.appendAssumeCapacity(@intCast(v));
        var done: usize = 0;
        while (done < r.ready.items.len) : (done += 1) {
            const v = r.ready.items[done];
            for (r.g.out(v)) |e| r.arrive(e.to);
            var i = r.first[v];
            while (i != none) : (i = r.next.items[i]) r.arrive(added[i].to);
        }
        return done < r.left.len;
    }

    fn arrive(r: *Ring, v: u32) void {
        r.left[v] -= 1;
        if (r.left[v] == 0) r.ready.appendAssumeCapacity(v);
    }
};

fn wroteBefore(ops: []const elle.Op, key: u64) bool {
    for (ops) |op| switch (op) {
        .write => |w| if (w.key == key) return true,
        else => {},
    };
    return false;
}

fn stale(report: *elle.Report, reader: u32, key: u64, writer: u32) void {
    report.found.insert(.stale_read);
    if (report.misfit == null) report.misfit = .{ .reader = reader, .key = key, .writer = writer };
}
