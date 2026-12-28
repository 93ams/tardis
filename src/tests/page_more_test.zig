//! More of a failure's page (`src/check/page.zig`): pages of runs written by
//! hand, where what has to stand where is known.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const trace = @import("../sim/trace.zig");
const explain = @import("../check/explain.zig");
const page = @import("../check/page.zig");

/// A run of notes: tasks 2 and 1 on node 0, the later one heard of first,
/// and task 3 on node 1.
const Run = struct {
    ring: [8]trace.Event = undefined,
    t: trace.Trace = undefined,

    fn init(r: *Run, labels: [4][]const u8) void {
        r.t = .init(&r.ring);
        for (labels, [_]u16{ 2, 1, 3, 2 }, [_]u16{ 0, 0, 1, 0 }, 0..) |label, task, node, i| {
            r.t.node = node;
            r.t.record(i, task, .note, 0, 0, 0, label);
        }
    }
};

/// Two decisions, the second made before event 2 and the one that told the
/// run from a passing one.
fn written(out: *std.Io.Writer.Allocating) !void {
    var failing: Run = .{};
    failing.init(.{ "same-zero", "same-one", "bad-two", "bad-three" });
    var passing: Run = .{};
    passing.init(.{ "same-zero", "same-one", "good-two", "good-three" });
    var what: explain.Explanation = .{ .len = 2, .told_apart = 1 };
    what.decisions[0] = .{ .key = 1, .class = .short_io, .time_ns = 0, .task = 1, .node = 0, .events_before = 1, .without = .passes };
    what.decisions[1] = .{ .key = 2, .class = .io_error, .time_ns = 1, .task = 2, .node = 0, .events_before = 2, .without = .passes };
    const p: page.Page = .{
        .name = "x",
        .err = error.X,
        .persona = "linux_xfs",
        .seed = 1,
        .token = "",
        .command = "zig build test",
        .events = &failing.t,
        .why = .{ .what = &what, .failing = &failing.t, .passing = &passing.t },
    };
    try page.write(&p, gpa, &out.writer);
}

fn at(text: []const u8, part: []const u8) !usize {
    return std.mem.indexOf(u8, text, part) orelse {
        std.debug.print("not in the page: {s}\n{s}\n", .{ part, text });
        return error.NotThere;
    };
}

/// The item of the list of what the failure needs that links to need `n`.
fn item(text: []const u8, n: u8) ![]const u8 {
    var buf: [32]u8 = undefined;
    const from = try at(text, try std.fmt.bufPrint(&buf, "<li><a href=\"#need{d}\">", .{n}));
    return text[from..std.mem.indexOfPos(u8, text, from, "</li>").?];
}

test "page: the decision that told the run apart is the one marked" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try written(&out);
    const mark = "This told it from the nearest run that passes.";
    try testing.expect(std.mem.indexOf(u8, try item(out.written(), 1), mark) != null);
    try testing.expect(std.mem.indexOf(u8, try item(out.written(), 0), mark) == null);
}

test "page: a needed decision stands in the run before the event it was made before" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try written(&out);
    const text = out.written();
    const run = text[try at(text, "<h2>The run</h2>")..try at(text, "<h2>Beside")];
    try testing.expect(try at(run, "same-zero") < try at(run, "id=\"need0\""));
    try testing.expect(try at(run, "id=\"need0\"") < try at(run, "same-one"));
    try testing.expect(try at(run, "same-one") < try at(run, "id=\"need1\""));
    try testing.expect(try at(run, "id=\"need1\"") < try at(run, "bad-two"));
}

test "page: the comparison with a passing run begins where the two part" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try written(&out);
    const text = out.written();
    const two = text[try at(text, "<table class=\"two\">")..];
    _ = try at(two, "bad-two");
    _ = try at(two, "good-two");
    try testing.expect(std.mem.indexOf(u8, two, "same-zero") == null);
    try testing.expect(std.mem.indexOf(u8, two, "same-one") == null);
}

test "page: each task of a node has its own column, and its events are in it" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try written(&out);
    const text = out.written();
    _ = try at(text, "<th class=\"node\" colspan=\"2\">node 0</th><th class=\"node\" colspan=\"1\">node 1</th>");
    _ = try at(text, "<th class=\"node\">task 1</th><th>task 2</th><th class=\"node\">task 3</th>");
    _ = try at(text, "<td colspan=\"1\"></td><td class=\"e\"><b>note</b> same-zero</td><td colspan=\"1\"></td>");
    _ = try at(text, "<td class=\"e\"><b>note</b> same-one</td><td colspan=\"2\"></td>");
    _ = try at(text, "<td colspan=\"2\"></td><td class=\"e\"><b>note</b> bad-two</td></tr>");
}

test "page: a run with a trace directory is on the page from its first event" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try testing.expectError(error.Late, tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "first-file", .{});
            defer f.close(env.io);
            for (0..200) |_| try f.writeStreamingAll(env.io, "x");
            return error.Late;
        }
    }.body, .{ .iterations = 1, .shrink = false, .report = false, .swarm = false, .trace_dir = dir }));
    var it = tmp.dir.iterate();
    var pages: usize = 0;
    while (try it.next(testing.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".html")) continue;
        pages += 1;
        const text = try tmp.dir.readFileAlloc(testing.io, e.name, gpa, .limited(1 << 22));
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "<b>create</b> first-file") != null);
        try testing.expect(std.mem.indexOf(u8, text, "of them here") == null);
    }
    try testing.expectEqual(1, pages);
}
