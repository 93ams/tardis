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
                if (o.nth > 0) try w.print("crashed as number {d} there began", .{o.nth}) else try w.writeAll("crashed by the test");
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
};

/// A node's crashes are told apart up to this many.
const crashes_max = 3;
/// Operations at a site after this many are gone for last.
const early_max = 2;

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
    /// Flipped `tries_max` times without reaching it.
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
    /// Per persona: its last run with only those left was one of them, not
    /// a fresh one.
    went_late: []bool,
    heads: []usize,
    /// The edges' flips, when edges are measured; per persona: its last
    /// run was one of them.
    frontier: ?*edges.Frontier = null,
    went_edge: []bool,
    edge_plan: [forced_max]decide.Forced = undefined,
    /// The target the run under way goes for.
    trying: ?Key = null,
    /// Its forced keys: the run's own copy, which nothing frees while it
    /// runs.
    current: std.ArrayList(decide.Forced) = .empty,
    flips: u32 = 0,
    fresh: u32 = 0,
    /// Candidates left out: the forced keys would be too many, the run's
    /// draws or operations were more than were logged.
    dropped: u32 = 0,

    pub fn init(gpa: Allocator, personas: usize) !Directed {
        const queues = try gpa.alloc(std.ArrayList(Key), personas * 2);
        errdefer gpa.free(queues);
        const heads = try gpa.alloc(usize, personas * 2);
        errdefer gpa.free(heads);
        const went_late = try gpa.alloc(bool, personas);
        errdefer gpa.free(went_late);
        const went_edge = try gpa.alloc(bool, personas);
        @memset(went_late, false);
        @memset(went_edge, false);
        @memset(queues, .empty);
        @memset(heads, 0);
        return .{ .gpa = gpa, .queues = queues, .heads = heads, .went_late = went_late, .went_edge = went_edge };
    }

    pub fn deinit(d: *Directed) void {
        for (d.table.values()) |*info| freeParent(d.gpa, info);
        d.table.deinit(d.gpa);
        for (d.queues) |*q| q.deinit(d.gpa);
        d.current.deinit(d.gpa);
        d.gpa.free(d.queues);
        d.gpa.free(d.heads);
        d.gpa.free(d.went_late);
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
        if (!d.went_late[persona_index]) if (try d.nextIn(@as(usize, persona_index) * 2 + 1)) |plan| {
            d.went_late[persona_index] = true;
            return plan;
        };
        d.went_late[persona_index] = false;
        d.fresh += 1;
        return null;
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
            d.flips += 1;
            d.current.clearRetainingCapacity();
            try d.current.appendSlice(d.gpa, p.forced);
            if (d.frontier) |f| try f.note(p.persona_index, p.seed, p.iteration, p.forced);
            return .{ .seed = p.seed, .iteration = p.iteration, .forced = d.current.items };
        }
        q.clearRetainingCapacity();
        head.* = 0;
        return null;
    }

    /// What a run did: the targets it reached, and those it could have
    /// reached by one flip (none if it `failed`). `forced`: the keys it ran
    /// with, sorted. `lost`: operations were left out of `ops`.
    pub fn observe(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, ops: []const Op, draws: []const decide.Domain, lost: bool, failed: bool) !void {
        if (lost) d.dropped += 1;
        for (ops) |op| {
            if (op.cut or op.to > draws.len) {
                d.dropped += 1;
                continue;
            }
            const span = draws[op.from..op.to];
            var outcome: Outcome = if (op.err != 0) .{ .kind = .failed, .err = op.err } else .{ .kind = .ok };
            for (span) |x| {
                if (x.path != op.path or !x.isFault() or x.outcome == 0) continue;
                outcome = .{ .kind = .fault, .class = x.class };
                break;
            }
            try d.reach(.{ .site = op.site, .outcome = outcome }, @intCast(forced.len));
            if (failed) continue;
            // Each class of fault it could have met, once.
            var offered: std.EnumSet(decide.DrawClass) = .empty;
            for (span) |x| {
                if (x.path != op.path or !x.isFault() or x.outcome != 0) continue;
                if (offered.contains(x.class)) continue;
                offered.insert(x.class);
                try d.offer(.{ .site = op.site, .outcome = .{ .kind = .fault, .class = x.class } }, .{
                    .persona_index = persona_index,
                    .seed = seed,
                    .iteration = iteration,
                    .forced = &.{},
                }, forced, &.{.{ .key = x.key, .value = std.math.maxInt(u64) }});
            }
        }
    }

    /// The crashes of a run, and the points where its armed crash could
    /// have come instead. Like `observe`, before `settle`.
    pub fn observeCrashes(d: *Directed, persona_index: u8, seed: u64, iteration: u32, forced: []const decide.Forced, points: []const CrashPoint, failed: bool) !void {
        // Counted operations per site since its node's last crash, and
        // crashes per node.
        var nths: [rules.Recorder.max]u16 = @splat(0);
        var crashes: [256]u8 = @splat(0);
        const parent: Parent = .{ .persona_index = persona_index, .seed = seed, .iteration = iteration, .forced = &.{} };
        for (points) |*p| {
            defer if (p.came != null and p.proc == 0) {
                crashes[p.node] = @min(crashes[p.node] + 1, crashes_max);
                for (points) |*q| if (q.node == p.node and q.site < nths.len) {
                    nths[q.site] = 0;
                };
            };
            if (p.site == no_site) {
                d.dropped += 1;
                continue;
            }
            const by_body = p.site >= body_sites;
            if (!by_body) nths[p.site] +|= 1;
            var key: Key = .{ .site = p.site, .persona_index = persona_index, .outcome = .{
                .kind = .crash,
                .nth = if (by_body) 0 else nths[p.site],
                .crashes = crashes[p.node],
                .process = p.proc,
            } };
            if (p.came) |survival| {
                key.outcome.survival = survival;
                try d.reach(key, @intCast(forced.len));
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
                        if (m > 0) try d.offer(key, parent, forced, flips[0..m]);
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
                        if (k > 0) try d.offer(key, parent, forced, flips[0..k]);
                    }
                }
            }
        }
    }

    /// The run is over: the flip that was tried and did not reach its
    /// target.
    pub fn settle(d: *Directed) void {
        if (d.trying) |key| {
            d.trying = null;
            const info = d.table.getPtr(key).?;
            if (info.status == .open) {
                info.tries += 1;
                freeParent(d.gpa, info);
                if (info.tries >= tries_max) info.status = .not_reached;
            }
        }
    }

    fn reach(d: *Directed, key: Key, depth: u16) !void {
        const e = try d.table.getOrPut(d.gpa, key);
        if (e.found_existing) {
            if (e.value_ptr.status == .reached) return;
            freeParent(d.gpa, e.value_ptr);
        }
        e.value_ptr.* = .{ .status = .reached, .depth = depth };
        if (d.trying) |t| if (std.meta.eql(t, key)) {
            d.trying = null;
        };
    }

    /// `key` is reached by `parent` with `flips` forced too, when not
    /// reached already.
    fn offer(d: *Directed, key: Key, parent: Parent, forced: []const decide.Forced, flips: []const decide.Forced) !void {
        const e = try d.table.getOrPut(d.gpa, key);
        if (e.found_existing) {
            const info = e.value_ptr;
            if (info.status != .open or info.parent != null) return;
        } else e.value_ptr.* = .{ .status = .open };
        // The parent's keys that no flip replaces, then the flips.
        var buf: [forced_max]decide.Forced = undefined;
        var list: std.ArrayList(decide.Forced) = .initBuffer(&buf);
        for (forced) |f| {
            const replaced = for (flips) |x| {
                if (x.key == f.key) break true;
            } else false;
            if (!replaced) list.appendBounded(f) catch return d.tooMany();
        }
        for (flips) |x| list.appendBounded(x) catch return d.tooMany();
        std.mem.sortUnstable(decide.Forced, list.items, {}, struct {
            fn less(_: void, a: decide.Forced, b: decide.Forced) bool {
                return a.key < b.key;
            }
        }.less);
        var p = parent;
        p.forced = try d.gpa.dupe(decide.Forced, list.items);
        errdefer d.gpa.free(p.forced);
        const late = key.outcome.kind == .crash and key.outcome.nth > early_max;
        try d.queues[@as(usize, p.persona_index) * 2 + @intFromBool(late)].append(d.gpa, key);
        e.value_ptr.parent = p;
    }

    fn tooMany(d: *Directed) void {
        d.dropped += 1;
    }

    /// Distinct sites among the targets (a node the body crashed is one).
    pub fn sites(d: *const Directed) u32 {
        var seen: std.StaticBitSet(rules.Recorder.max) = .empty;
        var nodes: std.StaticBitSet(256) = .empty;
        for (d.table.keys()) |k| {
            if (k.site >= body_sites) nodes.set(k.site - body_sites) else if (k.site < rules.Recorder.max) seen.set(k.site);
        }
        return @intCast(seen.count() + nodes.count());
    }

    pub fn count(d: *const Directed, status: Status) u32 {
        var n: u32 = 0;
        for (d.table.values()) |info| n += @intFromBool(info.status == status);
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
        };
        // Open and not reached first: they are what a reader looks for.
        for ([_]Status{ .open, .not_reached, .reached }) |want| {
            for (d.table.keys(), d.table.values()) |key, info| {
                if (info.status != want) continue;
                if (r.listed_len == Report.list_max) return;
                r.listed[r.listed_len] = .of(key, info, rec);
                if (key.persona_index) |i| r.listed[r.listed_len].persona = personas[i];
                r.listed_len += 1;
            }
        }
    }
};

/// What `explore = .directed` reached (`Options.targets_report`).
/// Experimental (docs/stability.md).
pub const Report = struct {
    reached: u32 = 0,
    open: u32 = 0,
    /// Flipped `tries_max` times without reaching them.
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
        try w.print("tardis: directed: {d} targets reached, {d} open, {d} flipped without being reached, at {d} sites ({d} runs flipped a decision, {d} started fresh)\n", .{ r.reached, r.open, r.not_reached, r.sites, r.flips, r.fresh });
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
        try r.edges.write(w);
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

    pub fn write(l: *const Listed, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (l.kind) |k| try w.print("{t}", .{k}) else try w.writeAll("the machine");
        if (l.path()) |p| try w.print(" \"{s}\"", .{p});
        if (l.node != 0) try w.print(" on node {d}", .{l.node});
        if (l.peer_node) |n| try w.print(" to node {d}", .{n});
        if (l.port) |n| try w.print(" port {d}", .{n});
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
