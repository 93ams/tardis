//! More of what is written for TLC and read from it (`src/check/tla.zig`).
//! None of it runs TLC.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const tla = tardis.tla;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .iterations = 60, .report = false, .determinism_check_every = 0 };

/// The histories of a body that records with `write`.
fn record(traces: *tla.Traces, comptime write: fn (*Env, *tla.Trace) anyerror!void) !void {
    const S = struct {
        var into: *tla.Traces = undefined;
        fn body(env: *Env) !void {
            var t = into.begin(env);
            defer t.end();
            try write(env, &t);
        }
    };
    S.into = traces;
    try tardis.check(gpa, S.body, quiet);
}

fn oneEvent(_: *Env, t: *tla.Trace) anyerror!void {
    t.event("one", .{});
}

test "tla: a run that could not be recorded makes the check an error" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    try record(&traces, struct {
        fn f(_: *Env, t: *tla.Trace) anyerror!void {
            t.event("x", .{ .n = @as(u64, 1 << 31) });
        }
    }.f);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    try testing.expectError(error.NumberTooLarge, traces.check(testing.io, .{ .module = "M", .jar = "no-such.jar", .work_dir = dir }));
}

test "tla: of several refused runs the first is named" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    try record(&traces, struct {
        fn f(env: *Env, t: *tla.Trace) anyerror!void {
            t.event("one", .{});
            if (try env.fuzz(bool)) t.event("two", .{});
        }
    }.f);
    try testing.expectEqual(2, traces.count());
    const first = traces.runs.values()[0].events;
    const second = traces.runs.values()[1].events;
    var buf: [200]u8 = undefined;
    const out = try std.fmt.bufPrint(&buf, "<<\"tardis\", 1, {d}>>\n<<\"tardis\", 2, {d}>>\nModel checking completed. No error has been found.\n", .{ first, second });
    const r = (try traces.read(out)).?;
    try testing.expectEqual(tla.Report{ .histories = 2, .refused = 2, .run = 0, .event = first }, r);
}

test "tla: the runs are written for TLC as a sequence of sequences" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    try record(&traces, struct {
        fn f(_: *Env, t: *tla.Trace) anyerror!void {
            t.event("one", .{});
            t.event("two", .{});
        }
    }.f);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try traces.writeRuns(&out.writer);
    try testing.expectEqualStrings(
        \\---- MODULE TardisRuns ----
        \\EXTENDS Integers, Sequences
        \\TardisRuns == <<
        \\<<
        \\[event |-> "one"],
        \\[event |-> "two"]
        \\>>
        \\>>
        \\====
        \\
    , out.written());
}

test "tla: a module name that is none is refused" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    try record(&traces, oneEvent);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    for ([_][]const u8{ "no name", "MODULE" }) |module| {
        try testing.expectError(error.BadModuleName, traces.check(testing.io, .{ .module = module, .jar = "no-such.jar", .work_dir = dir }));
    }
}
