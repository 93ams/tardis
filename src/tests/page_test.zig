//! A failure as a page (`src/check/page.zig`, plan5.md item 24).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

/// Two nodes: a server that writes a file and never syncs it loses power,
/// and looks for the file when it is back.
fn lostWrite(env: *Env) !void {
    var kept = false;
    try env.spawnOn(1, keep, .{env});
    try env.io.sleep(.fromMilliseconds(5), .awake);
    env.crashNode(1, .power_loss);
    try env.spawnOn(1, look, .{ env, &kept });
    try env.io.sleep(.fromMilliseconds(5), .awake);
    try env.always("what was <kept> & \"told\" is there", kept);
}

const file = "k&'";

fn keep(env: *Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = file, .data = "v" });
}

fn look(env: *Env, kept: *bool) !void {
    kept.* = if (env.dir.access(env.io, file, .{})) |_| true else |_| false;
}

/// What is wrong with a page as XML, but for the doctype and `<meta>`:
/// every tag closed, in order, and nothing loaded.
fn wellFormed(text: []const u8) !void {
    var open: std.ArrayList([]const u8) = .empty;
    defer open.deinit(gpa);
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, at, '<')) |i| {
        const end = std.mem.indexOfScalarPos(u8, text, i, '>') orelse return error.TagNotClosed;
        const tag = text[i + 1 .. end];
        at = end + 1;
        if (tag[0] == '!') continue;
        if (tag[0] == '/') {
            const last = open.pop() orelse return error.TagNotOpen;
            try testing.expectEqualStrings(last, tag[1..]);
            continue;
        }
        const name = tag[0 .. std.mem.indexOfScalar(u8, tag, ' ') orelse tag.len];
        if (std.mem.eql(u8, name, "meta") or std.mem.eql(u8, name, "input")) continue;
        try testing.expect(!std.mem.eql(u8, name, "script") and !std.mem.eql(u8, name, "link") and !std.mem.eql(u8, name, "img"));
        try open.append(gpa, name);
    }
    try testing.expectEqual(@as(usize, 0), open.items.len);
    for ([_][]const u8{ "http:", "https:", "src=", "url(", "@import" }) |x| try testing.expect(std.mem.indexOf(u8, text, x) == null);
}

fn has(text: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, text, part) != null) return;
    std.debug.print("not in the page: {s}\n{s}\n", .{ part, text[0..@min(text.len, 20000)] });
    return error.NotThere;
}

test "page: a failure's tasks, nodes, faults and failing step, in one file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, lostWrite, .{ .iterations = 200, .nodes = 2, .report = false, .trace_dir = dir, .shrink_report = &report }));
    try testing.expect(report.shrunk);
    var it = tmp.dir.iterate();
    var pages: usize = 0;
    while (try it.next(testing.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".html")) continue;
        pages += 1;
        const text = try tmp.dir.readFileAlloc(testing.io, e.name, gpa, .limited(1 << 20));
        defer gpa.free(text);
        try wellFormed(text);
        try has(text, "error.AssertionFailed");
        try has(text, report.token());
        try has(text, "<th class=\"node\" colspan=\"");
        try has(text, "node 0</th>");
        try has(text, "node 1</th>");
        // The fault, and what of it was needed.
        try has(text, "<b>node_crash</b> power_loss <i>node 1: 0 name changes kept");
        try has(text, "class=\"need\"");
        try has(text, "what a crash leaves of what was not synced");
        try has(text, "This told it from the nearest run that passes.");
        try has(text, "The one that passes");
        // The failing step, and the program's own text in it.
        const step = std.mem.indexOf(u8, text, "id=\"fail\"").?;
        try testing.expect(std.mem.indexOf(u8, text[step..], "<b>assertion</b> what was &lt;kept&gt; &amp; &quot;told&quot; is there") != null);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "id=\"fail\""));
    }
    try testing.expectEqual(@as(usize, 1), pages);
}

/// The one page of a check that fails with `err`.
fn pageOf(body: anytype, err: anyerror, options: tardis.Options) ![]const u8 {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var o = options;
    o.report = false;
    o.trace_dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try testing.expectError(err, tardis.check(gpa, body, o));
    var it = tmp.dir.iterate();
    var page: ?[]const u8 = null;
    errdefer if (page) |x| gpa.free(x);
    while (try it.next(testing.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".html")) continue;
        try testing.expect(page == null);
        page = try tmp.dir.readFileAlloc(testing.io, e.name, gpa, .limited(64 << 20));
    }
    try wellFormed(page.?);
    return page.?;
}

/// The row of the failing step.
fn failingRow(page: []const u8) []const u8 {
    const from = std.mem.indexOf(u8, page, "id=\"fail\"").?;
    return page[from..std.mem.indexOfPos(u8, page, from, "</tr>").?];
}

test "page: the failing step is the one that failed, not the end of the body" {
    const S = struct {
        fn stats(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "f", .{});
            defer f.close(env.io);
            try f.writeStreamingAll(env.io, "x");
            if ((try f.stat(env.io)).size == 1) return error.WrongSize;
        }
        fn broken(_: *Env) !void {
            return error.NodeBroke;
        }
        fn node(env: *Env) !void {
            try env.spawnOn(1, broken, .{env});
            try env.io.sleep(.fromMilliseconds(5), .awake);
        }
        fn refused(env: *Env) !void {
            env.calls().fail(.create, .{}, error.AccessDenied, .{});
            _ = env.dir.createFile(env.io, "f", .{}) catch return error.NotMade;
        }
    };
    const options: tardis.Options = .{ .iterations = 1, .shrink = false };
    {
        const page = try pageOf(S.stats, error.WrongSize, options);
        defer gpa.free(page);
        try has(failingRow(page), "<b>write</b>");
        try has(failingRow(page), "the last step before it failed");
    }
    {
        var o = options;
        o.nodes = 2;
        const page = try pageOf(S.node, error.NodeBroke, o);
        defer gpa.free(page);
        try has(failingRow(page), "<b>note</b> NodeBroke");
        try testing.expect(std.mem.indexOf(u8, failingRow(page), "last step") == null);
    }
    {
        const page = try pageOf(S.refused, error.NotMade, options);
        defer gpa.free(page);
        try has(page, "<b>note</b> AccessDenied");
        const at = std.mem.indexOf(u8, page, "<b>note</b> AccessDenied").?;
        const row = page[std.mem.lastIndexOf(u8, page[0..at], "<tr ").?..at];
        try testing.expect(std.mem.startsWith(u8, row, "<tr class=\"fault\"") or std.mem.startsWith(u8, row, "<tr class=\"fail\""));
    }
}

test "page: faults that are notes are marked, and what ends them is not" {
    const S = struct {
        fn body(env: *Env) !void {
            env.slowNode(1, 1000);
            env.fillDisk(1, true);
            env.fillDisk(1, false);
            env.partition(0, 1);
            env.healLink(0, 1);
            try env.always("no", false);
        }
    };
    const page = try pageOf(S.body, error.AssertionFailed, .{ .iterations = 1, .nodes = 2, .shrink = false });
    defer gpa.free(page);
    for ([_]struct { []const u8, []const u8 }{ .{ "<b>note</b> node slowed", "fault" }, .{ "<b>note</b> disk full", "fault" }, .{ "<b>note</b> disk has room", "plain" }, .{ "<b>link</b> cut", "fault" }, .{ "<b>link</b> heal", "plain" } }) |x| {
        errdefer std.debug.print("{s}\n", .{x[0]});
        const at = std.mem.indexOf(u8, page, x[0]) orelse return error.NotThere;
        const row = page[std.mem.lastIndexOf(u8, page[0..at], "<tr ").?..at];
        try testing.expect(std.mem.startsWith(u8, row["<tr class=\"".len..], x[1]));
    }
}

test "page: a token too long to print is said to be, and not left out" {
    const Page = @import("../check/page.zig").Page;
    var ring: [1]@import("../sim/trace.zig").Event = undefined;
    var t: @import("../sim/trace.zig").Trace = undefined;
    t.count = 0;
    t.ring = &ring;
    for ([_]?Page.Shrunk{ null, .{ .before = 9000, .after = 4000, .runs = 7 } }, [_][]const u8{ "may not bring the failure back", "before it was shrunk" }) |shrunk, want| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const p: Page = .{ .name = "x", .err = error.X, .persona = "linux_xfs", .seed = 1, .token = "", .token_too_long = true, .command = "zig build test", .shrunk = shrunk, .events = &t };
        try @import("../check/page.zig").write(&p, gpa, &out.writer);
        try has(out.written(), "Too long to print.");
        try has(out.written(), want);
        try wellFormed(out.written());
    }
}
