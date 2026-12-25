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

/// What an operation did.
pub const Outcome = struct {
    kind: Kind,
    /// With `.fault`: the class of the first fault it met.
    class: decide.DrawClass = .fault_other,
    /// With `.failed`: the error (`@intFromError`).
    err: u16 = 0,

    pub const Kind = enum(u8) {
        /// It succeeded (a read at the end of a file included).
        ok,
        /// A fault drawn inside it was taken, whatever it then returned.
        fault,
        /// It returned an error that no fault drawn inside it gave.
        failed,
    };

    pub fn errorName(o: Outcome) []const u8 {
        return @errorName(@errorFromInt(o.err));
    }

    pub fn write(o: Outcome, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (o.kind) {
            .ok => try w.writeAll("succeeded"),
            .fault => try w.print("met a fault: {t}", .{o.class}),
            .failed => try w.print("failed with error.{s}", .{o.errorName()}),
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

/// The operations of a run.
pub const OpLog = struct {
    ops: []Op,
    len: usize = 0,
    overflowed: bool = false,

    pub fn init(buf: []Op) OpLog {
        return .{ .ops = buf };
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

pub const Key = struct { site: u16, outcome: Outcome };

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
    /// Open targets, first found first, one queue per persona.
    queues: []std.ArrayList(Key),
    heads: []usize,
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
        const queues = try gpa.alloc(std.ArrayList(Key), personas);
        errdefer gpa.free(queues);
        const heads = try gpa.alloc(usize, personas);
        @memset(queues, .empty);
        @memset(heads, 0);
        return .{ .gpa = gpa, .queues = queues, .heads = heads };
    }

    pub fn deinit(d: *Directed) void {
        for (d.table.values()) |*info| freeParent(d.gpa, info);
        d.table.deinit(d.gpa);
        for (d.queues) |*q| q.deinit(d.gpa);
        d.current.deinit(d.gpa);
        d.gpa.free(d.queues);
        d.gpa.free(d.heads);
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
        const q = &d.queues[persona_index];
        const head = &d.heads[persona_index];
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
            return .{ .seed = p.seed, .iteration = p.iteration, .forced = d.current.items };
        }
        if (head.* == q.items.len) {
            q.clearRetainingCapacity();
            head.* = 0;
        }
        d.fresh += 1;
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
                }, forced, x.key);
            }
        }
        // The flip that was tried and did not reach its target.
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

    /// `key` is reached by `parent` with `flip` forced to its other
    /// outcome, when not reached already.
    fn offer(d: *Directed, key: Key, parent: Parent, forced: []const decide.Forced, flip: u64) !void {
        const e = try d.table.getOrPut(d.gpa, key);
        if (e.found_existing) {
            const info = e.value_ptr;
            if (info.status != .open or info.parent != null) return;
        } else e.value_ptr.* = .{ .status = .open };
        if (forced.len + 1 > forced_max) {
            d.dropped += 1;
            return;
        }
        const list = try d.gpa.alloc(decide.Forced, forced.len + 1);
        errdefer d.gpa.free(list);
        var n: usize = 0;
        var placed = false;
        const value = std.math.maxInt(u64); // a chance, taken
        for (forced) |f| {
            if (f.key == flip) continue;
            if (!placed and flip < f.key) {
                list[n] = .{ .key = flip, .value = value };
                n += 1;
                placed = true;
            }
            list[n] = f;
            n += 1;
        }
        if (!placed) {
            list[n] = .{ .key = flip, .value = value };
            n += 1;
        }
        var p = parent;
        p.forced = if (n == list.len) list else try d.gpa.realloc(list, n);
        try d.queues[p.persona_index].append(d.gpa, key);
        e.value_ptr.parent = p;
    }

    /// Distinct sites among the targets.
    pub fn sites(d: *const Directed) u32 {
        var seen: std.StaticBitSet(rules.Recorder.max) = .empty;
        for (d.table.keys()) |k| {
            if (k.site < rules.Recorder.max) seen.set(k.site);
        }
        return @intCast(seen.count());
    }

    pub fn count(d: *const Directed, status: Status) u32 {
        var n: u32 = 0;
        for (d.table.values()) |info| n += @intFromBool(info.status == status);
        return n;
    }

    /// The report (`Options.targets_report`), sites named from `rec`.
    pub fn fill(d: *const Directed, r: *Report, rec: *const rules.Recorder) void {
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
    /// The targets, open first, then not reached, then reached: the first
    /// `list_max`.
    listed: [list_max]Listed = undefined,
    listed_len: u32 = 0,

    pub const list_max = 256;

    pub fn list(r: *const Report) []const Listed {
        return r.listed[0..r.listed_len];
    }

    /// Whether a target at a site of this kind and path (or any path, if
    /// null) has this status and outcome. A listed path is cut at
    /// `Listed.path_max` bytes.
    pub fn has(r: *const Report, status: Status, kind: rules.Kind, path: ?[]const u8, outcome: Outcome) bool {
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
    }
};

pub const Listed = struct {
    status: Status,
    outcome: Outcome,
    kind: rules.Kind,
    node: u8,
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
        var l: Listed = .{ .status = info.status, .outcome = key.outcome, .kind = .open, .node = 0, .peer_node = null, .port = null, .path_buf = undefined, .path_len = 0, .has_path = false, .depth = info.depth };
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
        try w.print("{t}", .{l.kind});
        if (l.path()) |p| try w.print(" \"{s}\"", .{p});
        if (l.node != 0) try w.print(" on node {d}", .{l.node});
        if (l.peer_node) |n| try w.print(" to node {d}", .{n});
        if (l.port) |n| try w.print(" port {d}", .{n});
        try w.writeAll(" ");
        try l.outcome.write(w);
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
    try std.testing.expectEqual(@as(u32, 1), d.count(.reached));
    try std.testing.expectEqual(@as(u32, 2), d.count(.open));
    const io: Key = .{ .site = 0, .outcome = .{ .kind = .fault, .class = .io_error } };
    // The first open target: the parent's seed with its key forced.
    const plan = (try d.next(0)).?;
    try std.testing.expectEqual(@as(u64, 77), plan.seed);
    try std.testing.expectEqualSlices(decide.Forced, &.{.{ .key = 10, .value = std.math.maxInt(u64) }}, plan.forced);
    // The flip reaches it: the fault is taken.
    try d.observe(0, 77, 0, plan.forced, &.{.{ .site = 0, .err = @intFromError(error.InputOutput), .from = 0, .to = 1, .path = 1 }}, &.{fault(10, .io_error, true, 1)}, false, false);
    try std.testing.expectEqual(Status.reached, d.table.get(io).?.status);
    try std.testing.expectEqual(@as(u16, 1), d.table.get(io).?.depth);
    // The short transfer's flip misses (its key drew something else):
    // tried again from each new parent, then filed.
    const short: Key = .{ .site = 0, .outcome = .{ .kind = .fault, .class = .short_io } };
    for (0..tries_max) |i| {
        const p = (try d.next(0)).?;
        try std.testing.expect(p.forced.len == 1);
        try d.observe(0, 77, 0, p.forced, &.{}, &.{}, false, false);
        if (i + 1 < tries_max) {
            try std.testing.expectEqual(Status.open, d.table.get(short).?.status);
            try std.testing.expectEqual(@as(?Plan, null), try d.next(0)); // no parent until a run offers one
            try d.observe(0, 78, 0, &.{}, &.{.{ .site = 0, .err = 0, .from = 0, .to = 1, .path = 1 }}, &.{fault(20, .short_io, false, 1)}, false, false);
        }
    }
    try std.testing.expectEqual(Status.not_reached, d.table.get(short).?.status);
    // An error no fault gave is its own outcome.
    try d.observe(0, 79, 0, &.{}, &.{.{ .site = 1, .err = @intFromError(error.FileNotFound), .from = 0, .to = 0, .path = 1 }}, &.{}, false, false);
    try std.testing.expect(d.table.contains(.{ .site = 1, .outcome = .{ .kind = .failed, .err = @intFromError(error.FileNotFound) } }));
}

test "a child keeps its parent's forced keys, sorted, with the flip among them" {
    const gpa = std.testing.allocator;
    var d = try Directed.init(gpa, 1);
    defer d.deinit();
    const parent = [_]decide.Forced{ .{ .key = 5, .value = 1 }, .{ .key = 50, .value = 2 } };
    try d.observe(0, 1, 0, &parent, &.{.{ .site = 3, .err = 0, .from = 0, .to = 1, .path = 0 }}, &.{fault(20, .io_error, false, 0)}, false, false);
    const plan = (try d.next(0)).?;
    try std.testing.expectEqualSlices(decide.Forced, &.{ .{ .key = 5, .value = 1 }, .{ .key = 20, .value = std.math.maxInt(u64) }, .{ .key = 50, .value = 2 } }, plan.forced);
}
