//! What told a failing run from the nearest one that passes (plan5.md item
//! 5, revision 209). Experimental (docs/stability.md).
//!
//! A shrunk failure keeps the few decisions it needs. `check` runs it again
//! without each of them (`root.zig`, `explainFailure`), and this file says
//! what came of it: what each decision is, and, beside each other, the
//! failing run and the passing one that goes the same way for longest. The
//! two are the same up to one decision, which is what told them apart.

const std = @import("std");
const decide = @import("../sim/decide.zig");
const trace = @import("../sim/trace.zig");
const fault = @import("../sim/fault.zig");

/// The most kept decisions looked at: the last ones made.
pub const decisions_max = 32;

pub const Decision = struct {
    key: u64,
    /// What it decides.
    class: decide.DrawClass = .fault_other,
    /// With class `swarm`: the faults it turned on for the run.
    swarm: ?fault.FaultClass = null,
    time_ns: u64,
    task: u16,
    node: u16,
    /// Events of the failing run before it.
    events_before: u64,
    /// What the run does without it.
    without: Without = .not_tried,
    /// What its task did next in the failing run.
    next: ?trace.Event = null,

    /// `other`: it fails, in another way.
    pub const Without = enum { not_tried, passes, fails, other };
};

pub const Explanation = struct {
    /// In the order the failing run makes them.
    decisions: [decisions_max]Decision = undefined,
    len: u8 = 0,
    /// Kept decisions before those, not looked at.
    earlier: usize = 0,
    /// The one that tells the failing run from the nearest passing one:
    /// the last whose absence makes the run pass, of those that are not an
    /// input or a drawn setting if there is one. Null: none does.
    told_apart: ?u8 = null,

    pub fn slice(e: *const Explanation) []const Decision {
        return e.decisions[0..e.len];
    }

    pub fn decision(e: *const Explanation) ?*const Decision {
        return &e.decisions[e.told_apart orelse return null];
    }
};

/// Where a run's kept decisions were made (`Sim.marks`).
pub const Marks = struct {
    /// The kept keys, ascending.
    keep: []const u64,
    /// The last ones made, as a ring.
    ring: [decisions_max]Decision = undefined,
    made: usize = 0,

    pub fn add(m: *Marks, d: Decision) void {
        if (std.sort.binarySearch(u64, m.keep, d.key, order) == null) return;
        m.ring[m.made % decisions_max] = d;
        m.made += 1;
    }

    fn order(a: u64, b: u64) std.math.Order {
        return std.math.order(a, b);
    }

    pub fn into(m: *const Marks, e: *Explanation) void {
        const n = @min(m.made, decisions_max);
        e.* = .{ .len = @intCast(n), .earlier = m.made - n };
        for (e.decisions[0..n], m.made - n..) |*d, i| d.* = m.ring[i % decisions_max];
    }
};

/// Whether a decision says little by itself: an input's value, or a setting
/// of the whole run.
pub fn setting(class: decide.DrawClass) bool {
    return switch (class) {
        .input, .swarm, .clock_drift, .random => true,
        else => false,
    };
}

/// What it means that a decision of `class` was not the benign one.
pub fn phrase(class: decide.DrawClass) []const u8 {
    return switch (class) {
        .preemption => "the task is stopped here and another runs",
        .task_order => "which task runs next",
        .stale_load => "a load reads an older value than the last one stored",
        .store_before => "a store is overtaken by another thread's, made before it",
        .spurious_exchange => "a weak compare and swap fails though the value was the expected one",
        .store_held => "a store is not yet seen by other threads",
        .async_inline => "how an async call is run",
        .io_error => "an operation fails",
        .short_io => "a transfer is cut short",
        .resource => "a resource runs out",
        .spurious_wakeup => "a wait ends without a wake",
        .net_reset => "a connection is reset",
        .datagram_loss => "a datagram is lost",
        .datagram_duplicate => "a datagram arrives twice",
        .datagram_corrupt => "a datagram arrives changed",
        .blackhole => "a peer hears nothing of a crash",
        .out_of_memory => "an allocation fails",
        .rule => "a rule of the test acts",
        .crash_survival => "what a crash leaves of what was not synced",
        .latency => "how long something takes",
        .clock_drift => "how far a clock drifts",
        .swarm => "this run may have faults of a class",
        .input => "an input of the test (env.fuzz)",
        .random => "random bytes",
        .security => "a fault of the security layer",
        .fault_other => "a fault, or what chaos does next",
        .disk_damage => "the disk does wrong and says nothing",
        .service => "a service of the test's fails",
    };
}

const rows_max = 10;
const column = 62;

/// Prints what the failure needs and, when a passing run was found, the two
/// from where they part. `passing` shares `failing`'s events up to the
/// decision `e.told_apart`.
pub fn print(e: *const Explanation, failing: *const trace.Trace, passing: ?*const trace.Trace, err: anyerror) void {
    var buf: [16 * 1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    write(e, &w, failing, passing, err) catch {}; // what fits
    std.debug.print("{s}", .{w.buffered()});
}

pub fn write(e: *const Explanation, w: *std.Io.Writer, failing: *const trace.Trace, passing: ?*const trace.Trace, err: anyerror) !void {
    if (e.len == 0) {
        try w.print("tardis: it needs nothing to go wrong: it fails with every decision benign\n", .{});
        return;
    }
    try w.print("tardis: what the failure needs (virtual time, task, decision; * told it from the nearest run that passes):\n", .{});
    if (e.earlier > 0) try w.print("    ({d} earlier decisions, not looked at)\n", .{e.earlier});
    for (e.slice(), 0..) |*d, i| {
        try w.print("  {s} {d}.{d:0>9}s  t{d: <3} {s}", .{ if (e.told_apart != null and e.told_apart.? == i) "*" else " ", d.time_ns / std.time.ns_per_s, d.time_ns % std.time.ns_per_s, d.task, phrase(d.class) });
        if (d.swarm) |c| try w.print(": {s}", .{@tagName(c)});
        if (d.next) |*n| try w.print("; then {s} {s}", .{ @tagName(n.kind), n.label[0..n.label_len] });
        switch (d.without) {
            .passes => {},
            .not_tried => try w.print(" (not tried without it: the time was up)", .{}),
            .fails => try w.print(" (it fails without it too)", .{}),
            .other => try w.print(" (without it, it fails in another way)", .{}),
        }
        try w.print("\n", .{});
    }
    const p = passing orelse return;
    const from = e.decision().?.events_before;
    try w.print("tardis: the two runs, the same for {d} events:\n", .{from});
    var buf: [2][160]u8 = undefined;
    try w.print("  {s: <62} | {s}\n", .{ "this run", "without *" });
    var a = from;
    var b = from;
    for (0..rows_max) |_| {
        const x = nextShown(failing, &a);
        const y = nextShown(p, &b);
        if (x == null and y == null) break;
        try w.print("  {s: <62} | {s}\n", .{ if (x) |v| cell(&buf[0], v) else "", if (y) |v| cell(&buf[1], v) else "" });
    }
    var more: [2][40]u8 = undefined;
    if (a < failing.count or b < p.count) try w.print("  {s: <62} | {s}\n", .{ rest(&more[0], failing, a), rest(&more[1], p, b) });
    try w.print("  fails: {s: <55} | passes\n", .{@errorName(err)});
}

/// The next event of `t` from `i` on that is not a decision.
pub fn nextShown(t: *const trace.Trace, i: *u64) ?*const trace.Event {
    while (i.* < t.count) {
        const v = t.at(i.*) orelse return null;
        i.* += 1;
        if (v.kind != .decision) return v;
    }
    return null;
}

fn cell(buf: *[160]u8, v: *const trace.Event) []const u8 {
    const s = std.fmt.bufPrint(buf, "{d}.{d:0>9}s t{d: <3} {s} {d} {d} {d} {s}", .{ v.time_ns / std.time.ns_per_s, v.time_ns % std.time.ns_per_s, v.task, @tagName(v.kind), v.a, v.b, v.c, v.label[0..v.label_len] }) catch return "";
    return s[0..@min(s.len, column)];
}

fn rest(buf: *[40]u8, t: *const trace.Trace, from: u64) []const u8 {
    if (from >= t.count) return "";
    return std.fmt.bufPrint(buf, "... {d} more", .{t.count - from}) catch "";
}

test "marks keep the last decisions, in order" {
    var keep: [40]u64 = undefined;
    for (&keep, 0..) |*k, i| k.* = i * 2;
    var m: Marks = .{ .keep = &keep };
    for (0..80) |i| m.add(.{ .key = i, .time_ns = i, .task = 1, .node = 0, .events_before = i });
    var e: Explanation = .{};
    m.into(&e);
    try std.testing.expectEqual(32, e.len);
    try std.testing.expectEqual(8, e.earlier);
    try std.testing.expectEqual(16, e.slice()[0].key);
    try std.testing.expectEqual(78, e.slice()[31].key);
}

test "the text: what is needed, and the two runs from where they part" {
    var rings: [2][8]trace.Event = undefined;
    var t: [2]trace.Trace = .{ .init(&rings[0]), .init(&rings[1]) };
    for (&t, 0..) |*x, i| {
        x.record(1, 2, .write, 7, 0, 0, "same");
        if (i == 0) x.record(2, 2, .decision, 0, 0, 0, "fault");
        x.record(3, 2, .read, 7, 0, 5 - i, if (i == 0) "short" else "whole");
    }
    var e: Explanation = .{ .len = 2, .told_apart = 1 };
    e.decisions[0] = .{ .key = 1, .class = .swarm, .swarm = .short_io, .time_ns = 0, .task = 0, .node = 0, .events_before = 0, .without = .passes };
    e.decisions[1] = .{ .key = 2, .class = .short_io, .time_ns = 2, .task = 2, .node = 0, .events_before = 1, .without = .passes, .next = t[0].at(2).?.* };
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try write(&e, &w, &t[0], &t[1], error.Wrong);
    try std.testing.expectEqualStrings(
        \\tardis: what the failure needs (virtual time, task, decision; * told it from the nearest run that passes):
        \\    0.000000000s  t0   this run may have faults of a class: short_io
        \\  * 0.000000002s  t2   a transfer is cut short; then read short
        \\tardis: the two runs, the same for 1 events:
        \\  this run                                                       | without *
        \\  0.000000003s t2   read 7 0 5 short                             | 0.000000003s t2   read 7 0 4 whole
        \\  fails: Wrong                                                   | passes
        \\
    , w.buffered());
}
