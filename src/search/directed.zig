//! Directed exploration (plan4.md P0 to P2 and P5, revision 197): targets
//! of the simulator's own features, each reached or still open, and runs
//! that go for the open ones.
//!
//! A **site** is an operation's kind, node and the path it names, or for
//! a network operation its peer node (a send, a receive on a stream, a
//! connect) or port (an accept, a datagram receive), as
//! `Options.record_calls` groups them (`rules.Recorder`): two calls of
//! the code that do the same to the same file are one site. A **target**
//! is a site with an outcome: it succeeded, it met a fault of some class
//! (`decide.DrawClass`: an I/O error, a short transfer, no space, a lost
//! datagram, a rule's chance), or it failed with an error no fault drew.
//!
//! Attribution needs no search: a fault is a keyed draw made inside the
//! operation, so the key that decides a target is known when the run makes
//! it. Every fault draw an operation made and did not take is an open
//! target, with that run as its parent and that key as its flip. A
//! directed run replays the parent with the key forced to its other
//! outcome, keeping every key the parent had forced: so a fault in the
//! code that handles a fault is reached too, a level deeper each time.
//! A flip that does not reach its target is tried again from another
//! parent, up to `tries_max` times, and then filed as not reached. The
//! replay is deterministic, so a flip that misses is one whose operation
//! the simulator did not log as it ended. An operation of a batch is left
//! out (`Op.cut`): its draws cannot be told from the batch's others.
//!
//! **Crash points** (P0.4, revision 200): an armed crash (`Env.crashAt`)
//! that draws when it comes could come at each file operation it counts.
//! Each is a target at the operation's site, told apart by what the crash
//! leaves (`Survival`), by how many counted operations came before it
//! there, by the crashes before it, and by the persona, whose rules say
//! what can be left. The third and later operations at a site come after
//! every other target, and in turn with fresh runs. No draw is made
//! for it: the flip forces the draws `crashAt` made, and a key that says
//! what the disk keeps, which is no draw of any other run
//! (`Decider.steer`): what survives is otherwise many draws, one per name
//! and sector, more than a run may force. A crash the body makes
//! (`crashAndReboot`, `crashNode`) has no operation; what it leaves is a
//! target of its node.
//!
//! **Edges** (P0.1, revision 202): in a build with edge counters, the
//! edges of the code `Options.edge_scope` names are targets too, with
//! flips of their own (`edges.zig`), which take turns with the others.
//!
//! **Lines** (revision 222, `Options.directed.lines`): a site is told apart
//! by the line of the code under test that made the call too (`places.zig`).
//!
//! **Pairs** (P0.3, revision 222, `Options.directed.pairs`): two faults in one run, one before the
//! other (a crash is one of them too, and the same target may come twice),
//! and a fault with an edge that ran near it. Each target alone is reached
//! once and not gone for again, so a loss that needs one that is handled
//! well and another, met for the first time in a run without the first, is
//! not found by them. Every run with a fault in it offers the others it
//! could have had with it. They come after the targets themselves, in turn
//! with fresh runs.
//!
//! **What is kept** (P5, revision 222), with a corpus directory: the runs that
//! brought something new, which the next campaign makes first. So it has
//! the tables of this one, whatever changed in the code since, and the runs
//! check again what the handling of each fault does. When the program is
//! the same, no flip is made that was made before.
//!
//! A run that failed offers nothing: its children would fail the same way.
//!
//! Only what the simulator can be seen to vary is a target: an outcome a
//! run could have had for another reason (another order of the tasks,
//! another input) is not known until some run has it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");
const rules = @import("../sim/rules.zig");
const explore = @import("explore.zig");
const edges = @import("edges.zig");
const places = @import("places.zig");
const persist = @import("persist.zig");
const vfs = @import("../model/vfs.zig");

pub const Survival = vfs.Survival;

/// What an operation did.
pub const Outcome = struct {
    kind: Kind,
    /// With `.fault`: the class of the first fault it met.
    class: decide.DrawClass = .fault_other,
    /// With `.failed`: the error (`@intFromError`).
    err: u16 = 0,
    /// With `.crash`: what of the unsynced it left, which counted operation
    /// at the site it came at since the node's last crash (from 1; 0: a
    /// crash the body made), the node's crashes before it (3: three or
    /// more), and the process that died alone (0: the node crashed).
    survival: Survival = .process,
    nth: u16 = 0,
    crashes: u8 = 0,
    process: u8 = 0,

    pub const Kind = enum(u8) {
        /// It succeeded (a read at the end of a file included).
        ok,
        /// A fault drawn inside it was taken, whatever it then returned.
        fault,
        /// It returned an error that no fault drawn inside it gave.
        failed,
        /// The node (or the process) crashed as it began.
        crash,
    };

    pub fn errorName(o: Outcome) []const u8 {
        return @errorName(@errorFromInt(o.err));
    }

    pub fn write(o: Outcome, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (o.kind) {
            .ok => try w.writeAll("succeeded"),
            .fault => try w.print("met a fault: {t}", .{o.class}),
            .failed => try w.print("failed with error.{s}", .{o.errorName()}),
            .crash => {
                if (o.nth == any_nth) try w.writeAll("crashed there") else if (o.nth > 0) try w.print("crashed as number {d} there began", .{o.nth}) else try w.writeAll("crashed by the test");
                if (o.crashes > 0) try w.print(", after {d}{s} crash{s}", .{ o.crashes, if (o.crashes == crashes_max) " or more" else "", if (o.crashes == 1) "" else "es" });
                if (o.process > 0) return w.print(": process {d} died", .{o.process});
                try w.writeAll(switch (o.survival) {
                    .process => ": a process crash",
                    .clean => ": a power loss with nothing unsynced",
                    .kept => ": a power loss that kept all",
                    .lost => ": a power loss that lost all that was unsynced",
                    .names_only => ": a power loss that kept the names and lost the unsynced data",
                    .data_only => ": a power loss that kept the data and lost the new names",
                    .part => ": a power loss that lost a part",
                });
            },
        }
    }
};

/// An operation of a run, as the simulator saw it.
pub const Op = struct {
    /// Its group in the call recorder.
    site: u16,
    /// Its error, if it returned one (`@intFromError`); 0 if it succeeded.
    err: u16,
    /// The draws it made: the domain log's entries `from` to `to` whose
    /// task path is `path` (other tasks may draw while it waits).
    from: u32,
    to: u32,
    path: u64,
    /// The domain log was full by its end: its draws are not all known.
    cut: bool = false,
    /// Where it was made from (`places.Places.note`).
    stack: u16 = 0,
};

/// A node's crashes are told apart up to this many.
const crashes_max = 3;
/// Operations at a site after this many are gone for last.
const early_max = 2;

/// In a pair, a crash at any of a site's operations.
const any_nth = std.math.maxInt(u16);

/// The sites of crashes with no operation: this and the node.
const body_sites: u16 = 0xff00;
/// An operation the call recorder could not group.
pub const no_site: u16 = 0xfeff;

/// An operation at which an armed crash could have come, or a crash.
pub const CrashPoint = struct {
    /// Its group in the call recorder, or `body_sites` and the node for a
    /// crash the body made.
    site: u16,
    node: u8,
    proc: u8 = 0,
    /// The operations the armed crash had counted before it.
    count: u32 = 0,
    /// `left_key` draws from 0 to `within - 1`; null when it was given.
    within: u32 = 0,
    left_key: ?u64 = null,
    mode: vfs.CrashMode,
    mode_key: ?u64 = null,
    /// What says what is kept (`vfs.Keep`).
    keep_key: ?u64,
    /// What a power loss here could lose; null when none can be made to
    /// come here (`Sim.logCrashPoint`), so that nobody asks.
    risk: ?vfs.Vfs.Risk = null,
    /// The crash came here, and left this.
    came: ?Survival = null,
    /// Where its operation was made from (`places.Places.note`), and how
    /// many operations had ended before it.
    stack: u16 = 0,
    after: u32 = 0,
};

/// The operations of a run.
pub const OpLog = struct {
    ops: []Op,
    len: usize = 0,
    crashes: []CrashPoint,
    crashes_len: usize = 0,
    /// The armed crash is under way: `crashed` is about the last crash
    /// point (`.logged`), or about one there was no room for.
    crashing: enum { no, logged, unlogged } = .no,
    overflowed: bool = false,
    /// Keeps where operations were made from, if that is asked for.
    places: ?*places.Places = null,

    pub fn init(buf: []Op, crashes: []CrashPoint) OpLog {
        return .{ .ops = buf, .crashes = crashes };
    }

    /// `now`: the node crashes here, and `crashed` says what it left.
    pub fn addCrash(l: *OpLog, p: CrashPoint, now: bool) void {
        if (l.crashes_len == l.crashes.len) {
            l.overflowed = true;
            if (now) l.crashing = .unlogged;
            return;
        }
        l.crashes[l.crashes_len] = p;
        l.crashes[l.crashes_len].after = @intCast(l.len);
        l.crashes_len += 1;
        if (now) l.crashing = .logged;
    }

    /// A node crashed: the armed crash `addCrash` was told of, or the
    /// body's.
    pub fn crashed(l: *OpLog, node: u8, keep_key: ?u64, risk: vfs.Vfs.Risk, report: vfs.CrashReport, mode: vfs.CrashMode) void {
        const crashing = l.crashing;
        l.crashing = .no;
        if (crashing == .unlogged) return;
        if (crashing == .logged) {
            const p = &l.crashes[l.crashes_len - 1];
            assert(p.node == node);
            p.came = report.survival(mode);
            return;
        }
        l.addCrash(.{
            .site = body_sites + node,
            .node = node,
            .mode = mode,
            .keep_key = keep_key,
            .risk = risk,
            .came = report.survival(mode),
        }, false);
    }

    pub fn points(l: *const OpLog) []const CrashPoint {
        return l.crashes[0..l.crashes_len];
    }

    pub fn add(l: *OpLog, op: Op) void {
        if (l.len == l.ops.len) {
            l.overflowed = true;
            return;
        }
        l.ops[l.len] = op;
        l.len += 1;
    }

    pub fn slice(l: *const OpLog) []const Op {
        return l.ops[0..l.len];
    }
};

pub const Status = enum(u8) {
    reached,
    /// Not reached yet; a run that could reach it is known.
    open,
    /// Every run that could have, as far as was known, was made without
    /// reaching it (at most `tries_max`), or would force too many keys.
    not_reached,
};

pub const Key = struct {
    site: u16,
    outcome: Outcome,
    /// A crash's: what one leaves differs by persona.
    persona_index: ?u8 = null,
};

/// Times an open target is flipped before it is filed as not reached.
pub const tries_max = 3;
/// Keys a directed run may force: what a failure's token and the
/// regressions file hold (`explore.forced_max`).
pub const forced_max = explore.forced_max;

/// Two targets in one run, the first before the second; or a target and an
/// edge that ran near it.
pub const PairKey = struct {
    first: Key,
    /// `after`: the fault came after the edge.
    second: union(enum) { target: Key, edge: struct { edge: u32, after: bool } },
};
/// An edge is near a fault when it ran within this many draws of it, with
/// no other chance of that same fault between them: of calls made in a
/// loop, only the one beside the edge is its own.
pub const near_draws = 8;
/// Pairs known at once; more are left out.
const pairs_max = 1 << 16;
/// Of a run's faults, those pairs with other targets are made of.
const taken_max = 32;

const Parent = struct {
    persona_index: u8,
    seed: u64,
    iteration: u32,
    /// The parent's forced keys with the flip, sorted by key.
    forced: []decide.Forced,
};

const Info = struct {
    status: Status,
    tries: u8 = 0,
    /// Where an open target is tried next; null while none is known.
    parent: ?Parent = null,
    /// The run that first reached it: 0 a fresh one, else how many forced
    /// keys it had (the depth of faults it needed, at most).
    depth: u16 = 0,

    /// As the report says it: open while a run is known that could reach it.
    fn shown(i: *const Info) Status {
        return if (i.status == .open and i.parent == null) .not_reached else i.status;
    }
};

/// What a directed run is to replay.
pub const Plan = struct {
    seed: u64,
    iteration: u32,
    forced: []const decide.Forced,
};

pub const Directed = struct {
    gpa: Allocator,
    table: std.AutoArrayHashMapUnmanaged(Key, Info) = .empty,
    /// Open targets, first found first: two queues per persona, the second
    /// of crashes at a site's later operations.
    queues: []std.ArrayList(Key),
    /// Per persona: what its last run with only those left was.
    turn: []Turn,
    heads: []usize,
    /// Sites told apart by line (`Options.directed.lines`): with them a
    /// site is a number in `sited`.
    places: ?*places.Places = null,
    sited: std.AutoArrayHashMapUnmanaged(Sited, void) = .empty,
    /// `Options.directed.pairs`; their queue per persona, and the faults
    /// and the flips of the run looked at.
    pairs: bool = false,
    /// The campaign's personas (`setPersonas`).
    who: []const vfs.Persona = &.{},
    pair_table: std.AutoArrayHashMapUnmanaged(PairKey, Info) = .empty,
    pair_queues: []std.ArrayList(PairKey),
    pair_heads: []usize,
    taken: std.ArrayList(Taken) = .empty,
    offers: std.ArrayList(Offer) = .empty,
    near: std.ArrayList(Near) = .empty,
    pair_flips: u32 = 0,
    pairs_full: bool = false,
    /// The runs that brought something new, for the next campaign; and the
    /// plans that need not be run again (`runHash`): run by an earlier
    /// campaign of this program, or by this one.
    kept: std.ArrayList(Run) = .empty,
    /// Whether it passed: one that failed is run again by the next.
    ran: std.AutoArrayHashMapUnmanaged(u64, bool) = .empty,
    /// An earlier campaign's runs, made first: those of each persona in
    /// their order.
    suite: []const Run = &.{},
    suite_all: []const Run = &.{},
    suite_heads: []usize,
    suite_runs: u32 = 0,
    /// The run under way is one of them.
    from_suite: bool = false,
    /// It, until `keep` has seen it.
    unseen: ?*const Run = null,
    /// The run looked at reached a target or found one.
    news: bool = false,
    /// The edges' flips, when edges are measured; per persona: its last
    /// run was one of them.
    frontier: ?*edges.Frontier = null,
    went_edge: []bool,
    edge_plan: [forced_max]decide.Forced = undefined,
    /// The target the run under way goes for.
    trying: ?Key = null,
    trying_pair: ?PairKey = null,
    /// Its forced keys: the run's own copy, which nothing frees while it
    /// runs.
    current: std.ArrayList(decide.Forced) = .empty,
    flips: u32 = 0,
    fresh: u32 = 0,
    /// Candidates left out: the forced keys would be too many, the run's
    /// draws or operations were more than were logged.
    dropped: u32 = 0,

    const Turn = enum { fresh, late, pair };
    const Sited = struct { group: u16, place: u16 };
    /// Something that came in the run: at which operation, and by which
    /// draw (null: a crash).
    /// `by`: the key of the draw that says where it comes; forcing another
    /// value moves it.
    const Taken = struct { key: Key, at: u32, draw: ?u32, by: ?u64 = null };
    /// Something that could have, had these been forced.
    const Offer = struct {
        key: Key,
        at: u32,
        draw: ?u32,
        flips: [3]decide.Forced,
        len: u8,
    };

    /// One of `taken` or (it did not come) of `offers`, by its draw.
    const Near = struct {
        draw: u32,
        index: u32,
        came: bool,

        fn less(_: void, a: Near, b: Near) bool {
            return a.draw < b.draw;
        }
        fn order(at: u32, x: Near) std.math.Order {
            return std.math.order(at, x.draw);
        }
    };

    /// What replays a run.
    pub const Run = struct {
        persona_index: u8,
        seed: u64,
        iteration: u32,
        forced: [forced_max]decide.Forced = undefined,
        forced_len: u8 = 0,

        pub fn of(persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced) Run {
            var r: Run = .{ .persona_index = persona_index, .seed = seed, .iteration = iteration, .forced_len = @intCast(forced.len) };
            @memcpy(r.forced[0..forced.len], forced);
            return r;
        }
        pub fn forcedSlice(r: *const Run) []const decide.Forced {
            return r.forced[0..r.forced_len];
        }
    };

    pub fn init(gpa: Allocator, personas: usize) !Directed {
        const queues = try gpa.alloc(std.ArrayList(Key), personas * 2);
        errdefer gpa.free(queues);
        const heads = try gpa.alloc(usize, personas * 2);
        errdefer gpa.free(heads);
        const turn = try gpa.alloc(Turn, personas);
        errdefer gpa.free(turn);
        const pair_queues = try gpa.alloc(std.ArrayList(PairKey), personas);
        errdefer gpa.free(pair_queues);
        const pair_heads = try gpa.alloc(usize, personas);
        errdefer gpa.free(pair_heads);
        const suite_heads = try gpa.alloc(usize, personas);
        errdefer gpa.free(suite_heads);
        const went_edge = try gpa.alloc(bool, personas);
        @memset(turn, .fresh);
        @memset(pair_queues, .empty);
        @memset(pair_heads, 0);
        @memset(suite_heads, 0);
        @memset(went_edge, false);
        @memset(queues, .empty);
        @memset(heads, 0);
        return .{ .gpa = gpa, .queues = queues, .heads = heads, .turn = turn, .pair_queues = pair_queues, .pair_heads = pair_heads, .suite_heads = suite_heads, .went_edge = went_edge };
    }

    pub fn deinit(d: *Directed) void {
        for (d.table.values()) |*info| freeParent(d.gpa, info);
        d.table.deinit(d.gpa);
        for (d.pair_table.values()) |*info| freeParent(d.gpa, info);
        d.pair_table.deinit(d.gpa);
        for (d.pair_queues) |*q| q.deinit(d.gpa);
        d.gpa.free(d.pair_queues);
        d.gpa.free(d.pair_heads);
        d.gpa.free(d.suite_heads);
        d.taken.deinit(d.gpa);
        d.offers.deinit(d.gpa);
        d.near.deinit(d.gpa);
        d.sited.deinit(d.gpa);
        d.kept.deinit(d.gpa);
        d.ran.deinit(d.gpa);
        d.gpa.free(d.suite_all);
        for (d.queues) |*q| q.deinit(d.gpa);
        d.current.deinit(d.gpa);
        d.gpa.free(d.queues);
        d.gpa.free(d.heads);
        d.gpa.free(d.turn);
        d.gpa.free(d.went_edge);
        d.* = undefined;
    }

    fn freeParent(gpa: Allocator, info: *Info) void {
        if (info.parent) |p| gpa.free(p.forced);
        info.parent = null;
    }

    /// The next open target of this persona with a parent to flip, or
    /// null: the run then starts from a fresh seed. The plan's keys stay
    /// valid until the next call.
    pub fn next(d: *Directed, persona_index: u8) !?Plan {
        d.trying = null;
        d.trying_pair = null;
        d.from_suite = false;
        if (d.nextOfSuite(persona_index)) |r| {
            d.from_suite = true;
            d.unseen = r;
            d.suite_runs += 1;
            return .{ .seed = r.seed, .iteration = r.iteration, .forced = r.forcedSlice() };
        }
        // Edges have every other run while they have flips.
        if (d.frontier) |f| if (!d.went_edge[persona_index]) {
            if (try f.next(persona_index, &d.edge_plan)) |plan| {
                d.went_edge[persona_index] = true;
                d.flips += 1;
                return .{ .seed = plan.seed, .iteration = plan.iteration, .forced = plan.forced };
            }
        };
        d.went_edge[persona_index] = false;
        if (try d.nextIn(@as(usize, persona_index) * 2)) |plan| return plan;
        // Fresh runs go on too: they find what no known run leads to.
        const turn = &d.turn[persona_index];
        if (turn.* == .fresh) if (try d.nextIn(@as(usize, persona_index) * 2 + 1)) |plan| {
            turn.* = .late;
            return plan;
        };
        if (turn.* != .pair) if (try d.nextPair(persona_index)) |plan| {
            turn.* = .pair;
            return plan;
        };
        turn.* = .fresh;
        d.fresh += 1;
        return null;
    }

    /// The next of an earlier campaign's runs of this persona.
    fn nextOfSuite(d: *Directed, persona_index: u8) ?*const Run {
        const head = &d.suite_heads[persona_index];
        while (head.* < d.suite.len) {
            const r = &d.suite[head.*];
            head.* += 1;
            if (r.persona_index == persona_index) return r;
        }
        return null;
    }

    pub fn hasSuite(d: *const Directed, persona_index: u8) bool {
        for (d.suite[d.suite_heads[persona_index]..]) |*r| if (r.persona_index == persona_index) return true;
        return false;
    }

    /// Whether every persona is through with them.
    pub fn suiteOver(d: *const Directed) bool {
        for (0..d.suite_heads.len) |pi| if (d.hasSuite(@intCast(pi))) return false;
        return true;
    }

    fn nextPair(d: *Directed, persona_index: u8) !?Plan {
        const q = &d.pair_queues[persona_index];
        const head = &d.pair_heads[persona_index];
        while (head.* < q.items.len) {
            const key = q.items[head.*];
            head.* += 1;
            const info = d.pair_table.getPtr(key) orelse continue;
            if (info.status != .open) continue;
            const p = info.parent orelse continue;
            // Another pair's flip was the same run meanwhile, and did not
            // reach this one.
            if (d.ran.contains(d.hashOf(p.persona_index, p.seed, p.iteration, p.forced))) {
                d.missed(info);
                continue;
            }
            d.trying_pair = key;
            d.pair_flips += 1;
            return try d.replay(p);
        }
        q.clearRetainingCapacity();
        head.* = 0;
        return null;
    }

    fn replay(d: *Directed, p: Parent) !Plan {
        d.flips += 1;
        d.current.clearRetainingCapacity();
        try d.current.appendSlice(d.gpa, p.forced);
        if (d.frontier) |f| try f.note(p.persona_index, p.seed, p.iteration, p.forced);
        return .{ .seed = p.seed, .iteration = p.iteration, .forced = d.current.items };
    }

    /// What a run is told by, whichever target it was made for.
    pub const runHash = edges.Frontier.planHash;

    fn hashOf(d: *const Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced) u64 {
        return runHash(edges.Frontier.idOf(d.who, persona_index), seed, iteration, forced);
    }

    /// Before the first run and `load`; `personas` outlives this. Without
    /// it a persona is told by its place, which another campaign's list may
    /// give to another.
    pub fn setPersonas(d: *Directed, personas: []const vfs.Persona) void {
        d.who = personas;
        if (d.frontier) |f| f.who = personas;
    }

    /// The site of an operation of group `group` made from `stack`.
    fn siteOf(d: *Directed, group: u16, stack: u16) !u16 {
        const p = d.places orelse return group;
        if (group >= no_site) return group;
        const e = try d.sited.getOrPut(d.gpa, .{ .group = group, .place = p.placeOf(stack) });
        if (!e.found_existing and d.sited.count() > no_site) {
            _ = d.sited.pop();
            return no_site;
        }
        return @intCast(e.index);
    }

    fn nextIn(d: *Directed, queue: usize) !?Plan {
        const q = &d.queues[queue];
        const head = &d.heads[queue];
        while (head.* < q.items.len) {
            const key = q.items[head.*];
            head.* += 1;
            const info = d.table.getPtr(key) orelse continue;
            if (info.status != .open) continue;
            const p = info.parent orelse continue;
            d.trying = key;
            return try d.replay(p);
        }
        q.clearRetainingCapacity();
        head.* = 0;
        return null;
    }

    /// What a run did: the targets it reached, and those it could have
    /// reached by one flip (none if it `failed`). `forced`: the keys it ran
    /// with, sorted. `lost`: operations were left out of `ops`.
    pub fn observe(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, ops: []const Op, draws: []const decide.Domain, lost: bool, failed: bool) !void {
        d.news = false;
        d.taken.clearRetainingCapacity();
        d.offers.clearRetainingCapacity();
        if (lost) d.dropped += 1;
        for (ops, 0..) |op, i| {
            const site = try d.siteOf(op.site, op.stack);
            if (op.cut or op.to > draws.len or site == no_site) {
                d.dropped += 1;
                continue;
            }
            const span = draws[op.from..op.to];
            var outcome: Outcome = if (op.err != 0) .{ .kind = .failed, .err = op.err } else .{ .kind = .ok };
            for (span, op.from..) |x, at| {
                if (x.path != op.path or !x.isFault() or x.outcome == 0) continue;
                outcome = .{ .kind = .fault, .class = x.class };
                try d.took(.{ .key = .{ .site = site, .outcome = outcome }, .at = @intCast(2 * i + 1), .draw = @intCast(at) });
                break;
            }
            try d.reach(.{ .site = site, .outcome = outcome }, @intCast(forced.len));
            if (failed) continue;
            // Each class of fault it could have met, once.
            var offered: std.EnumSet(decide.DrawClass) = .empty;
            // For an edge after it, the last draw is the nearest.
            var last: std.EnumMap(decide.DrawClass, u32) = .{};
            for (span, op.from..) |x, at| {
                if (x.path != op.path or !x.isFault() or x.outcome != 0) continue;
                last.put(x.class, @intCast(at));
                if (offered.contains(x.class)) continue;
                offered.insert(x.class);
                const key: Key = .{ .site = site, .outcome = .{ .kind = .fault, .class = x.class } };
                const flips = [_]decide.Forced{.{ .key = x.key, .value = std.math.maxInt(u64) }};
                try d.offer(key, .{
                    .persona_index = persona_index,
                    .seed = seed,
                    .iteration = iteration,
                    .forced = &.{},
                }, forced, &flips);
                // The fault did come in this operation, by another draw.
                if (std.meta.eql(outcome, key.outcome)) continue;
                try d.couldHave(key, @intCast(2 * i + 1), @intCast(at), &flips);
            }
            if (d.frontier == null) continue;
            var classes = last.iterator();
            while (classes.next()) |c| {
                const at = c.value.*;
                const key: Key = .{ .site = site, .outcome = .{ .kind = .fault, .class = c.key } };
                if (std.meta.eql(outcome, key.outcome)) continue;
                try d.couldHave(key, @intCast(2 * i + 1), at, &.{.{ .key = draws[at].key, .value = std.math.maxInt(u64) }});
            }
        }
    }

    /// The crashes of a run, and the points where its armed crash could
    /// have come instead. Like `observe`, before `settle`.
    pub fn observeCrashes(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, points: []const CrashPoint, failed: bool) !void {
        // Counted operations per site since its node's last crash, and
        // crashes per node.
        const nths = try d.gpa.alloc(u16, if (d.places == null) rules.Recorder.max else no_site);
        defer d.gpa.free(nths);
        @memset(nths, 0);
        var crashes: [256]u8 = @splat(0);
        const parent: Parent = .{ .persona_index = persona_index, .seed = seed, .iteration = iteration, .forced = &.{} };
        for (points) |*p| {
            const site = try d.siteOf(p.site, p.stack);
            defer if (p.came != null and p.proc == 0) {
                crashes[p.node] = @min(crashes[p.node] + 1, crashes_max);
                for (points) |*q| if (q.node == p.node) {
                    const other = d.siteOf(q.site, q.stack) catch no_site;
                    if (other < nths.len) nths[other] = 0;
                };
            };
            if (site == no_site) {
                d.dropped += 1;
                continue;
            }
            const by_body = site >= body_sites;
            if (!by_body) nths[site] +|= 1;
            var key: Key = .{ .site = site, .persona_index = persona_index, .outcome = .{
                .kind = .crash,
                .nth = if (by_body) 0 else nths[site],
                .crashes = crashes[p.node],
                .process = p.proc,
            } };
            if (p.came) |survival| {
                key.outcome.survival = survival;
                try d.reach(key, @intCast(forced.len));
                try d.took(.{ .key = anyOf(key), .at = 2 * p.after, .draw = null, .by = p.left_key });
            }
            offers: {
                if (failed) break :offers;
                // Where it comes was given, not drawn: nowhere else.
                if (p.came == null and (p.left_key == null or p.count >= p.within)) break :offers;
                var flips: [3]decide.Forced = undefined;
                var n: usize = 0;
                if (p.came == null) {
                    flips[0] = .{ .key = p.left_key.?, .value = decide.valueFor(.uniform, p.within, p.count) };
                    n = 1;
                }
                for ([_]vfs.CrashMode{ .power_loss, .process_crash }) |mode| {
                    var m = n;
                    if (mode != p.mode) {
                        const k = p.mode_key orelse continue;
                        flips[m] = .{ .key = k, .value = decide.valueFor(.boolean, 2, @intFromBool(mode == .power_loss)) };
                        m += 1;
                    } else if (p.came == null) if (p.mode_key) |k| {
                        // A parent's mode is its own draw's: said again,
                        // so that it does not rest on it.
                        flips[m] = .{ .key = k, .value = decide.valueFor(.boolean, 2, @intFromBool(mode == .power_loss)) };
                        m += 1;
                    };
                    if (mode == .process_crash) {
                        key.outcome.survival = .process;
                        if (m > 0) {
                            try d.offer(key, parent, forced, flips[0..m]);
                            try d.couldHave(anyOf(key), 2 * p.after, null, flips[0..m]);
                        }
                        continue;
                    }
                    // What a power loss could leave here, worst first.
                    var leaves_buf: [4]vfs.Vfs.Leaves = undefined;
                    for (p.risk.?.leaves(&leaves_buf)) |leaf| {
                        key.outcome.survival = leaf.survival;
                        var k = m;
                        if (leaf.keep != .drawn) {
                            flips[k] = .{ .key = p.keep_key orelse continue, .value = decide.valueFor(.uniform, vfs.keep_count, @backingInt(leaf.keep)) };
                            k += 1;
                        }
                        if (k > 0) {
                            try d.offer(key, parent, forced, flips[0..k]);
                            try d.couldHave(anyOf(key), 2 * p.after, null, flips[0..k]);
                        }
                    }
                }
            }
        }
    }

    /// A crash wherever among its site's operations it came.
    fn anyOf(key: Key) Key {
        var k = key;
        if (k.outcome.nth > 0) k.outcome.nth = any_nth;
        return k;
    }

    fn took(d: *Directed, t: Taken) !void {
        if (d.pairs) try d.taken.append(d.gpa, t);
    }

    fn couldHave(d: *Directed, key: Key, at: u32, draw: ?u32, flips: []const decide.Forced) !void {
        if (!d.pairs) return;
        const o = try d.offers.addOne(d.gpa);
        o.* = .{ .key = key, .at = at, .draw = draw, .flips = undefined, .len = @intCast(flips.len) };
        @memcpy(o.flips[0..flips.len], flips);
    }

    /// The pairs of a run, from what `observe` and `observeCrashes` found
    /// in it: after them, before `settle`. `watch`: the edges that ran.
    /// `logged`: the draws that were, if the run made more.
    pub fn observePairs(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, watch: ?*const edges.Watch, logged: ?u32) !void {
        if (!d.pairs) return;
        const depth: u16 = @intCast(forced.len);
        const parent: Parent = .{ .persona_index = persona_index, .seed = seed, .iteration = iteration, .forced = &.{} };
        const taken = d.taken.items;
        const some = taken[0..@min(taken.len, taken_max)];
        for (some, 0..) |*a, i| for (some[i + 1 ..]) |*b| {
            // Crashes are listed after the operations.
            const first, const second = if (a.at <= b.at) .{ a, b } else .{ b, a };
            try d.reachPair(.{ .first = first.key, .second = .{ .target = second.key } }, depth);
        };
        for (some, 0..) |*t, i| {
            const before = for (some[0..i]) |*x| {
                if (std.meta.eql(x.key, t.key)) break true;
            } else false;
            if (before) continue;
            for (d.offers.items) |*o| {
                if (o.at == t.at) continue;
                // It would come instead of `t`, not beside it.
                const instead = for (o.flips[0..o.len]) |f| {
                    if (f.key == t.by) break true;
                } else false;
                if (instead) continue;
                const key: PairKey = if (o.at > t.at)
                    .{ .first = t.key, .second = .{ .target = o.key } }
                else
                    .{ .first = o.key, .second = .{ .target = t.key } };
                try d.offerPair(key, parent, forced, o.flips[0..o.len]);
            }
        }
        const w = watch orelse return;
        if (w.mixed) return;
        // The faults that came and those that could have, by their draws.
        d.near.clearRetainingCapacity();
        for (taken, 0..) |*x, i| if (x.draw) |at| try d.near.append(d.gpa, .{ .draw = at, .index = @intCast(i), .came = true });
        for (d.offers.items, 0..) |*x, i| if (x.draw) |at| try d.near.append(d.gpa, .{ .draw = at, .index = @intCast(i), .came = false });
        const all = d.near.items;
        std.mem.sort(Near, all, {}, Near.less);
        for (w.hits, 0..) |*h, e| {
            var buf: [edges.Hits.most]u32 = undefined;
            for (h.slice(&buf)) |hit| {
                // After the log's end: how long after is not known.
                if (logged) |n| if (hit >= n) continue;
                // The edge ran before draw `hit`, and after the one before.
                const from = std.sort.lowerBound(Near, all, hit, Near.order);
                var to = from;
                while (to < all.len and all[to].draw < hit +| near_draws) to += 1;
                for (all[from..to], from..) |x, i| try d.nearEdge(x, all[from..i], @intCast(e), true, parent, forced);
                to = from;
                while (to > 0 and all[to - 1].draw >= hit -| near_draws) to -= 1;
                var i = from;
                while (i > to) {
                    i -= 1;
                    try d.nearEdge(all[i], all[i + 1 .. from], @intCast(e), false, parent, forced);
                }
            }
        }
    }

    fn keyOf(d: *const Directed, x: Near) Key {
        return if (x.came) d.taken.items[x.index].key else d.offers.items[x.index].key;
    }

    /// `x` is on one side of an edge that ran, with `nearer` between them.
    fn nearEdge(d: *Directed, x: Near, nearer: []const Near, edge: u32, after: bool, parent: Parent, forced: []const decide.Forced) !void {
        const key = d.keyOf(x);
        for (nearer) |y| if (std.meta.eql(d.keyOf(y), key)) return;
        const pair: PairKey = .{ .first = key, .second = .{ .edge = .{ .edge = edge, .after = after } } };
        if (x.came) return d.reachPair(pair, @intCast(forced.len));
        const o = &d.offers.items[x.index];
        try d.offerPair(pair, parent, forced, o.flips[0..o.len]);
    }

    fn reachPair(d: *Directed, key: PairKey, depth: u16) !void {
        if (d.pair_table.count() >= pairs_max and !d.pair_table.contains(key)) {
            d.pairs_full = true;
            return;
        }
        if (!try d.reachIn(&d.pair_table, key, depth)) return;
        if (d.trying_pair) |t| if (std.meta.eql(t, key)) {
            d.trying_pair = null;
        };
    }

    fn offerPair(d: *Directed, key: PairKey, parent: Parent, forced: []const decide.Forced, flips: []const decide.Forced) !void {
        if (d.pair_table.count() >= pairs_max and !d.pair_table.contains(key)) {
            d.pairs_full = true;
            return;
        }
        if (try d.offerIn(&d.pair_table, key, parent, forced, flips)) try d.pair_queues[parent.persona_index].append(d.gpa, key);
    }

    /// The run is over: the flip that was tried and did not reach its
    /// target.
    pub fn settle(d: *Directed) void {
        if (d.trying) |key| {
            d.trying = null;
            const info = d.table.getPtr(key).?;
            if (info.status == .open) d.missed(info);
        }
        if (d.trying_pair) |key| {
            d.trying_pair = null;
            const info = d.pair_table.getPtr(key).?;
            if (info.status == .open) d.missed(info);
        }
    }

    fn missed(d: *Directed, info: *Info) void {
        info.tries += 1;
        freeParent(d.gpa, info);
        if (info.tries >= tries_max) info.status = .not_reached;
    }

    /// After everything has looked at a run: whether the next campaign
    /// makes it first. One that failed is kept with the failures; one that
    /// an earlier campaign kept stays too, since once the test passes it
    /// leads where it did.
    pub fn keep(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, failed: bool) !void {
        // A fresh run's is never asked for.
        if (forced.len > 0) try d.ran.put(d.gpa, d.hashOf(persona_index, seed, iteration, forced), !failed);
        const news = if (failed) d.from_suite else d.news or if (d.frontier) |f| f.news else false;
        if (news and forced.len <= forced_max and d.kept.items.len < persist.runs_max)
            try d.kept.append(d.gpa, .of(persona_index, seed, iteration, forced));
        d.unseen = null;
    }

    /// Begins with what an earlier campaign kept. Returns the first
    /// iteration for a fresh run.
    pub fn load(d: *Directed, kept: *const persist.Directed, personas: []const vfs.Persona, program: u64, campaign_seed: u64) !u32 {
        const runs = try d.gpa.alloc(Run, kept.runs.items.len);
        errdefer d.gpa.free(runs);
        var n: usize = 0;
        for (kept.runs.items) |*r| {
            const pi = std.mem.indexOfScalar(vfs.Persona, personas, r.persona) orelse continue;
            runs[n] = .of(@intCast(pi), r.seed, r.iteration, r.forced[0..r.forced_len]);
            n += 1;
        }
        if (program != 0 and program == kept.program) for (kept.ran.items) |h| {
            try d.ran.put(d.gpa, h, true);
            if (d.frontier) |f| try f.tried.put(f.gpa, h, {});
        };
        // Its own from here on.
        d.suite_all = runs;
        d.suite = runs[0..n];
        return if (kept.campaign_seed == campaign_seed) kept.fresh else 0;
    }

    /// What the next campaign begins with. Runs of personas this one did
    /// not have stay, and those of the earlier one it did not come to.
    pub fn store(d: *const Directed, old: ?*const persist.Directed, personas: []const vfs.Persona, program: u64, campaign_seed: u64, fresh: u32) !persist.Directed {
        var k: persist.Directed = .{ .program = program, .campaign_seed = campaign_seed, .fresh = fresh };
        errdefer k.deinit(d.gpa);
        if (old) |o| for (o.runs.items) |r| {
            if (std.mem.indexOfScalar(vfs.Persona, personas, r.persona) == null) try k.runs.append(d.gpa, r);
        };
        for (d.kept.items) |*r| try k.add(d.gpa, personas, r);
        // The campaign ended, out of memory, in the middle of this one.
        if (d.unseen) |r| try k.add(d.gpa, personas, r);
        for (d.suite_heads, 0..) |head, pi| for (d.suite[head..]) |*r| {
            if (r.persona_index == pi) try k.add(d.gpa, personas, r);
        };
        // Those last made, when they are too many.
        for (d.ran.keys()[d.ran.count() -| persist.hashes_max..], d.ran.values()[d.ran.count() -| persist.hashes_max..]) |h, passed| {
            if (passed) try k.ran.append(d.gpa, h);
        }
        return k;
    }

    fn reach(d: *Directed, key: Key, depth: u16) !void {
        if (!try d.reachIn(&d.table, key, depth)) return;
        if (d.trying) |t| if (std.meta.eql(t, key)) {
            d.trying = null;
        };
    }

    /// False if it was reached before.
    fn reachIn(d: *Directed, table: anytype, key: anytype, depth: u16) !bool {
        const e = try table.getOrPut(d.gpa, key);
        if (e.found_existing) {
            if (e.value_ptr.status == .reached) return false;
            freeParent(d.gpa, e.value_ptr);
        }
        e.value_ptr.* = .{ .status = .reached, .depth = depth };
        d.news = true;
        return true;
    }

    /// `key` is reached by `parent` with `flips` forced too, when not
    /// reached already.
    fn offer(d: *Directed, key: Key, parent: Parent, forced: []const decide.Forced, flips: []const decide.Forced) !void {
        if (!try d.offerIn(&d.table, key, parent, forced, flips)) return;
        const late = key.outcome.kind == .crash and key.outcome.nth > early_max;
        try d.queues[@as(usize, parent.persona_index) * 2 + @intFromBool(late)].append(d.gpa, key);
    }

    /// True if it is open and has this parent now.
    fn offerIn(d: *Directed, table: anytype, key: anytype, parent: Parent, forced: []const decide.Forced, flips: []const decide.Forced) !bool {
        const e = try table.getOrPut(d.gpa, key);
        if (e.found_existing) {
            const info = e.value_ptr;
            if (info.status != .open or info.parent != null) return false;
        } else {
            e.value_ptr.* = .{ .status = .open };
            d.news = true;
        }
        // The parent's keys that no flip replaces, then the flips.
        var buf: [forced_max]decide.Forced = undefined;
        var list: std.ArrayList(decide.Forced) = .initBuffer(&buf);
        for (forced) |f| {
            const replaced = for (flips) |x| {
                if (x.key == f.key) break true;
            } else false;
            if (!replaced) list.appendBounded(f) catch return d.leftOut();
        }
        for (flips) |x| list.appendBounded(x) catch return d.leftOut();
        std.mem.sortUnstable(decide.Forced, list.items, {}, struct {
            fn less(_: void, a: decide.Forced, b: decide.Forced) bool {
                return a.key < b.key;
            }
        }.less);
        // It ran before, in this campaign or an earlier one, and was no
        // way there.
        if (d.ran.contains(d.hashOf(parent.persona_index, parent.seed, parent.iteration, list.items))) {
            d.missed(e.value_ptr);
            return false;
        }
        var p = parent;
        p.forced = try d.gpa.dupe(decide.Forced, list.items);
        e.value_ptr.parent = p;
        return true;
    }

    fn leftOut(d: *Directed) bool {
        d.dropped += 1;
        return false;
    }

    /// Distinct sites among the targets (a node the body crashed is one).
    pub fn sites(d: *const Directed) u32 {
        var seen: std.StaticBitSet(no_site) = .empty;
        var nodes: std.StaticBitSet(256) = .empty;
        for (d.table.keys()) |k| {
            if (k.site >= body_sites) nodes.set(k.site - body_sites) else if (k.site < no_site) seen.set(k.site);
        }
        return @intCast(seen.count() + nodes.count());
    }

    pub fn count(d: *const Directed, status: Status) u32 {
        var n: u32 = 0;
        for (d.table.values()) |info| n += @intFromBool(info.shown() == status);
        return n;
    }

    /// The report (`Options.targets_report`), sites named from `rec`.
    /// `personas`: the check's.
    pub fn fill(d: *const Directed, r: *Report, rec: *const rules.Recorder, personas: []const vfs.Persona) void {
        r.* = .{
            .reached = d.count(.reached),
            .open = d.count(.open),
            .not_reached = d.count(.not_reached),
            .sites = d.sites(),
            .flips = d.flips,
            .fresh = d.fresh,
            .dropped = d.dropped,
            .again = d.suite_runs,
        };
        const all = if (d.frontier) |f| f.edges else &.{};
        r.pairs.flips = d.pair_flips;
        r.pairs.full = d.pairs_full;
        if (d.places) |p| r.lines = .{ .asked = true, .places = @intCast(p.places.items.len - 1), .lost = p.lost, .no_room = p.no_room };
        for (d.pair_table.values()) |info| switch (info.shown()) {
            .reached => r.pairs.reached += 1,
            .open => r.pairs.open += 1,
            .not_reached => r.pairs.not_reached += 1,
        };
        pairs: for ([_]Status{ .open, .not_reached, .reached }) |want| {
            for (d.pair_table.keys(), d.pair_table.values()) |key, info| {
                if (info.shown() != want) continue;
                if (r.pairs.listed_len == Pairs.list_max) break :pairs;
                r.pairs.listed[r.pairs.listed_len] = .{
                    .first = d.listed(key.first, info, rec, personas),
                    .second = switch (key.second) {
                        .target => |k| .{ .target = d.listed(k, info, rec, personas) },
                        .edge => |x| .{ .edge = .{ .line = all[x.edge].line, .column = all[x.edge].column, .scope = all[x.edge].scope, .after = x.after } },
                    },
                };
                r.pairs.listed_len += 1;
            }
        }
        // Open and not reached first: they are what a reader looks for.
        for ([_]Status{ .open, .not_reached, .reached }) |want| {
            for (d.table.keys(), d.table.values()) |key, info| {
                if (info.shown() != want) continue;
                if (r.listed_len == Report.list_max) return;
                r.listed[r.listed_len] = d.listed(key, info, rec, personas);
                r.listed_len += 1;
            }
        }
    }

    fn listed(d: *const Directed, key: Key, info: Info, rec: *const rules.Recorder, personas: []const vfs.Persona) Listed {
        var k = key;
        var place: ?places.Place = null;
        if (d.places) |p| if (key.site < no_site) {
            const x = d.sited.keys()[key.site];
            k.site = x.group;
            if (x.place != 0) place = p.places.items[x.place];
        };
        var l: Listed = .of(k, info, rec);
        if (key.persona_index) |i| l.persona = personas[i];
        if (place) |x| {
            l.line = x.line;
            const end = x.file[x.file.len -| Listed.path_max..];
            @memcpy(l.file_buf[0..end.len], end);
            l.file_len = @intCast(end.len);
        }
        return l;
    }
};

/// What `explore = .directed` reached (`Options.targets_report`).
/// Experimental (docs/stability.md).
pub const Report = struct {
    reached: u32 = 0,
    open: u32 = 0,
    /// No run is left that could reach them, as far as is known.
    not_reached: u32 = 0,
    /// Distinct sites seen.
    sites: u32 = 0,
    /// Runs that replayed a parent with a flip, and runs from a fresh seed.
    flips: u32 = 0,
    fresh: u32 = 0,
    /// Targets left out: their run would force more than `forced_max`
    /// keys, or made more draws or operations than are logged. Operations
    /// the call recorder could not group (more than 256 sites, a path
    /// longer than 255 bytes) are not seen at all.
    dropped: u32 = 0,
    /// The edges of the code under test (`Options.edge_scope`), counted
    /// apart from the targets above.
    edges: edges.Report = .{},
    /// With `Options.directed.pairs`: two faults in one run, or a fault
    /// near an edge.
    pairs: Pairs = .{},
    /// With `Options.directed.lines`: how many lines were seen (none: the
    /// program has no debug info), and stacks left out because there were
    /// too many. A call from one of those has no line, nor has one made with
    /// less than 64 KiB of its task's stack left (`no_room`; the stacks'
    /// size is `Options.limits.fiber_stack_bytes`).
    lines: struct { asked: bool = false, places: u32 = 0, lost: u32 = 0, no_room: u32 = 0 } = .{},
    /// Runs an earlier campaign kept (`Options.corpus_dir`), made first
    /// and not counted among the iterations.
    again: u32 = 0,
    /// The targets, open first, then not reached, then reached: the first
    /// `list_max`.
    listed: [list_max]Listed = undefined,
    listed_len: u32 = 0,

    pub const list_max = 256;

    pub fn list(r: *const Report) []const Listed {
        return r.listed[0..r.listed_len];
    }

    /// Whether a target at a site of this kind and path (or any path, if
    /// null) has this status and outcome (`kind` null: a crash the body made). A listed path is cut at
    /// `Listed.path_max` bytes.
    pub fn has(r: *const Report, status: Status, kind: ?rules.Kind, path: ?[]const u8, outcome: Outcome) bool {
        for (r.list()) |*t| {
            if (t.status != status or t.kind != kind or !std.meta.eql(t.outcome, outcome)) continue;
            if (path) |p| {
                const mine = t.path() orelse continue;
                if (!std.mem.eql(u8, mine, p)) continue;
            }
            return true;
        }
        return false;
    }

    pub fn write(r: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // No operation that can fail, and no crash.
        if (r.reached + r.open + r.not_reached + r.dropped == 0) try w.writeAll("tardis: directed: nothing to aim at: no fault or crash can meet an operation of these runs, which were random\n") else try w.print("tardis: directed: {d} targets reached, {d} open, {d} flipped without being reached, at {d} sites ({d} runs flipped a decision, {d} started fresh)\n", .{ r.reached, r.open, r.not_reached, r.sites, r.flips, r.fresh });
        if (r.dropped > 0) try w.print("tardis: directed: {d} targets left out (too many forced decisions, or more draws than are logged)\n", .{r.dropped});
        var shown: u32 = 0;
        for (r.list()) |*t| {
            if (t.status == .reached) break;
            if (shown == 16) {
                try w.print("tardis: directed: and {d} more\n", .{r.open + r.not_reached - shown});
                break;
            }
            shown += 1;
            try w.print("tardis: {s}: ", .{if (t.status == .open) "open" else "not reached"});
            try t.write(w);
            try w.writeByte('\n');
        }
        if (r.again > 0) try w.print("tardis: directed: {d} runs kept from an earlier campaign were made again first\n", .{r.again});
        if (r.lines.asked and r.lines.places == 0 and r.lines.no_room == 0) try w.writeAll("tardis: directed: lines not known: no debug info for the code that makes the calls\n");
        if (r.lines.lost > 0) try w.print("tardis: directed: {d} calls came from more different stacks than are kept, and have no line\n", .{r.lines.lost});
        if (r.lines.no_room > 0) try w.print("tardis: directed: {d} calls were made with less than 64 KiB of their task's stack left, and have no line (Options.limits.fiber_stack_bytes)\n", .{r.lines.no_room});
        try r.edges.write(w);
        try r.pairs.write(w);
    }
};

/// Two targets in one run, or a target with an edge that ran near it
/// (`Options.directed.pairs`). Experimental (docs/stability.md).
pub const Pairs = struct {
    reached: u32 = 0,
    open: u32 = 0,
    not_reached: u32 = 0,
    /// Runs that flipped a decision for one.
    flips: u32 = 0,
    /// More were met than are kept: those past the first are left out.
    full: bool = false,
    /// Open first, then not reached, then reached.
    listed: [list_max]Pair = undefined,
    listed_len: u32 = 0,

    pub const list_max = 64;
    pub const Pair = struct {
        /// `status` is the pair's.
        first: Listed,
        second: union(enum) {
            target: Listed,
            /// `scope`: which of `Options.edge_scope`. `after`: the fault
            /// came after the branch, not before it.
            edge: struct { scope: u16, line: u32, column: u32, after: bool },
        },
    };

    pub fn list(p: *const Pairs) []const Pair {
        return p.listed[0..p.listed_len];
    }

    pub fn write(p: *const Pairs, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.reached + p.open + p.not_reached == 0) return;
        try w.print("tardis: directed: {d} pairs reached, {d} open, {d} flipped without being reached ({d} runs)\n", .{ p.reached, p.open, p.not_reached, p.flips });
        if (p.full) try w.print("tardis: directed: more than {d} pairs: the others are left out\n", .{pairs_max});
        var shown: u32 = 0;
        for (p.list()) |*x| {
            if (x.first.status == .reached) break;
            if (shown == 8) {
                try w.print("tardis: directed: and {d} more\n", .{p.open + p.not_reached - shown});
                break;
            }
            shown += 1;
            try w.print("tardis: {s}: ", .{if (x.first.status == .open) "open" else "not reached"});
            try x.first.write(w);
            switch (x.second) {
                .target => |*t| {
                    try w.writeAll(", then ");
                    try t.write(w);
                },
                .edge => |e| try w.print(", just {s} line {d}:{d}", .{ if (e.after) "after" else "before", e.line, e.column }),
            }
            try w.writeByte('\n');
        }
    }
};

pub const Listed = struct {
    status: Status,
    outcome: Outcome,
    /// Null: no operation, a crash the test's body made.
    kind: ?rules.Kind,
    node: u8,
    /// A crash's; null for the other outcomes, which are the same target
    /// on every persona.
    persona: ?vfs.Persona = null,
    peer_node: ?u8,
    port: ?u16,
    path_buf: [path_max]u8,
    path_len: u8,
    has_path: bool,
    /// Reached: the forced decisions of the first run to reach it (0: a
    /// fresh run).
    depth: u16,
    /// With `Options.directed.lines`: the line that made the call; 0: not
    /// known.
    line: u32 = 0,
    file_buf: [path_max]u8 = undefined,
    file_len: u8 = 0,

    pub const path_max = 96;

    fn of(key: Key, info: Info, rec: *const rules.Recorder) Listed {
        var l: Listed = .{ .status = info.status, .outcome = key.outcome, .kind = null, .node = 0, .peer_node = null, .port = null, .path_buf = undefined, .path_len = 0, .has_path = false, .depth = info.depth };
        if (key.site >= body_sites) l.node = @intCast(key.site - body_sites);
        if (key.site >= rec.len) return l;
        const g = &rec.groups[key.site];
        l.kind = g.kind;
        l.node = g.node;
        l.peer_node = g.peer_node;
        l.port = g.port;
        if (g.path()) |p| {
            const n = @min(p.len, path_max);
            @memcpy(l.path_buf[0..n], p[0..n]);
            l.path_len = @intCast(n);
            l.has_path = true;
        }
        return l;
    }

    pub fn path(l: *const Listed) ?[]const u8 {
        return if (l.has_path) l.path_buf[0..l.path_len] else null;
    }

    /// Relative to the current directory if it is under it; of a long path
    /// its end.
    pub fn file(l: *const Listed) ?[]const u8 {
        return if (l.line > 0) l.file_buf[0..l.file_len] else null;
    }

    pub fn write(l: *const Listed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (l.kind) |k| try w.print("{t}", .{k}) else try w.writeAll("the machine");
        if (l.path()) |p| try w.print(" \"{s}\"", .{p});
        if (l.node != 0) try w.print(" on node {d}", .{l.node});
        if (l.peer_node) |n| try w.print(" to node {d}", .{n});
        if (l.port) |n| try w.print(" port {d}", .{n});
        if (l.file()) |f| try w.print(" at {s}:{d}", .{ f, l.line });
        try w.writeAll(" ");
        try l.outcome.write(w);
        if (l.persona) |p| try w.print(" ({t})", .{p});
    }
};

fn fault(key: u64, class: decide.DrawClass, taken: bool, path: u64) decide.Domain {
    return .{ .key = key, .kind = .chance, .outcomes = 2, .outcome = @intFromBool(taken), .class = class, .stream = .fault, .path = path };
}

test "an untaken fault is an open target, flipped from its run; a flip that misses is tried again, then filed" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    try std.testing.expectEqual(@as(?Plan, null), try d.next(0));
    // A fresh run: the write at site 0 drew an I/O error and a short
    // transfer and took neither; another task's draw in its span is not
    // its own.
    const draws = [_]decide.Domain{ fault(10, .io_error, false, 1), fault(11, .short_io, false, 1), fault(12, .resource, false, 2) };
    try d.observe(0, 77, 0, &.{}, &.{.{ .site = 0, .err = 0, .from = 0, .to = 3, .path = 1 }}, &draws, false, false);
    d.settle();
    try std.testing.expectEqual(@as(u32, 1), d.count(.reached));
    try std.testing.expectEqual(@as(u32, 2), d.count(.open));
    const io: Key = .{ .site = 0, .outcome = .{ .kind = .fault, .class = .io_error } };
    // The first open target: the parent's seed with its key forced.
    const plan = (try d.next(0)).?;
    try std.testing.expectEqual(@as(u64, 77), plan.seed);
    try std.testing.expectEqualSlices(decide.Forced, &.{.{ .key = 10, .value = std.math.maxInt(u64) }}, plan.forced);
    // The flip reaches it: the fault is taken.
    try d.observe(0, 77, 0, plan.forced, &.{.{ .site = 0, .err = @intFromError(error.InputOutput), .from = 0, .to = 1, .path = 1 }}, &.{fault(10, .io_error, true, 1)}, false, false);
    d.settle();
    try std.testing.expectEqual(Status.reached, d.table.get(io).?.status);
    try std.testing.expectEqual(@as(u16, 1), d.table.get(io).?.depth);
    // The short transfer's flip misses (its key drew something else):
    // tried again from each new parent, then filed.
    const short: Key = .{ .site = 0, .outcome = .{ .kind = .fault, .class = .short_io } };
    for (0..tries_max) |i| {
        const p = (try d.next(0)).?;
        try std.testing.expect(p.forced.len == 1);
        try d.observe(0, 77, 0, p.forced, &.{}, &.{}, false, false);
        d.settle();
        if (i + 1 < tries_max) {
            try std.testing.expectEqual(Status.open, d.table.get(short).?.status);
            try std.testing.expectEqual(@as(?Plan, null), try d.next(0)); // no parent until a run offers one
            try d.observe(0, 78, 0, &.{}, &.{.{ .site = 0, .err = 0, .from = 0, .to = 1, .path = 1 }}, &.{fault(20, .short_io, false, 1)}, false, false);
            d.settle();
        }
    }
    try std.testing.expectEqual(Status.not_reached, d.table.get(short).?.status);
    // An error no fault gave is its own outcome.
    try d.observe(0, 79, 0, &.{}, &.{.{ .site = 1, .err = @intFromError(error.FileNotFound), .from = 0, .to = 0, .path = 1 }}, &.{}, false, false);
    d.settle();
    try std.testing.expect(d.table.contains(.{ .site = 1, .outcome = .{ .kind = .failed, .err = @intFromError(error.FileNotFound) } }));
}

test "edges have every other run, and what one kind of target ran the other does not run again" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    const list = [_]edges.Edge{ .{ .counter = 0, .line = 1, .function = 1 }, .{ .counter = 1, .line = 2, .function = 1 } };
    var live: [2]u8 = @splat(0);
    var w: edges.Watch = try .init(gpa, &live, &list);
    defer w.deinit(gpa);
    var f: edges.Frontier = try .init(gpa, &list, 1);
    defer f.deinit();
    d.frontier = &f;
    // The site's two faults, and a third draw only the edge flips.
    const other: decide.Domain = .{ .key = 12, .kind = .pick, .outcomes = 3, .stream = .schedule, .path = 1 };
    const draws = [_]decide.Domain{ fault(10, .io_error, false, 1), fault(11, .short_io, false, 1), other };
    w.begin();
    live[0] += 1;
    w.sweep(2);
    try d.observe(0, 77, 0, &.{}, &.{.{ .site = 0, .err = 0, .from = 0, .to = 2, .path = 1 }}, &draws, false, false);
    d.settle();
    try f.observe(&w, 0, 77, 0, &.{}, &draws, false, false);
    // An edge's (the nearest fault), the site's, the edge's, the site's
    // second (which the edge's first was), and fresh ones between.
    const want = [_]?u64{ 11, 10, 12, 11, 12, null, null };
    for (want) |k| {
        const plan = try d.next(0);
        try std.testing.expectEqual(k, if (plan) |p| p.forced[0].key else null);
        d.settle();
    }
    try std.testing.expectEqual(@as(u32, 3), f.flips);
    try std.testing.expectEqual(@as(u32, 5), d.flips);
}

test "crash points: operations are counted afresh after a crash, and one without a site is left out" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    const point: CrashPoint = .{ .site = 4, .node = 0, .within = 9, .left_key = 70, .mode = .power_loss, .keep_key = 80, .risk = .{} };
    var points: [6]CrashPoint = @splat(point);
    for (&points, 0..) |*p, i| p.count = @intCast(i);
    // Its first and second operations, a crash at an operation with no
    // site, then the first one again, and one past where the crash can come.
    points[2].came = .kept;
    points[2].site = no_site;
    points[3].left_key = 71;
    points[4].count = 9;
    points[5].site = 5;
    points[5].count = 8;
    points[5].risk = .{ .names = true, .data_names_lost = true };
    try d.observeCrashes(0, 1, 0, &.{}, &points, false);
    const at = struct {
        fn at(site: u16, survival: Survival, nth: u16, crashes: u8) Key {
            return .{ .site = site, .persona_index = 0, .outcome = .{ .kind = .crash, .survival = survival, .nth = nth, .crashes = crashes } };
        }
    }.at;
    const want = [_]Key{ at(4, .clean, 1, 0), at(4, .clean, 2, 0), at(4, .clean, 1, 1), at(5, .lost, 1, 1), at(5, .data_only, 1, 1), at(5, .kept, 1, 1) };
    for (want) |k| try std.testing.expectEqual(Status.open, d.table.get(k).?.status);
    try std.testing.expectEqual(want.len, d.table.count());
    try std.testing.expectEqual(@as(u32, 1), d.dropped);
    // The flip: the crash's place, where it was drawn from.
    const plan = (try d.next(0)).?;
    try std.testing.expectEqualSlices(decide.Forced, &.{.{ .key = 70, .value = 0 }}, plan.forced);
}

test "crash points: every persona takes its later ones in turn with fresh runs" {
    const gpa = std.testing.allocator;
    var points: [500]CrashPoint = undefined;
    for (&points, 0..) |*p, i| p.* = .{ .site = 0, .node = 0, .count = @intCast(i), .within = 500, .left_key = 7, .mode = .power_loss, .keep_key = 8, .risk = .{} };
    for (1..5) |personas| {
        var d = try Directed.init(gpa, personas);
        defer d.deinit();
        for (0..personas) |pi| try d.observeCrashes(@intCast(pi), 1, 0, &.{}, &points, false);
        var fresh: [4]u32 = @splat(0);
        for (0..100) |_| for (0..personas) |pi| {
            if (try d.next(@intCast(pi)) == null) fresh[pi] += 1;
            d.settle();
        };
        // The first two operations, then every other run.
        for (fresh[0..personas]) |n| try std.testing.expectEqual(@as(u32, 49), n);
    }
}

test "crash points: a crash the log had no room for is not taken for the body's" {
    var ops: [1]Op = undefined;
    var points: [1]CrashPoint = undefined;
    var l: OpLog = .init(&ops, &points);
    const p: CrashPoint = .{ .site = 0, .node = 0, .mode = .power_loss, .keep_key = null, .risk = .{} };
    l.addCrash(p, true);
    l.crashed(0, null, .{}, .{}, .power_loss);
    try std.testing.expectEqual(@as(?Survival, .clean), l.points()[0].came);
    l.addCrash(p, true);
    try std.testing.expect(l.overflowed and l.crashing == .unlogged);
    l.crashed(0, null, .{}, .{}, .power_loss);
    try std.testing.expect(l.crashing == .no);
}

test "a child keeps its parent's forced keys, sorted, with the flip among them" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    const parent = [_]decide.Forced{ .{ .key = 5, .value = 1 }, .{ .key = 50, .value = 2 } };
    try d.observe(0, 1, 0, &parent, &.{.{ .site = 3, .err = 0, .from = 0, .to = 1, .path = 0 }}, &.{fault(20, .io_error, false, 0)}, false, false);
    d.settle();
    const plan = (try d.next(0)).?;
    try std.testing.expectEqualSlices(decide.Forced, &.{ .{ .key = 5, .value = 1 }, .{ .key = 20, .value = std.math.maxInt(u64) }, .{ .key = 50, .value = 2 } }, plan.forced);
}

test "the plans kept are the last ones that passed" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    const forced = [_]decide.Forced{.{ .key = 1, .value = 1 }};
    try d.keep(0, 1, 0, &.{}, false);
    try std.testing.expectEqual(0, d.ran.count());
    for (0..persist.hashes_max + 5) |i| try d.keep(0, i, 0, &forced, false);
    try d.keep(0, 7, 1, &forced, true);
    // One that failed is not made again in this campaign, and is in the next.
    try std.testing.expect(d.ran.contains(Directed.runHash(0, 7, 1, &forced)));
    var k = try d.store(null, &.{.linux_ext4}, 1, 0, 0);
    defer k.deinit(gpa);
    try std.testing.expectEqual(persist.hashes_max - 1, k.ran.items.len);
    try std.testing.expectEqual(Directed.runHash(0, persist.hashes_max + 4, 0, &forced), k.ran.items[k.ran.items.len - 1]);
}

test "a target that no run is known for any more is not said to be open" {
    var i: Info = .{ .status = .open };
    try std.testing.expectEqual(.not_reached, i.shown());
    i.status = .reached;
    try std.testing.expectEqual(.reached, i.shown());
}

test "a fault beside an edge: on which side, the nearest of its kind, within the window and the log" {
    const gpa = std.testing.allocator;
    const list = [_]edges.Edge{.{ .counter = 0, .line = 1, .function = 1 }};
    var live: [1]u8 = @splat(0);
    var w: edges.Watch = try .init(gpa, &live, &list);
    defer w.deinit(gpa);
    // Forty calls that do the same, a chance of the same fault in each; the
    // edge runs between those of draws 19 and 20.
    var draws: [40]decide.Domain = undefined;
    var ops: [40]Op = undefined;
    for (&draws, &ops, 0..) |*x, *op, i| {
        x.* = fault(100 + i, .io_error, false, 1);
        op.* = .{ .site = 0, .err = 0, .from = @intCast(i), .to = @intCast(i + 1), .path = 1 };
    }
    w.begin();
    live[0] += 1;
    w.sweep(20);
    const key: Key = .{ .site = 0, .outcome = .{ .kind = .fault, .class = .io_error } };
    const Case = struct { taken: ?usize, logged: ?u32 = null, before: ?Status, after: ?Status };
    for ([_]Case{
        .{ .taken = null, .before = .open, .after = .open },
        // At a call further off, on either side: neither is reached.
        .{ .taken = 18, .before = .open, .after = .open },
        .{ .taken = 21, .before = .open, .after = .open },
        .{ .taken = 19, .before = .reached, .after = .open },
        .{ .taken = 20, .before = .open, .after = .reached },
        .{ .taken = null, .logged = 20, .before = null, .after = null },
        .{ .taken = null, .logged = 21, .before = .open, .after = .open },
    }) |c| {
        var d = try Directed.init(gpa, 1);
        defer d.deinit();
        d.pairs = true;
        if (c.taken) |i| draws[i].outcome = 1;
        defer if (c.taken) |i| {
            draws[i].outcome = 0;
        };
        try d.observe(0, 7, 0, &.{}, &ops, &draws, false, false);
        try d.observePairs(0, 7, 0, &.{}, &w, c.logged);
        d.settle();
        for ([_]bool{ false, true }, [_]?Status{ c.before, c.after }, [_]u64{ 119, 120 }) |after, want, flip| {
            const info = d.pair_table.get(.{ .first = key, .second = .{ .edge = .{ .edge = 0, .after = after } } });
            try std.testing.expectEqual(want, if (info) |i| i.status else null);
            if (want == .open) try std.testing.expectEqual(flip, info.?.parent.?.forced[0].key);
        }
    }
    // Further from the edge than the window: no pair.
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    d.pairs = true;
    for (&draws, 0..) |*x, i| if (i + near_draws >= 20 and i < 20 + near_draws) {
        x.* = .{ .key = 100 + i, .kind = .pick, .outcomes = 3, .stream = .schedule, .path = 1 };
    };
    try d.observe(0, 7, 0, &.{}, &ops, &draws, false, false);
    try d.observePairs(0, 7, 0, &.{}, &w, null);
    try std.testing.expectEqual(0, d.pair_table.count());
}

test "a fault beside an edge: operations of several draws, and more faults than pairs are made of" {
    const gpa = std.testing.allocator;
    const list = [_]edges.Edge{.{ .counter = 0, .line = 1, .function = 1 }};
    var live: [1]u8 = @splat(0);
    var w: edges.Watch = try .init(gpa, &live, &list);
    defer w.deinit(gpa);
    var f: edges.Frontier = try .init(gpa, &list, 1);
    defer f.deinit();
    var draws: [40]decide.Domain = undefined;
    for (&draws, 0..) |*x, i| x.* = fault(100 + i, .io_error, false, 1);
    w.begin();
    live[0] += 1;
    w.sweep(20);
    const at = struct {
        fn at(d: *const Directed, site: u16, after: bool) ?Info {
            return d.pair_table.get(.{ .first = .{ .site = site, .outcome = .{ .kind = .fault, .class = .io_error } }, .second = .{ .edge = .{ .edge = 0, .after = after } } });
        }
    }.at;
    // One operation of twenty draws on each side: before the edge its last
    // is the nearest, after it its first.
    const two = [_]Op{ .{ .site = 0, .err = 0, .from = 0, .to = 20, .path = 1 }, .{ .site = 0, .err = 0, .from = 20, .to = 40, .path = 1 } };
    {
        var d = try Directed.init(gpa, 1);
        defer d.deinit();
        d.pairs = true;
        d.frontier = &f;
        try d.observe(0, 7, 0, &.{}, &two, &draws, false, false);
        try d.observePairs(0, 7, 0, &.{}, &w, null);
        try std.testing.expectEqual(119, at(&d, 0, false).?.parent.?.forced[0].key);
        try std.testing.expectEqual(120, at(&d, 0, true).?.parent.?.forced[0].key);
    }
    // Its second draw came: the operation had the fault, whatever its first.
    {
        draws[21].outcome = 1;
        defer draws[21].outcome = 0;
        var d = try Directed.init(gpa, 1);
        defer d.deinit();
        d.pairs = true;
        d.frontier = &f;
        try d.observe(0, 7, 0, &.{}, &two, &draws, false, false);
        try d.observePairs(0, 7, 0, &.{}, &w, null);
        try std.testing.expectEqual(Status.reached, at(&d, 0, true).?.status);
    }
    // Many faults before the one beside the edge.
    var ops: [taken_max + 2]Op = undefined;
    var many: [taken_max + 2]decide.Domain = undefined;
    for (&ops, &many, 0..) |*op, *x, i| {
        op.* = .{ .site = if (i == ops.len - 1) 1 else 0, .err = 0, .from = @intCast(i), .to = @intCast(i + 1), .path = 1 };
        x.* = fault(100 + i, .io_error, true, 1);
    }
    w.begin();
    live[0] += 1;
    w.sweep(many.len);
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    d.pairs = true;
    d.frontier = &f;
    try d.observe(0, 7, 0, &.{}, &ops, &many, false, false);
    try d.observePairs(0, 7, 0, &.{}, &w, null);
    try std.testing.expectEqual(Status.reached, at(&d, 1, false).?.status);
}
