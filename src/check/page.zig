//! A failure as one HTML page (plan5.md item 24): what `check` prints about
//! a failure, with the run's events in columns, a column for each task under
//! its node. It needs no script and loads nothing, so it opens without a
//! network, from a mail or a build's files. Experimental (docs/stability.md).

const std = @import("std");
const trace = @import("../sim/trace.zig");
const explain = @import("explain.zig");
const Writer = std.Io.Writer;
const Event = trace.Event;

pub const Page = struct {
    /// The test, as the trace files are named.
    name: []const u8,
    err: anyerror,
    persona: []const u8,
    seed: u64,
    /// Empty: `seed` and `persona` say it all, or `token_too_long`.
    token: []const u8,
    /// The run has decisions the seed does not give, too many for a token.
    token_too_long: bool = false,
    /// What runs the test again.
    command: []const u8,
    shrunk: ?Shrunk = null,
    events: *const trace.Trace,
    why: ?Why = null,

    pub const Shrunk = struct { before: usize, after: usize, runs: u32 };
    pub const Why = struct {
        what: *const explain.Explanation,
        failing: *const trace.Trace,
        passing: ?*const trace.Trace,
    };
};

/// A column: a task's slot, on one node. (A slot can be used again.)
const Column = struct { node: u16, task: u16 };

fn before(_: void, a: Column, b: Column) bool {
    return a.node < b.node or (a.node == b.node and a.task < b.task);
}

/// Rows of the comparison with a run that passes.
const beside_max = 40;

pub fn write(p: *const Page, gpa: std.mem.Allocator, w: *Writer) !void {
    var columns: std.ArrayList(Column) = .empty;
    defer columns.deinit(gpa);
    const first = p.events.count - @min(p.events.count, p.events.ring.len);
    for (first..p.events.count) |i| {
        const e = p.events.at(i).?;
        const c: Column = .{ .node = e.node, .task = e.task };
        const at = std.sort.lowerBound(Column, columns.items, c, order);
        if (at < columns.items.len and std.meta.eql(columns.items[at], c)) continue;
        try columns.insert(gpa, at, c);
    }
    if (columns.items.len == 0) try columns.append(gpa, .{ .node = 0, .task = 0 });

    try w.writeAll("<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\">\n<title>");
    try text(w, @errorName(p.err));
    try w.writeAll(" in ");
    try text(w, p.name);
    try w.writeAll("</title>\n<style>" ++ style ++ "</style></head><body>\n");
    try head(p, w);
    if (p.why) |*y| try needs(y, w);
    try timeline(p, columns.items, first, w);
    if (p.why) |*y| if (y.passing) |passing| try beside(p, y, passing, w);
    try w.writeAll("</body></html>\n");
}

fn order(a: Column, b: Column) std.math.Order {
    return if (before({}, a, b)) .lt else if (before({}, b, a)) .gt else .eq;
}

fn head(p: *const Page, w: *Writer) !void {
    try w.writeAll("<h1><span class=\"bad\">error.");
    try text(w, @errorName(p.err));
    try w.writeAll("</span></h1>\n<p class=\"test\">");
    try text(w, p.name);
    try w.print("</p>\n<dl><dt>Filesystem</dt><dd>{s}</dd><dt>Seed</dt><dd>0x{x:0>16}</dd>", .{ p.persona, p.seed });
    if (p.shrunk) |s| try w.print("<dt>Shrunk</dt><dd>from {d} decisions to {d}, in {d} runs. Every other decision is benign: no fault, no preemption, nothing lost.</dd>", .{ s.before, s.after, s.runs });
    if (p.token_too_long) try w.print("<dt>Token</dt><dd>Too long to print. {s}</dd>", .{if (p.shrunk != null) "The line below runs the failure as it was found, before it was shrunk." else "The seed alone, below, may not bring the failure back."});
    try w.writeAll("<dt>Again</dt><dd><pre>");
    if (p.token.len > 0) {
        try w.writeAll("TARDIS_REPLAY=");
        try text(w, p.token);
    } else {
        try w.print("TARDIS_SEED=0x{x:0>16} TARDIS_PERSONA={s}", .{ p.seed, p.persona });
    }
    try w.writeAll(" ");
    try text(w, p.command);
    try w.writeAll("</pre></dd></dl>\n<p><a href=\"#fail\">To the failing step</a></p>\n");
}

fn needs(y: *const Page.Why, w: *Writer) !void {
    try w.writeAll("<h2>What it needs</h2>\n");
    if (y.what.len == 0) return w.writeAll("<p>Nothing has to go wrong: it fails with every decision benign.</p>\n");
    if (y.what.earlier > 0) try w.print("<p>{d} earlier decisions were not looked at.</p>\n", .{y.what.earlier});
    try w.writeAll("<ol>\n");
    for (y.what.slice(), 0..) |*d, i| {
        try w.print("<li><a href=\"#need{d}\">", .{i});
        try time(w, d.time_ns);
        try w.print("</a> node {d}, task {d}: ", .{ d.node, d.task });
        try need(w, d);
        if (y.what.told_apart == @as(u8, @intCast(i))) try w.writeAll(" <b>This told it from the nearest run that passes.</b>");
        try w.writeAll("</li>\n");
    }
    try w.writeAll("</ol>\n");
}

fn need(w: *Writer, d: *const explain.Decision) !void {
    try w.writeAll(explain.phrase(d.class));
    if (d.swarm) |c| try w.print(" ({t})", .{c});
    try w.writeAll(switch (d.without) {
        .passes => ".",
        .not_tried => ". Not tried without it.",
        .fails => ". It fails without it too.",
        .other => ". Without it, it fails in another way.",
    });
}

/// How an event is shown.
const Look = enum { plain, fault, crash, fail, sched, draw };

fn look(e: *const Event) Look {
    return switch (e.kind) {
        .fault, .net_fault, .oom, .clock_step => .fault,
        .link => if (std.mem.eql(u8, label(e), "heal")) .plain else .fault,
        .note => lookOfNote(e),
        .crash, .node_crash => .crash,
        .assertion, .deadlock => .fail,
        .switch_to, .futex_wait, .futex_wake, .clock_advance => .sched,
        .decision => .draw,
        else => .plain,
    };
}

fn label(e: *const Event) []const u8 {
    return e.label[0..e.label_len];
}

/// Notes are told apart by what they say (docs/trace.md).
fn lookOfNote(e: *const Event) Look {
    const l = label(e);
    if (std.mem.startsWith(u8, l, "security: ")) return .fail;
    for ([_][]const u8{ "write after free", "expectation failed", "livelock", "broken promise" }) |x| if (std.mem.eql(u8, l, x)) return .fail;
    for ([_][]const u8{ "process killed", "process crashed" }) |x| if (std.mem.eql(u8, l, x)) return .crash;
    for ([_][]const u8{ "disk full", "disk latency added", "node slowed", "link shaped", "link latency added", "rule delay", "rule short", "held by another program", "locked by another program", "datagram corrupted: a bit", "datagram corrupted: bytes", "dns: unknown host" }) |x| if (std.mem.eql(u8, l, x)) return .fault;
    // A call that a rule failed: its error, and only the kind of the call.
    if (l.len > 0 and std.ascii.isUpper(l[0]) and e.b == 0 and e.c == 0) return .fault;
    return .plain;
}

const Failing = struct {
    at: u64,
    /// It is where it went wrong; else what was last done before.
    exact: bool,
};

/// The event to go to: the failed assertion, the deadlock, or what else the
/// run says it failed by; or the last thing it did but for what ends a task
/// whatever the outcome (its `defer`s, its end).
fn failing(t: *const trace.Trace, first: u64, err: anyerror) ?Failing {
    var last: ?u64 = null;
    const name = @errorName(err);
    const cut = name[0..@min(name.len, trace.label_bytes_max)];
    var i = t.count;
    while (i > first) {
        i -= 1;
        const e = t.at(i).?;
        if (e.kind == .note and std.mem.eql(u8, label(e), cut)) return .{ .at = i, .exact = true };
        switch (look(e)) {
            .fail => return .{ .at = i, .exact = true },
            .sched, .draw => {},
            else => if (last == null and e.kind != .finish and e.kind != .close) {
                last = i;
            },
        }
    }
    const at = last orelse if (t.count > first) t.count - 1 else return null;
    return .{ .at = at, .exact = false };
}

fn timeline(p: *const Page, columns: []const Column, first: u64, w: *Writer) !void {
    const t = p.events;
    try w.print("<h2>The run</h2>\n<p>{d} events", .{t.count});
    if (first > 0) try w.print(", the last {d} of them here (<code>Options.limits.trace_ring_len</code>)", .{t.count - first});
    try w.writeAll(
        \\. Time is the simulation's.</p>
        \\<p class="show"><label><input type="checkbox" id="sched"> scheduling</label> <label><input type="checkbox" id="draws"> every decision</label></p>
        \\<table><thead><tr><th rowspan="2">Time</th>
    );
    var i: usize = 0;
    while (i < columns.len) {
        var end = i;
        while (end < columns.len and columns[end].node == columns[i].node) end += 1;
        try w.print("<th class=\"node\" colspan=\"{d}\">node {d}</th>", .{ end - i, columns[i].node });
        i = end;
    }
    try w.writeAll("</tr><tr>");
    for (columns, 0..) |c, k| try w.print("<th{s}>task {d}</th>", .{ if (k == 0 or columns[k - 1].node != c.node) " class=\"node\"" else "", c.task });
    try w.writeAll("</tr></thead><tbody>\n");

    const fail = failing(t, first, p.err);
    var shown: ?u64 = null;
    var next: usize = 0;
    const kept: []const explain.Decision = if (p.why) |y| y.what.slice() else &.{};
    for (first..t.count) |n| {
        const e = t.at(n).?;
        // The needed decisions, each where it was made. The first row has
        // those made before what is kept.
        while (next < kept.len and kept[next].events_before <= n) : (next += 1) try needRow(w, &kept[next], next, columns);
        const l = look(e);
        const here = fail != null and fail.?.at == n;
        const at = std.sort.lowerBound(Column, columns, Column{ .node = e.node, .task = e.task }, order);
        try w.print("<tr class=\"{t}\"{s}><td>", .{ if (here) .fail else l, if (here) " id=\"fail\"" else "" });
        // Said again only when it changes, of the rows always shown.
        if (shown != e.time_ns) try time(w, e.time_ns);
        if (l != .sched and l != .draw) shown = e.time_ns;
        try w.writeAll("</td>");
        if (at > 0) try w.print("<td colspan=\"{d}\"></td>", .{at});
        try w.writeAll("<td class=\"e\">");
        try event(w, e);
        if (here and !fail.?.exact) try w.writeAll(" <b>(the last step before it failed)</b>");
        try w.writeAll("</td>");
        if (at + 1 < columns.len) try w.print("<td colspan=\"{d}\"></td>", .{columns.len - at - 1});
        try w.writeAll("</tr>\n");
    }
    while (next < kept.len) : (next += 1) try needRow(w, &kept[next], next, columns);
    try w.print("<tr class=\"fail\"{s}><td></td><td class=\"e\" colspan=\"{d}\"><b>fails: error.", .{ if (fail == null) " id=\"fail\"" else "", columns.len });
    try text(w, @errorName(p.err));
    try w.writeAll("</b></td></tr>\n</tbody></table>\n");
}

fn needRow(w: *Writer, d: *const explain.Decision, i: usize, columns: []const Column) !void {
    try w.print("<tr class=\"need\" id=\"need{d}\"><td>", .{i});
    try time(w, d.time_ns);
    try w.print("</td><td class=\"e\" colspan=\"{d}\"><b>needed:</b> node {d}, task {d}: ", .{ columns.len, d.node, d.task });
    try need(w, d);
    try w.writeAll("</td></tr>\n");
}

fn beside(p: *const Page, y: *const Page.Why, passing: *const trace.Trace, w: *Writer) !void {
    const from = (y.what.decision() orelse return).events_before;
    try w.print("<h2>Beside the nearest run that passes</h2>\n<p>The two are the same for {d} events.</p>\n<table class=\"two\"><thead><tr><th>This run</th><th>The one that passes</th></tr></thead><tbody>\n", .{from});
    var a = from;
    var b = from;
    for (0..beside_max) |_| {
        const x = explain.nextShown(y.failing, &a);
        const z = explain.nextShown(passing, &b);
        if (x == null and z == null) break;
        try w.writeAll("<tr>");
        for ([_]?*const Event{ x, z }) |side| {
            try w.writeAll("<td>");
            if (side) |e| {
                try time(w, e.time_ns);
                try w.print(" n{d} t{d} ", .{ e.node, e.task });
                try event(w, e);
            }
            try w.writeAll("</td>");
        }
        try w.writeAll("</tr>\n");
    }
    if (a < y.failing.count or b < passing.count) try w.print("<tr><td>{d} more events</td><td>{d} more events</td></tr>\n", .{ y.failing.count -| a, passing.count -| b });
    try w.writeAll("<tr><td class=\"bad\">fails: error.");
    try text(w, @errorName(p.err));
    try w.writeAll("</td><td>passes</td></tr>\n</tbody></table>\n");
}

fn time(w: *Writer, ns: u64) !void {
    try w.print("{d}.{d:0>9}s", .{ ns / std.time.ns_per_s, ns % std.time.ns_per_s });
}

/// The event in words, where its numbers have names (docs/trace.md).
fn event(w: *Writer, e: *const Event) !void {
    try w.print("<b>{t}</b>", .{e.kind});
    if (e.label_len > 0) {
        try w.writeAll(" ");
        try text(w, e.label[0..e.label_len]);
    }
    switch (e.kind) {
        .read, .write => try w.print(" <i>file {d}, {d} bytes at {d}</i>", .{ e.a, e.c, e.b }),
        .open, .create, .close => try w.print(" <i>handle {d}</i>", .{e.a}),
        .sync => try w.print(" <i>file {d}</i>", .{e.a}),
        .sleep, .clock_advance => {
            try w.writeAll(" <i>");
            try time(w, e.a);
            try w.writeAll("</i>");
        },
        .spawn => if (!std.mem.eql(u8, e.label[0..e.label_len], "inline")) try w.print(" <i>task {d}</i>", .{e.a}),
        .finish => try w.print(" <i>task {d}</i>", .{e.a}),
        .switch_to => try w.print(" <i>from task {d} to task {d}</i>", .{ e.a, e.b }),
        .node_crash => try w.print(" <i>node {d}: {d} name changes kept, {d} files torn</i>", .{ e.a, e.b, e.c }),
        .crash => try w.print(" <i>{d} name changes kept, {d} files torn</i>", .{ e.b, e.c }),
        .node_spawn, .clock_step => try w.print(" <i>node {d}</i>", .{e.a}),
        .link => try w.print(" <i>nodes {d} and {d}</i>", .{ e.a, e.b }),
        .decision => try w.print(" <i>0x{x}{s}</i>", .{ e.b, if (e.c != 0) ", set" else "" }),
        .assertion, .deadlock => {},
        else => if (e.a | e.b | e.c != 0) try w.print(" <i>{d} {d} {d}</i>", .{ e.a, e.b, e.c }),
    }
}

/// Text of the program's: any bytes.
fn text(w: *Writer, s: []const u8) !void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            '\'' => try w.writeAll("&#39;"),
            0...0x1f, 0x7f => try w.writeAll("\u{fffd}"),
            0x80...0xff => {
                // A label can be cut in the middle of a character.
                const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const end = i - 1 + n;
                if (n > 1 and end <= s.len and std.unicode.utf8ValidateSlice(s[i - 1 .. end])) {
                    try w.writeAll(s[i - 1 .. end]);
                    i = end;
                } else try w.writeAll("\u{fffd}");
            },
            else => try w.writeByte(c),
        }
    }
}

const style =
    \\:root{color-scheme:light dark;--line:#8884;--bad:light-dark(#b3261e,#ff8a80);--badbg:light-dark(#fdecea,#4a1714);--warn:light-dark(#fff3d6,#40330f);--need:light-dark(#e8f0fe,#172b4d)}
    \\body{font:14px/1.45 system-ui,sans-serif;margin:24px;max-width:none}h1{font-size:22px;margin:0}h2{font-size:17px;margin:28px 0 8px}
    \\.bad{color:var(--bad)}.test{margin:4px 0 16px;font-size:15px}dl{display:grid;grid-template-columns:max-content 1fr;gap:4px 16px;margin:0}dt{opacity:.7}dd{margin:0;min-width:0}
    \\pre{margin:0;white-space:pre-wrap;overflow-wrap:anywhere;font:12px/1.5 ui-monospace,Consolas,monospace}
    \\table{border-collapse:collapse;font:12px/1.4 ui-monospace,Consolas,monospace}th{position:sticky;top:0;background:Canvas;text-align:left;padding:4px 8px;border-bottom:1px solid var(--line)}
    \\thead tr+tr th{top:25px}td{padding:2px 8px;vertical-align:top}th.node{border-left:2px solid var(--line)}td:first-child{white-space:nowrap;opacity:.75}
    \\td.e{border-left:2px solid var(--line);min-width:11em}i{font-style:normal;opacity:.7}.fault .e{background:var(--warn)}.crash .e{background:var(--warn);font-weight:600}
    \\.fail .e{background:var(--badbg);color:var(--bad);border-left-color:var(--bad)}.need .e{background:var(--need)}tr:target .e{outline:2px solid currentColor}
    \\tr.sched,tr.draw{display:none}body:has(#sched:checked) tr.sched,body:has(#draws:checked) tr.draw{display:table-row}
    \\.two td{border-top:1px solid var(--line);width:50%}.two td:first-child{white-space:normal;opacity:1}
;
