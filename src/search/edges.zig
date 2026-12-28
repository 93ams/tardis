//! Edges of the code under test as targets of directed exploration
//! (plan4.md P0.1, with their attribution and frontier; revision 202).
//!
//! In a build with Zig's edge counters (a module with `fuzz = true`, the
//! LLVM backend, an ELF or Mach-O target) every edge the compiler counted
//! in the code `Options.edge_scope` names is a **target**: it ran in some
//! run of the campaign, or it has not yet.
//!
//! **Attribution** (`Watch`). At each keyed draw of a run the counters in
//! scope are compared with what they were at the draw before: an edge whose
//! counter moved ran between the two. So each time an edge ran is known by
//! the draws around it, for the first and the last few times in a run. The
//! counters are read, never written: the security layer zeroes and sums
//! them for itself.
//!
//! **Frontier** (`Frontier`). An edge that has not run is reached from code
//! that has. Its **anchors** are the nearest edges that ran, of its function,
//! at or above its line (or further right on it, or, when none of those
//! ran, below it), up to `anchors_max`: the code just before it, and what
//! that is inside of (a loop's every turn, where the nearest ran in one). A
//! run that passed an anchor offers the draws around each time it did,
//! nearest first, those of the same task before the others' and its faults
//! before its other draws, each with another outcome: these are its
//! **flips**. A flip replays the run with the one draw forced and the run's
//! own forced draws kept. Whatever edge it reaches is an anchor in turn, a
//! draw deeper. An anchor is given the flips of `parents_max` runs of each
//! persona, and starts afresh with a run that passed it more often than
//! those before it, which is how a branch behind a count of failures is
//! come by. An edge whose anchors all had theirs is filed as not reached,
//! or, when none of those runs made a draw that could be flipped, as one no
//! decision reaches.
//!
//! The counters are the process's: a run during which another simulator
//! was there is not looked at.
//!
//! What it does not see: a branch the compiler gave no counter (its
//! coverage follows from others'), and code that was not compiled. The
//! second is reported by function, from the source (`Report.functions`). A
//! counter has 8 bits: an edge that ran a multiple of 256 times between two
//! draws reads as not run there, and may be filed as not reached. A draw of raw bits (`env.fuzz` of an
//! integer, random bytes) has no other outcomes to list and is not flipped.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const vfs = @import("../model/vfs.zig");
const decide = @import("../sim/decide.zig");
const explore = @import("explore.zig");

/// Whether this build of TARDIS carries edge counters.
pub const instrumented = builtin.fuzz and switch (builtin.object_format) {
    .elf, .macho => true,
    else => false,
};

const bounds: struct { start: []const u8, stop: []const u8 } = switch (builtin.object_format) {
    .elf => .{ .start = "__start_", .stop = "__stop_" },
    .macho => .{ .start = "\x01section$start$__DATA$", .stop = "\x01section$end$__DATA$" },
    else => .{ .start = "", .stop = "" },
};

fn section(comptime T: type, comptime name: []const u8) []T {
    if (!instrumented) return &.{};
    const start = @extern([*]T, .{ .name = bounds.start ++ name, .linkage = .weak }) orelse return &.{};
    const stop = @extern([*]T, .{ .name = bounds.stop ++ name, .linkage = .weak }) orelse return &.{};
    return start[0 .. stop - start];
}

/// The code edges are targets of: a source file by its repository path, as
/// the debug info names it relative to the current directory (forward
/// slashes), optionally narrowed to functions by their unqualified names.
/// Experimental (docs/stability.md).
pub const Scope = struct {
    file: []const u8,
    /// Empty: the whole file.
    functions: []const []const u8 = &.{},

    pub fn matches(s: Scope, path: []const u8, function: ?[]const u8) bool {
        if (!s.matchesFile(path)) return false;
        if (s.functions.len == 0) return true;
        return s.hasFunction(function orelse return false);
    }

    fn matchesFile(s: Scope, path: []const u8) bool {
        return std.mem.eql(u8, path, s.file) or
            (path.len > s.file.len and path[path.len - s.file.len - 1] == '/' and std.mem.endsWith(u8, path, s.file));
    }

    /// `name`: `example2.follower`, `example2.Foo(u8).bar` or `bar`.
    fn hasFunction(s: Scope, name: []const u8) bool {
        const last = name[if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| i + 1 else 0..];
        for (s.functions) |f| if (std.mem.eql(u8, last, f)) return true;
        return false;
    }
};

/// An edge in scope.
pub const Edge = struct {
    /// Its place in the counter table.
    counter: u32,
    scope: u16 = 0,
    line: u32,
    column: u32 = 0,
    /// Equal for two edges of one compiled function (on Mach-O: of functions
    /// of one name in a file).
    function: u64,
    /// Its function's name, as the debug info gives it.
    name: []const u8 = "",

    fn less(_: void, a: Edge, b: Edge) bool {
        if (a.function != b.function) return a.function < b.function;
        if (a.line != b.line) return a.line < b.line;
        if (a.column != b.column) return a.column < b.column;
        return a.counter < b.counter;
    }
};

/// A function of a scoped file that has no edge: nothing calls it, it runs
/// only while compiling, or it was inlined or is not counted
/// (`@disableInstrumentation`).
/// Line 0: a scope names it and its file has none of that name.
pub const Uncompiled = struct { scope: u16, line: u32, name: []const u8 };

/// Why edges are measured or not.
pub const Measured = enum(u8) {
    yes,
    /// `Options.edge_scope` is empty.
    no_scope,
    /// The build has no edge counters, or its target does not support them.
    not_instrumented,
    /// Another directed campaign in this process reads the counters, or
    /// another simulator was in the process during every run.
    in_use,
    /// The program's debug info could not be read.
    no_debug_info,
    /// A path in scope is the end of several files' paths and none is under
    /// the current directory: which is meant is not known.
    ambiguous_scope,
    /// No edge was compiled for the code in scope: its paths are not the
    /// debug info's, or its module was built without `fuzz = true`.
    nothing_in_scope,
};

/// When an edge ran in a run: before the draw logged at each index.
pub const Hits = struct {
    first: [half]u32,
    /// A ring: the hit number `i` (from `half`) at `i % half`.
    last: [half]u32,
    len: u32 = 0,

    const half = 4;
    pub const most = 2 * half;

    fn add(h: *Hits, at: u32) void {
        if (h.len < half) h.first[h.len] = at else h.last[h.len % half] = at;
        h.len += 1;
    }

    /// In the order they came, those between the first and the last few
    /// left out.
    pub fn slice(h: *const Hits, buf: *[2 * half]u32) []const u32 {
        const firsts: u32 = @min(h.len, half);
        @memcpy(buf[0..firsts], h.first[0..firsts]);
        if (h.len <= half) return buf[0..firsts];
        const lasts: u32 = @min(h.len - half, half);
        for (buf[firsts..][0..lasts], h.len - lasts..) |*b, i| b.* = h.last[i % half];
        return buf[0 .. firsts + lasts];
    }
};

/// Simulators there are in the process, and how many there have been.
var alive: std.atomic.Value(u32) = .init(0);
var created: std.atomic.Value(u32) = .init(0);

pub fn simCreated() void {
    if (!instrumented) return;
    _ = alive.fetchAdd(1, .acq_rel);
    _ = created.fetchAdd(1, .acq_rel);
}

pub fn simDestroyed() void {
    if (!instrumented) return;
    _ = alive.fetchSub(1, .acq_rel);
}

/// Tells which edges in scope ran in a run, and between which draws.
pub const Watch = struct {
    /// All the program's counters.
    live: []const u8,
    /// Sorted by function, line and column.
    edges: []const Edge,
    /// The scoped counters as consecutive ones, and their copies one after
    /// another in `prev`, whose edges `edge_of` gives.
    ranges: []Range,
    prev: []u8,
    edge_of: []u32,
    hits: []Hits,
    /// The edges that ran in this run.
    touched: std.ArrayList(u32),
    /// Another simulator was there during the run: the counters are the
    /// process's, so what ran may be its.
    mixed: bool = false,
    created: u32 = 0,

    const Range = struct { start: u32, len: u32 };

    pub fn init(gpa: Allocator, live: []const u8, edges: []const Edge) Allocator.Error!Watch {
        assert(std.sort.isSorted(Edge, edges, {}, Edge.less));
        const edge_of = try gpa.alloc(u32, edges.len);
        errdefer gpa.free(edge_of);
        for (edge_of, 0..) |*e, i| e.* = @intCast(i);
        std.mem.sortUnstable(u32, edge_of, edges, struct {
            fn less(es: []const Edge, a: u32, b: u32) bool {
                return es[a].counter < es[b].counter;
            }
        }.less);
        var ranges: std.ArrayList(Range) = .empty;
        defer ranges.deinit(gpa);
        for (edge_of) |e| {
            const c = edges[e].counter;
            assert(c < live.len);
            if (ranges.items.len > 0) {
                const r = &ranges.items[ranges.items.len - 1];
                assert(c >= r.start + r.len); // one edge per counter
                if (c == r.start + r.len) {
                    r.len += 1;
                    continue;
                }
            }
            try ranges.append(gpa, .{ .start = c, .len = 1 });
        }
        const prev = try gpa.alloc(u8, edges.len);
        errdefer gpa.free(prev);
        const hits = try gpa.alloc(Hits, edges.len);
        errdefer gpa.free(hits);
        for (hits) |*h| h.len = 0;
        var touched: std.ArrayList(u32) = try .initCapacity(gpa, edges.len);
        errdefer touched.deinit(gpa);
        return .{ .live = live, .edges = edges, .ranges = try ranges.toOwnedSlice(gpa), .prev = prev, .edge_of = edge_of, .hits = hits, .touched = touched };
    }

    pub fn deinit(w: *Watch, gpa: Allocator) void {
        gpa.free(w.ranges);
        gpa.free(w.prev);
        gpa.free(w.edge_of);
        gpa.free(w.hits);
        w.touched.deinit(gpa);
        w.* = undefined;
    }

    /// A run begins: what ran before it is not its own.
    pub fn begin(w: *Watch) void {
        @disableInstrumentation();
        w.created = created.load(.acquire);
        w.mixed = alive.load(.acquire) > 1;
        for (w.touched.items) |e| w.hits[e].len = 0;
        w.touched.clearRetainingCapacity();
        var at: usize = 0;
        for (w.ranges) |r| {
            @memcpy(w.prev[at..][0..r.len], w.live[r.start..][0..r.len]);
            at += r.len;
        }
    }

    /// `at` draws were logged before what ran since the last call. Called
    /// at each draw, before it is logged, and at the end of the run.
    pub fn sweep(w: *Watch, at: u32) void {
        @disableInstrumentation();
        // Not `std.mem.eql`: in a build with counters it goes byte by byte,
        // and this is done at every draw.
        const chunk = 32;
        const V = @Vector(chunk, u8);
        var from: usize = 0;
        for (w.ranges) |r| {
            const old = w.prev.ptr + from;
            const new = w.live.ptr + r.start;
            var i: usize = 0;
            while (i + chunk <= r.len) : (i += chunk) {
                const a: V = old[i..][0..chunk].*;
                const b: V = new[i..][0..chunk].*;
                if (@reduce(.Or, a != b)) w.compare(from + i, r.start + i, chunk, at);
            }
            if (i < r.len) w.compare(from + i, r.start + i, r.len - i, at);
            from += r.len;
        }
    }

    fn compare(w: *Watch, from: usize, start: usize, len: usize, at: u32) void {
        @disableInstrumentation();
        for (w.prev[from..][0..len], w.live[start..][0..len], w.edge_of[from..][0..len]) |*o, n, e| if (o.* != n) {
            if (w.hits[e].len == 0) w.touched.appendAssumeCapacity(e);
            w.hits[e].add(at);
            o.* = n;
        };
    }

    /// The run ended, with `at` draws logged.
    pub fn end(w: *Watch, at: u32) void {
        w.sweep(at);
        w.mixed = w.mixed or alive.load(.acquire) > 1 or created.load(.acquire) != w.created;
    }

    pub fn onDraw(ctx: *anyopaque, at: usize) void {
        @disableInstrumentation();
        const w: *Watch = @ptrCast(@alignCast(ctx));
        w.sweep(@intCast(at));
    }
};

/// Edges that ran from which one that has not is gone for.
pub const anchors_max = 3;
/// Runs of each persona an anchor's flips are taken from.
pub const parents_max = 3;
/// Times an anchor starts over, each with `parents_max` runs, because a run
/// passed it more often.
pub const raised_max = 16;
/// Flips taken from one run for one anchor.
pub const flips_max = 48;
/// Draws looked at on each side of a time an anchor ran.
const reach_max = 8;

pub const Plan = struct {
    seed: u64,
    iteration: u32,
    forced: []const decide.Forced,
};

/// Which edges ran in the campaign, and the flips toward the others.
pub const Frontier = struct {
    gpa: Allocator,
    edges: []const Edge,
    state: []State,
    /// What each edge has been given as an anchor, by persona: all of the
    /// first edge, then all of the second.
    given: []Given,
    personas: usize,
    /// Who they are, for `planHash`; empty: told by their place in the list.
    who: []const vfs.Persona = &.{},
    /// Where the search for the next flip goes on: each anchor in turn.
    cursor: u32 = 0,
    /// Runs looked at, and those left out because another simulator was
    /// there.
    looked: u32 = 0,
    mixed: u32 = 0,
    /// The plan under way: its hash in `tried`, and whose flip it is.
    under_way: ?u64 = null,
    flip_of: ?struct { edge: u32, persona_index: u8 } = null,
    /// Runs flipped for an edge, and those left out because a run may force
    /// no more keys.
    flips: u32 = 0,
    dropped: u32 = 0,
    /// The run looked at last ran an edge none before it had.
    news: bool = false,
    /// The plans run so far, by what they replay: the same one again would
    /// do the same.
    tried: std.AutoHashMapUnmanaged(u64, void) = .empty,

    const none = std.math.maxInt(u32);

    const State = struct {
        ran: bool = false,
        /// The first run that ran it: how many keys it forced.
        depth: u16 = 0,
        /// An edge that has not run: its anchors, the nearest first.
        anchors: [anchors_max]u32 = @splat(none),
        /// As an anchor: the edges it is one of.
        behind: u32 = 0,
        /// As an anchor: whether a run had a draw to flip there, and the
        /// runs made of them.
        offered: bool = false,
        flipped: u32 = 0,
    };

    /// To an anchor by one persona, whose runs only it can replay.
    const Given = struct {
        /// The runs that offered flips, or had none.
        parents: u8 = 0,
        /// The most often one of them passed it, and how many times that
        /// was more than before.
        most: u32 = 0,
        raised: u8 = 0,
        offer: ?Offer = null,
    };

    const Offer = struct {
        seed: u64,
        iteration: u32,
        /// The run's own forced keys, sorted.
        forced: []decide.Forced,
        flips: []decide.Forced,
        next: u32 = 0,
    };

    pub fn init(gpa: Allocator, edges: []const Edge, personas: usize) Allocator.Error!Frontier {
        const state = try gpa.alloc(State, edges.len);
        errdefer gpa.free(state);
        @memset(state, .{});
        const given = try gpa.alloc(Given, edges.len * personas);
        @memset(given, .{});
        return .{ .gpa = gpa, .edges = edges, .state = state, .given = given, .personas = personas };
    }

    pub fn deinit(f: *Frontier) void {
        for (f.given) |*g| f.drop(g);
        f.gpa.free(f.given);
        f.gpa.free(f.state);
        f.tried.deinit(f.gpa);
        f.* = undefined;
    }

    fn drop(f: *Frontier, g: *Given) void {
        if (g.offer) |o| {
            f.gpa.free(o.forced);
            f.gpa.free(o.flips);
        }
        g.offer = null;
    }

    fn givenOf(f: *const Frontier, edge: usize) []Given {
        return f.given[edge * f.personas ..][0..f.personas];
    }

    /// A plan's run, whichever target it is for.
    /// `persona`: `idOf`, which another campaign's list does not change.
    pub fn planHash(persona: u8, seed: u64, iteration: u32, forced: []const decide.Forced) u64 {
        var h = decide.mix(decide.mix(seed, persona), iteration);
        for (forced) |k| h = decide.mix(decide.mix(h, k.key), k.value);
        return h;
    }

    /// Another target's flip is run too: not again for an edge.
    pub fn idOf(who: []const vfs.Persona, persona_index: u8) u8 {
        return if (persona_index < who.len) @backingInt(who[persona_index]) else persona_index;
    }

    pub fn note(f: *Frontier, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced) !void {
        const h = planHash(idOf(f.who, persona_index), seed, iteration, forced);
        try f.tried.put(f.gpa, h, {});
        f.under_way = h;
    }

    /// The next flip of a run of this persona, its keys (sorted) in `buf`.
    pub fn next(f: *Frontier, persona_index: u8, buf: *[explore.forced_max]decide.Forced) !?Plan {
        const n: u32 = @intCast(f.state.len);
        var steps: u32 = 0;
        while (steps < n) {
            const i = (f.cursor + steps) % n;
            const s = &f.state[i];
            const g = &f.givenOf(i)[persona_index];
            const o = if (g.offer) |*o| o else {
                steps += 1;
                continue;
            };
            // Used up, or every edge it is an anchor of was reached
            // meanwhile.
            if (s.behind == 0 or o.next == o.flips.len) {
                f.drop(g);
                continue;
            }
            const flip = o.flips[o.next];
            o.next += 1;
            var at: usize = 0;
            while (at < o.forced.len and o.forced[at].key < flip.key) at += 1;
            @memcpy(buf[0..at], o.forced[0..at]);
            buf[at] = flip;
            @memcpy(buf[at + 1 ..][0 .. o.forced.len - at], o.forced[at..]);
            const plan: Plan = .{ .seed = o.seed, .iteration = o.iteration, .forced = buf[0 .. o.forced.len + 1] };
            const h = planHash(idOf(f.who, persona_index), plan.seed, plan.iteration, plan.forced);
            const e = try f.tried.getOrPut(f.gpa, h);
            if (e.found_existing) continue;
            s.flipped += 1;
            f.flips += 1;
            f.under_way = h;
            f.flip_of = .{ .edge = i, .persona_index = persona_index };
            f.cursor = (i + 1) % n;
            return plan;
        }
        return null;
    }

    /// What a run did, as `w` saw it: `draws` its keyed draws, `forced` the
    /// keys it ran with, sorted; `cut`: it made more draws than were
    /// logged. A run that failed offers no flips: they would fail the same
    /// way.
    pub fn observe(f: *Frontier, w: *const Watch, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, draws: []const decide.Domain, cut: bool, failed: bool) !void {
        const under_way = f.under_way;
        const flip_of = f.flip_of;
        f.under_way = null;
        f.flip_of = null;
        f.news = false;
        if (w.mixed) {
            f.mixed += 1;
            // Its flip is still to be made.
            if (under_way) |h| _ = f.tried.remove(h);
            if (flip_of) |x| {
                f.flips -= 1;
                f.state[x.edge].flipped -= 1;
                f.givenOf(x.edge)[x.persona_index].offer.?.next -= 1;
            }
            return;
        }
        f.looked += 1;
        var newly = false;
        for (w.touched.items) |e| {
            const s = &f.state[e];
            if (s.ran) continue;
            s.ran = true;
            s.depth = @intCast(forced.len);
            newly = true;
        }
        f.news = newly;
        if (newly) f.findAnchors();
        if (failed) return;
        // In the table's order, not the order they ran in, so that the
        // campaign does not depend on where the counters were placed.
        for (f.state, w.hits, 0..) |*s, *h, i| {
            if (h.len == 0 or s.behind == 0) continue;
            const g = &f.givenOf(i)[persona_index];
            // A run that passed it more often than any before is further on
            // the way to a branch that counts (a third failure in a row, a
            // later turn of a loop): its flips are taken instead.
            const further = h.len > g.most and g.most > 0 and g.raised < raised_max;
            if (!further and (g.offer != null or g.parents >= parents_max)) continue;
            var hits_buf: [2 * Hits.half]u32 = undefined;
            var hits = h.slice(&hits_buf);
            // Which draws were around the ones after the log's end is not
            // known.
            if (cut) while (hits.len > 0 and hits[hits.len - 1] >= draws.len) {
                hits = hits[0 .. hits.len - 1];
            };
            if (forced.len >= explore.forced_max or hits.len == 0) {
                f.dropped += 1;
                continue;
            }
            if (further) {
                f.drop(g);
                g.raised += 1;
                g.parents = 0;
            }
            g.most = @max(g.most, h.len);
            g.parents += 1;
            var buf: [flips_max]decide.Forced = undefined;
            const flips = flipsAround(&buf, hits, draws, forced);
            if (flips.len == 0) continue;
            s.offered = true;
            const own = try f.gpa.dupe(decide.Forced, forced);
            errdefer f.gpa.free(own);
            const copy = try f.gpa.dupe(decide.Forced, flips);
            g.offer = .{ .seed = seed, .iteration = iteration, .forced = own, .flips = copy };
        }
    }

    /// The anchors of every edge that has not run, afresh.
    fn findAnchors(f: *Frontier) void {
        for (f.state) |*s| s.behind = 0;
        var from: usize = 0;
        while (from < f.edges.len) {
            var to = from + 1;
            while (to < f.edges.len and f.edges[to].function == f.edges[from].function) to += 1;
            // The last ones that ran, the nearest first.
            var above: [anchors_max]u32 = @splat(none);
            for (from..to) |i| {
                const s = &f.state[i];
                if (s.ran) {
                    std.mem.copyBackwards(u32, above[1..], above[0 .. anchors_max - 1]);
                    above[0] = @intCast(i);
                    continue;
                }
                s.anchors = above;
                // Further right on its own line is nearer than a line above.
                if (above[0] == none or f.edges[above[0]].line != f.edges[i].line) {
                    for (i + 1..to) |j| {
                        if (f.edges[j].line != f.edges[i].line) break;
                        if (!f.state[j].ran) continue;
                        std.mem.copyBackwards(u32, s.anchors[1..], above[0 .. anchors_max - 1]);
                        s.anchors[0] = @intCast(j);
                        break;
                    }
                }
                // Nothing before it ran (a function's code inlined
                // elsewhere has no edge where it begins): what did, after it.
                if (s.anchors[0] == none) for (i + 1..to) |j| if (f.state[j].ran) {
                    s.anchors[0] = @intCast(j);
                    break;
                };
                for (s.anchors) |x| if (x != none) {
                    f.state[x].behind += 1;
                };
            }
            from = to;
        }
    }

    pub fn status(f: *const Frontier, edge: usize) Status {
        const s = &f.state[edge];
        if (s.ran) return .reached;
        if (s.anchors[0] == none) return .not_entered;
        var offered = false;
        for (s.anchors) |x| if (x != none) {
            offered = offered or f.state[x].offered;
            // A persona that never passed it does not hold it open once
            // another had its share.
            var passed = false;
            for (f.givenOf(x)) |*g| {
                if (g.offer != null) return .open;
                if (g.parents == 0) continue;
                if (g.parents < parents_max) return .open;
                passed = true;
            }
            if (!passed) return .open;
        };
        return if (offered) .not_reached else .no_decision;
    }

    /// The flips made at the anchors of an edge that has not run.
    fn flipsFor(f: *const Frontier, s: *const State) u32 {
        var n: u32 = 0;
        for (s.anchors) |x| if (x != none) {
            n += f.state[x].flipped;
        };
        return n;
    }

    pub fn fill(f: *const Frontier, r: *Report, scope: []const Scope) void {
        r.total = @intCast(f.edges.len);
        r.flips = f.flips;
        r.dropped = f.dropped;
        r.mixed = f.mixed;
        for (0..f.edges.len) |i| switch (f.status(i)) {
            .reached => r.reached += 1,
            .open => r.open += 1,
            .not_reached => r.not_reached += 1,
            .no_decision => r.no_decision += 1,
            .not_entered => r.not_entered += 1,
        };
        for ([_]Status{ .not_reached, .no_decision, .open, .not_entered, .reached }) |want| {
            for (f.edges, f.state, 0..) |*e, *s, i| {
                if (f.status(i) != want) continue;
                if (r.listed_len == Report.list_max) return;
                var t: Target = .{ .status = want, .file = scope[e.scope].file, .line = e.line, .column = e.column, .function_buf = undefined, .function_len = 0, .depth = s.depth };
                if (!s.ran) t.flips = f.flipsFor(s);
                // A long name keeps its end: the function's own.
                const name = e.name[e.name.len -| Target.function_max..];
                @memcpy(t.function_buf[0..name.len], name);
                t.function_len = @intCast(name.len);
                r.listed[r.listed_len] = t;
                r.listed_len += 1;
            }
        }
    }
};

/// Draws are looked at in three kinds, by the task that drew next after the
/// hit: its faults, its other draws, and the other tasks' draws.
const Near = enum {
    fault,
    own,
    other,

    fn of(d: *const decide.Domain, path: u64) Near {
        if (d.path != path) return .other;
        return if (d.isFault()) .fault else .own;
    }
};

/// The draws around `hits`, each with its other outcomes: those nearest
/// first, of every hit in turn; at each distance a fault of the task's own
/// and then another draw of its own (one fault has one other outcome, a
/// latency has many, and there are more of those). The other tasks' come
/// last. Keys in `forced` keep their value.
fn flipsAround(buf: *[flips_max]decide.Forced, hits: []const u32, draws: []const decide.Domain, forced: []const decide.Forced) []const decide.Forced {
    var list: std.ArrayList(decide.Forced) = .initBuffer(buf);
    if (draws.len == 0) return list.items;
    var looks: [2 * Hits.half][3]Look = undefined;
    for (hits, looks[0..hits.len]) |hit, *l| {
        const at = @min(hit, draws.len);
        l.* = @splat(.{ .at = at, .path = draws[@min(at, draws.len - 1)].path, .before = at, .after = at });
    }
    for ([_][]const Near{ &.{ .fault, .own }, &.{.other} }) |kinds| {
        for (0..2 * reach_max) |rank| for (kinds) |near| for (looks[0..hits.len]) |*l| {
            const d = l[@backingInt(near)].next(draws, near, rank % 2 == 0) orelse continue;
            if (contains(forced, d.key) or contains(list.items, d.key)) continue;
            var alternatives: [4]u64 = undefined;
            for (others(d, &alternatives)) |k| {
                list.appendBounded(.{ .key = d.key, .value = decide.valueFor(d.kind, d.outcomes, k) }) catch return list.items;
            }
        };
    }
    return list.items;
}

/// From a hit outward through the draws of one kind, on each side.
const Look = struct {
    at: usize,
    path: u64,
    before: usize,
    after: usize,

    /// Not through a whole long run: a task that did not draw near.
    const far = 64 * reach_max;

    fn next(l: *Look, draws: []const decide.Domain, near: Near, back: bool) ?*const decide.Domain {
        if (back) {
            while (l.before > l.at -| far) {
                l.before -= 1;
                if (Near.of(&draws[l.before], l.path) == near) return &draws[l.before];
            }
        } else {
            while (l.after < @min(l.at + far, draws.len)) {
                l.after += 1;
                if (Near.of(&draws[l.after - 1], l.path) == near) return &draws[l.after - 1];
            }
        }
        return null;
    }
};

/// The other outcomes to try of a draw: all of a few, else its neighbours
/// and the ends.
fn others(d: *const decide.Domain, buf: *[4]u64) []const u64 {
    if (d.kind == .raw or d.outcomes < 2) return &.{};
    var list: std.ArrayList(u64) = .initBuffer(buf);
    if (d.outcomes <= buf.len + 1) {
        for (0..@intCast(d.outcomes)) |k| if (k != d.outcome) list.appendAssumeCapacity(k);
        return list.items;
    }
    for ([_]u64{ d.outcome +| 1, d.outcome -% 1, 0, d.outcomes - 1 }) |k| {
        if (k >= d.outcomes or k == d.outcome) continue;
        if (std.mem.indexOfScalar(u64, list.items, k) == null) list.appendAssumeCapacity(k);
    }
    return list.items;
}

fn contains(keys: []const decide.Forced, key: u64) bool {
    for (keys) |k| if (k.key == key) return true;
    return false;
}

pub const Status = enum(u8) {
    reached,
    /// Not yet; flips toward it are left, or it waits for a run that has
    /// some.
    open,
    /// Every flip offered toward it was made, and none reached it. Or it ran
    /// 256 times, or a multiple of it, between two draws whenever it ran: a
    /// counter then reads as before (a loop over a page's bytes).
    not_reached,
    /// The runs that came near made no draw there that could be flipped:
    /// the branch depends on something else.
    no_decision,
    /// No edge of its function ran.
    not_entered,
};

/// The edges in `Options.edge_scope` (`TargetsReport.edges`).
/// Experimental (docs/stability.md).
pub const Report = struct {
    measured: Measured = .no_scope,
    /// Edges the compiler counted in scope; the five after it are its parts.
    total: u32 = 0,
    reached: u32 = 0,
    open: u32 = 0,
    not_reached: u32 = 0,
    no_decision: u32 = 0,
    not_entered: u32 = 0,
    /// Edges placed past the end of their file: code inlined from another.
    unplaced: u32 = 0,
    /// Runs that flipped a draw toward an edge (part of the campaign's
    /// flips), and offers left out because the run forced as many keys as a
    /// run may, or came by only after the last draw logged.
    flips: u32 = 0,
    dropped: u32 = 0,
    /// Runs not looked at: another simulator was in the process, and the
    /// counters are the process's.
    mixed: u32 = 0,
    /// The first `list_max` edges: those not reached first, the reached
    /// last.
    listed: [list_max]Target = undefined,
    listed_len: u32 = 0,
    /// Scopes no edge is in, and the first ones' files: a wrong path or
    /// name, or code that was not compiled.
    empty: u32 = 0,
    empty_listed: [empty_max][]const u8 = undefined,
    /// Functions in scope with no edge at all, so not measured: how many,
    /// and the first ones.
    functions: u32 = 0,
    functions_listed: [functions_max]Function = undefined,
    functions_len: u32 = 0,

    pub const list_max = 256;
    pub const functions_max = 32;
    pub const empty_max = 8;

    pub fn emptyList(r: *const Report) []const []const u8 {
        return r.empty_listed[0..@min(r.empty, empty_max)];
    }

    pub fn list(r: *const Report) []const Target {
        return r.listed[0..r.listed_len];
    }

    pub fn functionList(r: *const Report) []const Function {
        return r.functions_listed[0..r.functions_len];
    }

    /// How many of the listed edges at this line have this status.
    pub fn count(r: *const Report, file: []const u8, line: u32, status: Status) u32 {
        var n: u32 = 0;
        for (r.list()) |*t| n += @intFromBool(t.line == line and t.status == status and std.mem.eql(u8, t.file, file));
        return n;
    }

    pub fn write(r: *const Report, w: *Io.Writer) Io.Writer.Error!void {
        switch (r.measured) {
            .no_scope => return,
            .yes => {},
            .not_instrumented => return w.writeAll("tardis: directed: edges not measured: this build has no edge counters (docs/guide.md, \"Edges\")\n"),
            .in_use => return w.writeAll("tardis: directed: edges not measured: another simulator was in the process, whose code the counters count too\n"),
            .no_debug_info => return w.writeAll("tardis: directed: edges not measured: the program's debug info could not be read\n"),
            .ambiguous_scope => return w.writeAll("tardis: directed: edges not measured: a path in edge_scope fits several of the program's files; give more of it, or run in the directory it was built in\n"),
            .nothing_in_scope => return w.writeAll("tardis: directed: edges not measured: no edge was compiled for the files in edge_scope (are the paths the debug info's, and was their module built with fuzz = true?)\n"),
        }
        try w.print("tardis: directed: {d} of {d} edges reached, {d} open, {d} not reached by any flip, {d} no decision reaches, {d} in functions with no edge that ran ({d} runs flipped a decision for them)\n", .{ r.reached, r.total, r.open, r.not_reached, r.no_decision, r.not_entered, r.flips });
        if (r.not_reached + r.no_decision > 0) try w.writeAll("tardis: directed: (an edge that runs 256 times between two decisions, or a multiple of it, is not seen to run)\n");
        if (r.mixed > 0) try w.print("tardis: directed: {d} runs not looked at for edges: another simulator was in the process\n", .{r.mixed});
        if (r.unplaced > 0) try w.print("tardis: directed: {d} edges left out: their lines are another file's (inlined code)\n", .{r.unplaced});
        var shown: u32 = 0;
        for (r.list()) |*t| {
            if (t.status == .reached) break;
            if (shown == 16) {
                try w.print("tardis: directed: and {d} more edges\n", .{r.total - r.reached - shown});
                break;
            }
            shown += 1;
            try w.writeAll("tardis: edge ");
            try t.write(w);
            try w.writeByte('\n');
        }
        for (r.emptyList()) |file| try w.print("tardis: not measured: no edge is in the scope of {s}\n", .{file});
        for (r.functionList(), 0..) |*f, i| {
            if (i == 8) {
                try w.print("tardis: directed: and {d} more functions\n", .{r.functions - i});
                break;
            }
            if (f.line == 0) {
                try w.print("tardis: not measured: {s} has no function {s}\n", .{ f.file, f.name() });
                continue;
            }
            try w.print("tardis: not measured: {s}:{d}: {s} has no edges (never called, run only while compiling, inlined, or not counted)\n", .{ f.file, f.line, f.name() });
        }
    }
};

pub const Function = struct {
    file: []const u8,
    /// 0: the file has no function of that name.
    line: u32,
    name_buf: [Target.function_max]u8,
    name_len: u8,

    pub fn name(f: *const Function) []const u8 {
        return f.name_buf[0..f.name_len];
    }
};

/// An edge of the code under test, by its place in the source.
pub const Target = struct {
    status: Status,
    /// The scope's own path.
    file: []const u8,
    line: u32,
    column: u32,
    function_buf: [function_max]u8,
    function_len: u8,
    /// Reached: the forced decisions of the first run that reached it.
    depth: u16 = 0,
    /// Not reached: the flips made where it could be reached from.
    flips: u32 = 0,

    pub const function_max = 48;

    pub fn function(t: *const Target) []const u8 {
        return t.function_buf[0..t.function_len];
    }

    pub fn write(t: *const Target, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{s}:{d}:{d} in {s}: ", .{ t.file, t.line, t.column, t.function() });
        switch (t.status) {
            .reached => try w.print("reached with {d} forced decisions", .{t.depth}),
            .open => try w.writeAll("open"),
            .not_reached => try w.print("not reached by {d} flips", .{t.flips}),
            .no_decision => try w.writeAll("no decision reaches it"),
            .not_entered => try w.writeAll("no edge of its function ran"),
        }
    }
};

/// The edges in scope with what follows them through a campaign.
pub const Edges = struct {
    arena: std.heap.ArenaAllocator,
    scope: []const Scope,
    placed: Placed,
    watch: Watch,
    frontier: Frontier,

    /// The counters are the process's: one campaign at a time.
    var in_use: std.atomic.Value(bool) = .init(false);

    /// Null when the edges are not measured; `why` says so. `e` must not
    /// move after a run began.
    pub fn init(gpa: Allocator, scope: []const Scope, personas: usize, why: *Measured) Allocator.Error!?Edges {
        why.* = .no_scope;
        if (scope.len == 0) return null;
        why.* = .not_instrumented;
        if (!instrumented or std.debug.SelfInfo == void) return null;
        const live = section(u8, "__sancov_cntrs");
        const pcs = section(usize, "__sancov_pcs1");
        if (live.len == 0 or live.len != pcs.len) return null;
        why.* = .in_use;
        if (in_use.swap(true, .acquire)) return null;
        errdefer in_use.store(false, .release);

        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const placed = place(arena.allocator(), scope, pcs) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            why.* = if (err == error.AmbiguousScope) .ambiguous_scope else .no_debug_info;
            arena.deinit();
            in_use.store(false, .release);
            return null;
        };
        if (placed.edges.len == 0) {
            why.* = .nothing_in_scope;
            arena.deinit();
            in_use.store(false, .release);
            return null;
        }
        var watch: Watch = try .init(gpa, live, placed.edges);
        errdefer watch.deinit(gpa);
        const frontier: Frontier = try .init(gpa, placed.edges, personas);
        why.* = .yes;
        return .{ .arena = arena, .scope = scope, .placed = placed, .watch = watch, .frontier = frontier };
    }

    pub fn deinit(e: *Edges, gpa: Allocator) void {
        e.frontier.deinit();
        e.watch.deinit(gpa);
        e.arena.deinit();
        e.* = undefined;
        in_use.store(false, .release);
    }

    pub fn fill(e: *const Edges, r: *Report) void {
        r.unplaced = e.placed.unplaced;
        if (e.frontier.looked == 0 and e.frontier.mixed > 0) {
            r.measured = .in_use;
            r.mixed = e.frontier.mixed;
            return;
        }
        e.frontier.fill(r, e.scope);
        for (e.scope) |sc| {
            const any = for (e.placed.edges) |x| {
                if (std.mem.eql(u8, e.scope[x.scope].file, sc.file) and (sc.functions.len == 0 or sc.hasFunction(x.name))) break true;
            } else false;
            if (any) continue;
            if (r.empty < Report.empty_max) r.empty_listed[r.empty] = sc.file;
            r.empty += 1;
        }
        r.functions = @intCast(e.placed.uncompiled.len);
        for (e.placed.uncompiled) |u| {
            if (r.functions_len == Report.functions_max) break;
            const f = &r.functions_listed[r.functions_len];
            f.* = .{ .file = e.scope[u.scope].file, .line = u.line, .name_buf = undefined, .name_len = 0 };
            const n = @min(u.name.len, f.name_buf.len);
            @memcpy(f.name_buf[0..n], u.name[0..n]);
            f.name_len = @intCast(n);
            r.functions_len += 1;
        }
    }
};

const Placed = struct { edges: []Edge, uncompiled: []const Uncompiled, unplaced: u32 };

/// The edges at `pcs` that are in `scope`, by the program's debug info.
fn place(a: Allocator, scope: []const Scope, pcs: []const usize) !Placed {
    if (scope.len > std.math.maxInt(u16)) return error.ScopeTooLarge;
    // As `std.debug` reads it for a stack trace.
    const io = std.Options.debug_io;
    const prev = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(prev);

    // Zig 0.17's debug info gives code inlined from another file that
    // file's line numbers under the caller's file name: a line past the end
    // is not where it says.
    const sources = try a.alloc(?[:0]const u8, scope.len);
    const lines = try a.alloc(u32, scope.len);
    for (scope, sources, lines) |sc, *src, *n| {
        src.* = Io.Dir.cwd().readFileAllocOptions(io, sc.file, a, .limited(64 << 20), .of(u8), 0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        n.* = if (src.*) |s| @intCast(std.mem.count(u8, s, "\n") + 1) else std.math.maxInt(u32);
    }
    var edges: std.ArrayList(Edge) = .empty;
    var unplaced: u32 = 0;
    // Kept: it is the program's, and reading it takes a second or more.
    if (located_once == null) located_once = switch (builtin.object_format) {
        .elf => try locate(io, pcs),
        else => try locateOneByOne(io, pcs),
    };
    try placeLocated(a, io, scope, lines, located_once.?, &edges, &unplaced);
    std.mem.sort(Edge, edges.items, {}, Edge.less);
    var uncompiled: std.ArrayList(Uncompiled) = .empty;
    for (sources, 0..) |src, i| if (src) |s| try findUncompiled(a, scope, @intCast(i), s, edges.items, &uncompiled);
    return .{ .edges = edges.items, .uncompiled = uncompiled.items, .unplaced = unplaced };
}

/// Where every counted edge of the program is.
const Located = struct {
    files: []const []const u8,
    at: []const At,

    const At = struct { counter: u32, file: u32, line: u32, column: u32, function: u64, name: []const u8 };
};

/// Read by the campaign that has the counters (`Edges.in_use`).
var located_once: ?Located = null;

/// All addresses in one pass (one by one takes a millisecond each).
fn locate(io: Io, pcs: []const usize) !Located {
    // What is read is a few times the program's debug info: only the result
    // is kept.
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const tmp = arena.allocator();
    var kept: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer kept.deinit();
    const keep = kept.allocator();
    const Pc = struct { pc: u64, counter: u32 };
    var by_pc: std.ArrayList(Pc) = try .initCapacity(tmp, pcs.len);
    var slide: ?usize = null;
    for (pcs, 0..) |pc, i| {
        // LLVM leaves placeholder entries of 1 in the table (`lib/fuzzer.zig`).
        if (pc <= 1) continue;
        // The file's addresses are the program's less where it was loaded.
        if (slide == null) slide = try (try std.debug.getSelfDebugInfo()).getModuleSlide(io, pc);
        by_pc.appendAssumeCapacity(.{ .pc = pc -% slide.?, .counter = @intCast(i) });
    }
    if (by_pc.items.len == 0) return .{ .files = &.{}, .at = &.{} };
    std.mem.sortUnstable(Pc, by_pc.items, {}, struct {
        fn less(_: void, x: Pc, y: Pc) bool {
            return x.pc < y.pc;
        }
    }.less);
    const sorted = try tmp.alloc(u64, by_pc.items.len);
    for (sorted, by_pc.items) |*s, o| s.* = o.pc;
    const path = try std.process.executablePathAlloc(io, tmp);
    var coverage: std.debug.Coverage = .init;
    var info: std.debug.Info = try .load(tmp, io, .{ .root_dir = .cwd(), .sub_path = path }, &coverage, .elf, builtin.cpu.arch);
    const located = try tmp.alloc(std.debug.Coverage.SourceLocation, sorted.len);
    try info.resolveAddresses(tmp, io, sorted, located);

    // The function each address is in: a function's own entry comes before
    // those of what was inlined into it, so the last one that holds an
    // address is the innermost.
    const Named = struct { name: []const u8 = "", start: u64 = 0 };
    const names = try tmp.alloc(Named, sorted.len);
    @memset(names, .{});
    for (info.impl.elf.dwarf.?.func_list.items) |f| {
        const range = f.pc_range orelse continue;
        const from = std.sort.lowerBound(u64, sorted, range.start, struct {
            fn order(want: u64, x: u64) std.math.Order {
                return std.math.order(want, x);
            }
        }.order);
        for (sorted[from..], names[from..]) |pc, *n| {
            if (pc >= range.end) break;
            n.* = .{ .name = f.name orelse "", .start = range.start };
        }
    }
    const files = try keep.alloc([]const u8, coverage.files.count());
    for (coverage.files.keys(), files) |f, *p| {
        const dir = coverage.stringAt(coverage.directories.keys()[f.directory_index]);
        const whole = try std.fmt.allocPrint(keep, "{s}/{s}", .{ dir, coverage.stringAt(f.basename) });
        std.mem.replaceScalar(u8, whole, '\\', '/');
        p.* = whole;
    }
    var at: std.ArrayList(Located.At) = .empty;
    var last: Named = .{};
    for (by_pc.items, located, names) |o, l, n| {
        if (l.file == .invalid or l.line == 0) continue;
        // One copy of the name for a function's edges, which are together.
        if (n.start != last.start or !std.mem.eql(u8, n.name, last.name)) last = .{ .start = n.start, .name = try keep.dupe(u8, n.name) };
        try at.append(keep, .{ .counter = o.counter, .file = @backingInt(l.file), .line = l.line, .column = l.column, .function = n.start, .name = last.name });
    }
    return .{ .files = files, .at = at.items };
}

fn placeLocated(a: Allocator, io: Io, scope: []const Scope, lines: []const u32, l: Located, edges: *std.ArrayList(Edge), unplaced: *u32) !void {
    const cwd: ?[]u8 = std.process.currentPathAlloc(io, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    if (cwd) |c| std.mem.replaceScalar(u8, c, '\\', '/');
    const meant = try a.alloc(?u32, scope.len);
    for (scope, meant) |sc, *m| m.* = try fileOf(sc.file, cwd, l.files);
    for (l.at) |e| {
        const k: u16 = for (scope, meant, 0..) |sc, m, i| {
            if (m != e.file) continue;
            if (sc.functions.len == 0 or sc.hasFunction(e.name)) break @intCast(i);
        } else continue;
        if (e.line > lines[k]) {
            unplaced.* += 1;
            continue;
        }
        try edges.append(a, .{ .counter = e.counter, .scope = k, .line = e.line, .column = e.column, .function = e.function, .name = e.name });
    }
}

/// The one of `files` a scope's path names: the one under the current
/// directory, else the only one whose path ends with it (a program run
/// elsewhere than where it was built). TARDIS's own sources, whose names
/// other projects have too, are meant only when they are under it.
fn fileOf(file: []const u8, cwd: ?[]const u8, files: []const []const u8) error{AmbiguousScope}!?u32 {
    // The directory of TARDIS's sources.
    const mine = "search/edges.zig";
    const own: ?[]const u8 = for (files) |path| {
        if (std.mem.endsWith(u8, path, "/src/" ++ mine)) break path[0 .. path.len - mine.len];
    } else null;
    var found: ?u32 = null;
    var several = false;
    for (files, 0..) |path, i| {
        if (!(Scope{ .file = file }).matchesFile(path)) continue;
        if (path.len == file.len) return @intCast(i);
        if (cwd) |c| if (path.len == c.len + 1 + file.len and std.mem.startsWith(u8, path, c)) return @intCast(i);
        if (own) |o| if (std.mem.startsWith(u8, path, o) and std.mem.indexOf(u8, path[o.len..], "tests/") == null) continue;
        several = several or found != null;
        found = @intCast(i);
    }
    return if (several) error.AmbiguousScope else found;
}

/// As `std.debug` does for a stack trace (Mach-O, whose debug info is in
/// the object files).
fn locateOneByOne(io: Io, pcs: []const usize) !Located {
    const si = try std.debug.getSelfDebugInfo();
    const symbol_allocator = std.debug.getDebugInfoAllocator();
    var symbols: std.ArrayList(std.debug.Symbol) = .empty;
    defer symbols.deinit(symbol_allocator);
    var text: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer text.deinit();
    var kept: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    errdefer kept.deinit();
    const keep = kept.allocator();
    var files: std.StringArrayHashMapUnmanaged(void) = .empty;
    var at: std.ArrayList(Located.At) = .empty;
    for (pcs, 0..) |pc, i| {
        if (pc <= 1) continue;
        symbols.clearRetainingCapacity();
        _ = text.reset(.retain_capacity);
        si.getSymbols(io, symbol_allocator, text.allocator(), pc, false, &symbols) catch continue;
        if (symbols.items.len == 0) continue;
        const sym = symbols.items[0];
        const sl = sym.source_location orelse continue;
        if (sl.line == 0) continue;
        const path = try text.allocator().dupe(u8, sl.file_name);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const file = try files.getOrPut(keep, path);
        if (!file.found_existing) file.key_ptr.* = try keep.dupe(u8, path);
        const name = try keep.dupe(u8, sym.name orelse "");
        try at.append(keep, .{ .counter = @intCast(i), .file = @intCast(file.index), .line = @intCast(sl.line), .column = @intCast(sl.column), .function = std.hash.Wyhash.hash(file.index, name), .name = name });
    }
    return .{ .files = files.keys(), .at = at.items };
}

/// The functions of `source`, the file of `scope[index]`, in that scope
/// whose lines have none of `edges`.
fn findUncompiled(a: Allocator, scope: []const Scope, index: u16, source: [:0]const u8, edges: []const Edge, out: *std.ArrayList(Uncompiled)) Allocator.Error!void {
    const sc = scope[index];
    const covered = try a.alloc(bool, std.mem.count(u8, source, "\n") + 2);
    defer a.free(covered);
    @memset(covered, false);
    // Another scope may name the same file and have taken its edges.
    for (edges) |e| if (e.line < covered.len and std.mem.eql(u8, scope[e.scope].file, sc.file)) {
        covered[e.line] = true;
    };
    var tree: std.zig.Ast = try .parse(a, source, .{});
    defer tree.deinit(a);
    if (tree.errors.len > 0) return;
    var starts: std.ArrayList(u32) = try .initCapacity(a, covered.len);
    defer starts.deinit(a);
    starts.appendAssumeCapacity(0);
    for (source, 0..) |c, i| if (c == '\n') starts.appendAssumeCapacity(@intCast(i + 1));
    // A function is among the nodes after those inside it: by line instead.
    const from = out.items.len;
    const named = try a.alloc(bool, sc.functions.len);
    defer a.free(named);
    @memset(named, false);
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buf: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&buf, node) orelse continue;
        const name = tree.tokenSlice(proto.name_token orelse continue);
        if (sc.functions.len > 0 and !sc.hasFunction(name)) continue;
        for (sc.functions, named) |f, *n| n.* = n.* or std.mem.eql(u8, f, name);
        // One that returns a type runs only while compiling.
        if (proto.ast.return_type.unwrap()) |t| {
            const token = tree.firstToken(t);
            if (token == tree.lastToken(t) and std.mem.eql(u8, tree.tokenSlice(token), "type")) continue;
        }
        const first = lineAt(starts.items, tree.tokenStart(tree.firstToken(node)));
        const last = lineAt(starts.items, tree.tokenStart(tree.lastToken(node)));
        if (std.mem.indexOfScalar(bool, covered[first .. last + 1], true) != null) continue;
        try out.append(a, .{ .scope = index, .line = @intCast(first), .name = try a.dupe(u8, name) });
    }
    for (sc.functions, named) |f, n| if (!n) try out.append(a, .{ .scope = index, .line = 0, .name = f });
    std.mem.sort(Uncompiled, out.items[from..], {}, struct {
        fn less(_: void, x: Uncompiled, y: Uncompiled) bool {
            return x.line < y.line;
        }
    }.less);
}

/// The line (from 1) of the byte `at`.
fn lineAt(starts: []const u32, at: u32) u32 {
    return @intCast(std.sort.upperBound(u32, starts, at, struct {
        fn order(want: u32, x: u32) std.math.Order {
            return std.math.order(want, x);
        }
    }.order));
}

fn draw(key: u64, kind: decide.DomainKind, outcomes: u64, outcome: u64, path: u64) decide.Domain {
    return .{ .key = key, .kind = kind, .outcomes = outcomes, .outcome = outcome, .path = path };
}

test "a watch tells which edges ran, between which draws, and reads the counters only" {
    const gpa = std.testing.allocator;
    // Counters 1, 2 and 5 are in scope; the table is by line.
    const edges = [_]Edge{
        .{ .counter = 5, .line = 1, .function = 1 },
        .{ .counter = 1, .line = 2, .function = 1 },
        .{ .counter = 2, .line = 3, .function = 1 },
    };
    var live = [_]u8{ 9, 0, 200, 0, 0, 7 };
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), w.ranges.len);
    w.begin();
    live[0] += 1; // out of scope
    live[2] += 1;
    w.sweep(0);
    w.sweep(1);
    live[5] += 1;
    live[2] +%= 100; // it wraps
    w.sweep(2);
    try std.testing.expectEqualSlices(u32, &.{ 2, 0 }, w.touched.items);
    var buf: [2 * Hits.half]u32 = undefined;
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, w.hits[2].slice(&buf));
    try std.testing.expectEqualSlices(u32, &.{2}, w.hits[0].slice(&buf));
    try std.testing.expectEqual(@as(u32, 0), w.hits[1].len);
    // Many hits: the first and the last four.
    for (3..30) |at| {
        live[1] += 1;
        w.sweep(@intCast(at));
    }
    try std.testing.expectEqualSlices(u32, &.{ 3, 4, 5, 6, 26, 27, 28, 29 }, w.hits[1].slice(&buf));
    // The next run starts afresh, whoever zeroed the counters between.
    @memset(&live, 0);
    w.begin();
    w.sweep(0);
    try std.testing.expectEqual(@as(usize, 0), w.touched.items.len);
    try std.testing.expectEqual(@as(u32, 0), w.hits[1].len);
}

test "the frontier flips the draws around its anchor, deeper from what it reached, and files what it cannot reach" {
    const gpa = std.testing.allocator;
    // `f`: entry at line 1, a branch at 3, one inside it at 4. `g` never runs.
    const edges = [_]Edge{
        .{ .counter = 0, .line = 1, .function = 1, .name = "m.f" },
        .{ .counter = 1, .line = 3, .function = 1, .name = "m.f" },
        .{ .counter = 2, .line = 4, .function = 1, .name = "m.f" },
        .{ .counter = 3, .line = 9, .function = 2, .name = "m.g" },
    };
    var live: [4]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 1);
    defer f.deinit();
    var buf: [explore.forced_max]decide.Forced = undefined;
    try std.testing.expectEqual(@as(?Plan, null), try f.next(0, &buf));

    // The entry runs after draw 10 and before 11; 12 is raw; 13 is another
    // task's.
    const draws = [_]decide.Domain{ draw(10, .chance, 2, 0, 1), draw(11, .chance, 2, 1, 1), draw(12, .raw, 0, 5, 1), draw(13, .uniform, 3, 1, 2) };
    w.begin();
    live[0] += 1;
    w.sweep(1);
    try f.observe(&w, 0, 7, 0, &.{}, &draws, false, false);
    try std.testing.expectEqual(Status.reached, f.status(0));
    try std.testing.expectEqual(Status.open, f.status(1));
    try std.testing.expectEqual(Status.not_entered, f.status(3));
    // Nearest first, the drawing task's own first.
    const max = std.math.maxInt(u64);
    for ([_]decide.Forced{ .{ .key = 10, .value = max }, .{ .key = 11, .value = 0 } }) |want| {
        const p = (try f.next(0, &buf)).?;
        try std.testing.expectEqual(@as(u64, 7), p.seed);
        try std.testing.expectEqualSlices(decide.Forced, &.{want}, p.forced);
    }
    // The second reached line 3: an anchor for line 4, a draw deeper.
    w.begin();
    live[1] += 1;
    w.sweep(0);
    try f.observe(&w, 0, 7, 0, &.{.{ .key = 11, .value = 0 }}, draws[0..1], false, false);
    try std.testing.expectEqual(@as(u16, 1), f.state[1].depth);
    // Each anchor in turn: the entry's other task's draw, two outcomes, and
    // the deeper flip, the run's own forced key kept.
    var made: u32 = 2;
    var deeper: u32 = 0;
    while (try f.next(0, &buf)) |p| {
        made += 1;
        if (p.forced.len == 1) {
            try std.testing.expectEqual(@as(u64, 13), p.forced[0].key);
            continue;
        }
        deeper += 1;
        try std.testing.expectEqualSlices(decide.Forced, &.{ .{ .key = 10, .value = max }, .{ .key = 11, .value = 0 } }, p.forced);
    }
    try std.testing.expectEqual(@as(u32, 1), deeper);
    try std.testing.expectEqual(@as(u32, 5), made);
    try std.testing.expectEqual([_]u32{ 1, 0, Frontier.none }, f.state[2].anchors);
    // Two more runs come by both; then line 4 is filed.
    for (0..parents_max - 1) |i| {
        try std.testing.expectEqual(Status.open, f.status(2));
        w.begin();
        live[0] += 1;
        live[1] += 1;
        w.sweep(0);
        try f.observe(&w, 0, 100 + i, 0, &.{}, draws[0..1], false, false);
        try std.testing.expectEqual(Status.open, f.status(2));
        // The same flip for both: run once.
        try std.testing.expect(try f.next(0, &buf) != null);
        try std.testing.expectEqual(@as(?Plan, null), try f.next(0, &buf));
        made += 1;
    }
    try std.testing.expectEqual(Status.not_reached, f.status(2));

    var r: Report = .{ .measured = .yes };
    f.fill(&r, &.{.{ .file = "m.zig" }});
    try std.testing.expectEqual(@as(u32, 4), r.total);
    try std.testing.expectEqual(@as(u32, 2), r.reached);
    try std.testing.expectEqual(@as(u32, 1), r.not_reached);
    try std.testing.expectEqual(@as(u32, 1), r.not_entered);
    try std.testing.expectEqual(@as(u32, 1), r.count("m.zig", 4, .not_reached));
    try std.testing.expectEqual(made, r.flips);
    try std.testing.expectEqualStrings("m.f", r.list()[0].function());
}

test "a run that passed an anchor more often than those before it takes their place" {
    const gpa = std.testing.allocator;
    const edges = [_]Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 1);
    defer f.deinit();
    const draws = [_]decide.Domain{ draw(10, .chance, 2, 0, 1), draw(11, .chance, 2, 0, 1), draw(12, .chance, 2, 0, 1) };
    var buf: [explore.forced_max]decide.Forced = undefined;
    // Passed once, once more, and then twice: the third run is flipped.
    for ([_]u32{ 1, 1, 2 }, 0..) |times, seed| {
        w.begin();
        for (0..times) |i| {
            live[0] += 1;
            w.sweep(@intCast(i + 1));
        }
        try f.observe(&w, 0, seed, 0, &.{}, &draws, false, false);
        try std.testing.expectEqual(@as(u64, if (times == 1) 0 else 2), f.given[0].offer.?.seed);
    }
    try std.testing.expectEqual(@as(u8, 1), f.given[0].parents);
    try std.testing.expectEqual(@as(u64, 2), (try f.next(0, &buf)).?.seed);
    // Not without end.
    for (3..100) |times| {
        w.begin();
        for (0..times) |_| {
            live[0] +%= 1;
            w.sweep(0);
        }
        try f.observe(&w, 0, times, 0, &.{}, &draws, false, false);
    }
    try std.testing.expectEqual(raised_max, f.given[0].raised);
    while (try f.next(0, &buf)) |_| {}
    try std.testing.expectEqual(Status.open, f.status(1));
}

test "every persona gives an anchor its own runs, whichever comes first" {
    const gpa = std.testing.allocator;
    const edges = [_]Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 2);
    defer f.deinit();
    const draws = [_]decide.Domain{draw(10, .chance, 2, 0, 1)};
    var buf: [explore.forced_max]decide.Forced = undefined;
    for (0..parents_max + 3) |i| {
        w.begin();
        live[0] += 1;
        w.sweep(1);
        try f.observe(&w, 0, i, 0, &.{}, &draws, false, false);
        _ = try f.next(0, &buf);
        _ = try f.next(0, &buf);
    }
    // The first had its share, and the second has none to replay; it may
    // still come.
    try std.testing.expectEqual(Status.not_reached, f.status(1));
    try std.testing.expectEqual(@as(?Plan, null), try f.next(1, &buf));
    for (0..parents_max) |i| {
        try f.observe(&w, 1, 50 + i, 0, &.{}, &draws, false, false);
        try std.testing.expectEqual(Status.open, f.status(1));
        try std.testing.expectEqual(@as(u64, 50 + i), (try f.next(1, &buf)).?.seed);
        try std.testing.expectEqual(@as(?Plan, null), try f.next(1, &buf));
    }
    try std.testing.expectEqual(Status.not_reached, f.status(1));
    try std.testing.expectEqual(@as(u32, 2 * parents_max), f.flips);
    try std.testing.expectEqual(f.flips, f.flipsFor(&f.state[1]));
    // Reached after all, as by a fresh run: nothing is offered for it.
    var g: Frontier = try .init(gpa, &edges, 1);
    defer g.deinit();
    try g.observe(&w, 0, 1, 0, &.{}, &draws, false, false);
    live[1] += 1;
    w.sweep(1);
    try g.observe(&w, 0, 2, 0, &.{}, &draws, false, false);
    try std.testing.expectEqual(@as(?Plan, null), try g.next(0, &buf));
}

test "what ran after the last draw logged offers nothing, nor does a run beside another simulator's" {
    const gpa = std.testing.allocator;
    const edges = [_]Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 1);
    defer f.deinit();
    const draws = [_]decide.Domain{draw(10, .chance, 2, 0, 1)};
    w.begin();
    live[0] += 1;
    w.sweep(1);
    w.mixed = true;
    try f.observe(&w, 0, 1, 0, &.{}, &draws, false, false);
    try std.testing.expectEqual(@as(u32, 1), f.mixed);
    try std.testing.expectEqual(Status.not_entered, f.status(0));
    // One that was a flip's is made again.
    w.mixed = false;
    var g: Frontier = try .init(gpa, &edges, 1);
    defer g.deinit();
    try g.observe(&w, 0, 1, 0, &.{}, &draws, false, false);
    var again: [explore.forced_max]decide.Forced = undefined;
    for (0..3) |i| {
        try std.testing.expectEqual(@as(u64, 10), (try g.next(0, &again)).?.forced[0].key);
        try std.testing.expectEqual(@as(u32, 1), g.flips);
        w.mixed = i < 2;
        try g.observe(&w, 0, 1, 0, &.{.{ .key = 10, .value = 1 }}, &draws, false, true);
    }
    try std.testing.expectEqual(@as(?Plan, null), try g.next(0, &again));
    try f.observe(&w, 0, 1, 0, &.{}, &draws, true, false);
    try std.testing.expectEqual(Status.reached, f.status(0));
    try std.testing.expectEqual(@as(u32, 1), f.dropped);
    var buf: [explore.forced_max]decide.Forced = undefined;
    try std.testing.expectEqual(@as(?Plan, null), try f.next(0, &buf));
}

test "flips: at each distance the task's own fault, then its other draws, the other tasks' last, and no key forced before" {
    const draws = [_]decide.Domain{
        draw(1, .chance, 2, 0, 1),
        draw(2, .uniform, 2, 0, 1),
        draw(3, .chance, 2, 0, 2),
        draw(4, .uniform, 2, 0, 1),
        draw(5, .chance, 2, 0, 1),
        draw(6, .chance, 2, 0, 1),
    };
    var buf: [flips_max]decide.Forced = undefined;
    var keys: [draws.len]u64 = undefined;
    const flips = flipsAround(&buf, &.{4}, &draws, &.{.{ .key = 6, .value = 0 }});
    for (flips, keys[0..flips.len]) |x, *k| k.* = x.key;
    try std.testing.expectEqualSlices(u64, &.{ 1, 4, 5, 2, 3 }, keys[0..flips.len]);
}

test "a frontier short of memory leaves nothing behind" {
    const S = struct {
        fn run(gpa: Allocator) !void {
            const edges = [_]Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
            var live: [2]u8 = @splat(0);
            var w: Watch = try .init(gpa, &live, &edges);
            defer w.deinit(gpa);
            var f: Frontier = try .init(gpa, &edges, 2);
            defer f.deinit();
            w.begin();
            live[0] += 1;
            w.sweep(1);
            const forced = [_]decide.Forced{.{ .key = 5, .value = 0 }};
            try f.observe(&w, 0, 1, 0, &forced, &.{ draw(10, .chance, 2, 0, 1), draw(11, .chance, 2, 0, 1) }, false, false);
            var buf: [explore.forced_max]decide.Forced = undefined;
            try std.testing.expect(try f.next(0, &buf) != null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, S.run, .{});
}

test "a scope's path names the file under the current directory, or the only one it fits" {
    const files = [_][]const u8{ "/lib/tardis/src/root.zig", "/home/me/app/src/root.zig", "/home/me/app/src/store.zig" };
    try std.testing.expectEqual(@as(?u32, 1), try fileOf("src/root.zig", "/home/me/app", &files));
    try std.testing.expectEqual(@as(?u32, 2), try fileOf("src/store.zig", "/elsewhere", &files));
    try std.testing.expectEqual(@as(?u32, 2), try fileOf("/home/me/app/src/store.zig", null, &files));
    try std.testing.expectEqual(@as(?u32, null), try fileOf("src/none.zig", null, &files));
    try std.testing.expectError(error.AmbiguousScope, fileOf("src/root.zig", "/elsewhere", &files));
    try std.testing.expectEqual(@as(?u32, 1), try fileOf("app/src/root.zig", "/elsewhere", &files));
    // TARDIS's own are not taken for a project's, but its tests are theirs.
    const own = [_][]const u8{ "/lib/tardis/src/root.zig", "/lib/tardis/src/search/edges.zig", "/lib/tardis/src/sec/tests/a.zig" };
    try std.testing.expectEqual(@as(?u32, null), try fileOf("src/root.zig", "/home/me/app", &own));
    try std.testing.expectEqual(@as(?u32, 0), try fileOf("src/root.zig", "/lib/tardis", &own));
    try std.testing.expectEqual(@as(?u32, 2), try fileOf("src/sec/tests/a.zig", "/elsewhere", &own));
}

test "a branch on something other than a draw is filed as one no decision reaches; a failed run offers nothing" {
    const gpa = std.testing.allocator;
    const edges = [_]Edge{ .{ .counter = 0, .line = 1, .column = 4, .function = 1 }, .{ .counter = 1, .line = 1, .column = 9, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 1);
    defer f.deinit();
    const raw = [_]decide.Domain{ draw(1, .raw, 0, 5, 1), draw(2, .uniform, 1, 0, 1) };
    for (0..parents_max + 2) |i| {
        w.begin();
        live[1] += 1; // the one on the right: the left one's anchor
        w.sweep(1);
        // The first two runs failed.
        try f.observe(&w, 0, i, 0, &.{}, &raw, false, i < 2);
        try std.testing.expectEqual(if (i < parents_max + 1) Status.open else .no_decision, f.status(0));
    }
    var buf: [explore.forced_max]decide.Forced = undefined;
    try std.testing.expectEqual(@as(?Plan, null), try f.next(0, &buf));
}

test "a plan another target ran is not run again, and a run with all its keys forced offers none" {
    const gpa = std.testing.allocator;
    const edges = [_]Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: Watch = try .init(gpa, &live, &edges);
    defer w.deinit(gpa);
    var f: Frontier = try .init(gpa, &edges, 1);
    defer f.deinit();
    const draws = [_]decide.Domain{ draw(10, .chance, 2, 0, 1), draw(11, .chance, 2, 0, 1) };
    w.begin();
    live[0] += 1;
    w.sweep(1);
    var full: [explore.forced_max]decide.Forced = undefined;
    for (&full, 0..) |*k, i| k.* = .{ .key = 100 + i, .value = 0 };
    try f.observe(&w, 0, 7, 0, &full, &draws, false, false);
    try std.testing.expectEqual(@as(u32, 1), f.dropped);
    try f.observe(&w, 0, 7, 0, &.{}, &draws, false, false);
    try f.note(0, 7, 0, &.{.{ .key = 10, .value = std.math.maxInt(u64) }});
    var buf: [explore.forced_max]decide.Forced = undefined;
    const p = (try f.next(0, &buf)).?;
    try std.testing.expectEqual(@as(u64, 11), p.forced[0].key);
    try std.testing.expectEqual(@as(?Plan, null), try f.next(0, &buf));
}

test "a draw's other outcomes: all of a few, else its neighbours and the ends" {
    var buf: [4]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ 0, 2, 3, 4 }, others(&draw(1, .pick, 5, 1, 1), &buf));
    try std.testing.expectEqualSlices(u64, &.{ 51, 49, 0, 99 }, others(&draw(1, .uniform, 100, 50, 1), &buf));
    try std.testing.expectEqualSlices(u64, &.{ 1, 99 }, others(&draw(1, .uniform, 100, 0, 1), &buf));
    try std.testing.expectEqualSlices(u64, &.{ 98, 0 }, others(&draw(1, .uniform, 100, 99, 1), &buf));
    try std.testing.expectEqualSlices(u64, &.{}, others(&draw(1, .raw, 0, 9, 1), &buf));
}

test "a function no edge was compiled for is found in the source, whichever scope took the edges" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\fn used() void {
        \\    a();
        \\}
        \\pub fn unused(x: u8) u8 {
        \\    return x;
        \\}
        \\fn List(comptime T: type) type {
        \\    return struct {
        \\        fn push(l: @This(), t: T) void {}
        \\    };
        \\}
        \\extern fn c() void;
    ;
    const edges = [_]Edge{.{ .counter = 0, .line = 2, .function = 1 }};
    var out: std.ArrayList(Uncompiled) = .empty;
    try findUncompiled(arena.allocator(), &.{.{ .file = "a.zig" }}, 0, source, &edges, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("unused", out.items[0].name);
    try std.testing.expectEqual(@as(u32, 4), out.items[0].line);
    try std.testing.expectEqualStrings("push", out.items[1].name);
    // A name the file does not have.
    out.clearRetainingCapacity();
    try findUncompiled(arena.allocator(), &.{.{ .file = "a.zig", .functions = &.{ "used", "usde" } }}, 0, source, &edges, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(@as(u32, 0), out.items[0].line);
    try std.testing.expectEqualStrings("usde", out.items[0].name);
    // Two scopes of one file: the edge went to the first.
    out.clearRetainingCapacity();
    const twice = [_]Scope{ .{ .file = "a.zig" }, .{ .file = "a.zig", .functions = &.{"used"} } };
    try findUncompiled(arena.allocator(), &twice, 1, source, &edges, &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    out.clearRetainingCapacity();
    try findUncompiled(arena.allocator(), &.{.{ .file = "a.zig", .functions = &.{ "used", "push" } }}, 0, source, &edges, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
}

test "a scope matches its file, by repository path or path suffix, and its functions" {
    const whole: Scope = .{ .file = "src/sec/tests/example2.zig" };
    try std.testing.expect(whole.matches("src/sec/tests/example2.zig", null));
    try std.testing.expect(whole.matches("/home/ci/tardis/src/sec/tests/example2.zig", null));
    try std.testing.expect(!whole.matches("src/sec/tests/xexample2.zig", null));
    try std.testing.expect(!whole.matches("src/sec/tests/example1.zig", null));
    const narrow: Scope = .{ .file = "src/sec/tests/example2.zig", .functions = &.{ "follower", "round" } };
    try std.testing.expect(narrow.matches("src/sec/tests/example2.zig", "example2.follower"));
    try std.testing.expect(narrow.matches("src/sec/tests/example2.zig", "round"));
    try std.testing.expect(!narrow.matches("src/sec/tests/example2.zig", "example2.trusting"));
    try std.testing.expect(!narrow.matches("src/sec/tests/example2.zig", null));
}

test "without instrumentation nothing is measured, and the report says why" {
    if (instrumented) return error.SkipZigTest;
    var why: Measured = undefined;
    try std.testing.expect(try Edges.init(std.testing.allocator, &.{}, 1, &why) == null);
    try std.testing.expectEqual(Measured.no_scope, why);
    try std.testing.expect(try Edges.init(std.testing.allocator, &.{.{ .file = "a.zig" }}, 1, &why) == null);
    try std.testing.expectEqual(Measured.not_instrumented, why);
}
