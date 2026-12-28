//! Edges as targets of directed exploration (plan4.md P0.1, revision 202):
//! built with Zig's edge counters (`zig build test-edges`, an ELF or
//! Mach-O target). The lines the tests look at are found by the marks in
//! this file's own source.

const std = @import("std");
const tardis = @import("tardis");
const sec = @import("tardis_sec");
const Env = tardis.Env;
const gpa = std.testing.allocator;

const here = "src/sec/tests/edge_directed.zig";
const source = @embedFile("edge_directed.zig");

/// The line that ends with `// at: <mark>`.
fn lineOf(comptime mark: []const u8) u32 {
    const at = std.mem.indexOf(u8, source, "// at: " ++ mark ++ "\n").?;
    return @intCast(std.mem.count(u8, source[0..at], "\n") + 1);
}

/// Faults of one in a million: random runs meet none.
const rare: tardis.Options = .{
    .iterations = 400,
    .swarm = false,
    .faults = .{
        .io_error_ppm = 1,
        .short_io_ppm = 0,
        .spurious_wakeup_ppm = 0,
        .datagram_loss_ppm = 0,
        .datagram_duplicate_ppm = 0,
    },
    .report = false,
};

fn directed(comptime function: []const u8, report: *tardis.TargetsReport) tardis.Options {
    var o = rare;
    o.explore = .directed;
    o.targets_report = report;
    o.edge_scope = &.{.{ .file = here, .functions = &.{function} }};
    return o;
}

var sink: u32 = 0;

/// Five records to one file. The bug is in what a failure of the last one
/// does; a failure of an earlier one is the same target of the simulator's
/// (a write to /log that failed), which is reached before.
noinline fn lastWrite(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    for (0..5) |i| {
        f.writePositionalAll(io, "x", i) catch {
            if (i == 4) return error.LastLost; // at: last
            sink +%= 1;
        };
    }
}

test "edges: a bug behind a fault at the fifth of five same operations is found by its edge" {
    try std.testing.expect(tardis.edges_instrumented);
    try tardis.check(gpa, lastWrite, rare);
    // Without edges the simulator's own targets are soon reached, and the
    // rest is fresh runs.
    var report: tardis.TargetsReport = .{};
    var o = directed("lastWrite", &report);
    o.edge_scope = &.{};
    try tardis.check(gpa, lastWrite, o);
    try std.testing.expectEqual(.no_scope, report.edges.measured);

    report = .{};
    o = directed("lastWrite", &report);
    try std.testing.expectError(error.LastLost, tardis.check(gpa, lastWrite, o));
    try std.testing.expectEqual(.yes, report.edges.measured);
    try std.testing.expect(report.edges.count(here, lineOf("last"), .reached) > 0);
    try std.testing.expect(report.edges.flips > 0);
    try std.testing.expect(report.flips + report.fresh < 60);
    // The same campaign again is the same.
    var again: tardis.TargetsReport = .{};
    try std.testing.expectError(error.LastLost, tardis.check(gpa, lastWrite, directed("lastWrite", &again)));
    try std.testing.expectEqual(report.flips, again.flips);
    try std.testing.expectEqual(report.fresh, again.fresh);
}

/// It gives up at the third failure in a row.
noinline fn thirdFailure(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    var failures: u32 = 0;
    while (true) {
        f.writePositionalAll(io, "x", 0) catch {
            failures += 1;
            if (failures == 3) return error.GaveUp;
            continue;
        };
        return;
    }
}

/// The last turn of a longer loop than the draws around one failure span.
noinline fn twentieth(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    for (0..20) |i| {
        f.writePositionalAll(io, "x", i) catch {
            if (i == 19) return error.LastLost;
            sink +%= 1;
        };
    }
}

test "edges: branches behind a count of failures, and in the last turn of a loop" {
    inline for (.{ .{ thirdFailure, "thirdFailure", error.GaveUp }, .{ twentieth, "twentieth", error.LastLost } }) |c| {
        try tardis.check(gpa, c[0], rare);
        var report: tardis.TargetsReport = .{};
        try std.testing.expectError(c[2], tardis.check(gpa, c[0], directed(c[1], &report)));
        // Measured: 8 and 52 runs.
        try std.testing.expect(report.flips + report.fresh < 150);
    }
}

test "edges: the security layer, which zeroes the counters for itself, changes nothing" {
    var plain: tardis.TargetsReport = .{};
    try std.testing.expectError(error.LastLost, tardis.check(gpa, lastWrite, directed("lastWrite", &plain)));
    var report: tardis.TargetsReport = .{};
    try std.testing.expectError(error.LastLost, tardis.check(gpa, lastWrite, sec.withSecurity(.{ .base = directed("lastWrite", &report) })));
    try std.testing.expectEqual(plain.edges.reached, report.edges.reached);
    try std.testing.expect(report.edges.flips > 0);
}

/// Which of a thousand things to do is the test's own choice, the branch is taken for
/// the last.
noinline fn choice(env: *Env) !void {
    var g = env.sim.generator();
    const what = g.uniform(1000);
    if (what == 999) sink +%= 1; // at: choice
}

test "edges: a branch on the test's own rare choice is reached by flipping it" {
    var report: tardis.TargetsReport = .{};
    var o = directed("choice", &report);
    o.iterations = 100;
    try tardis.check(gpa, choice, o);
    try std.testing.expectEqual(0, report.edges.count(here, lineOf("choice"), .not_reached));
    try std.testing.expect(report.edges.count(here, lineOf("choice"), .reached) > 0);
}

/// Branches no decision changes, a function that is compiled and not
/// called in any run, and one that is never compiled.
noinline fn stuck(env: *Env) !void {
    const io = env.io;
    env.dir.deleteFile(io, "none") catch {
        sink +%= 1;
    };
    if (sink == 0xffff_fff0) sink = 0; // at: never
    if (sink == 0xffff_fff1) neverRun(); // at: call
}

noinline fn neverRun() void {
    sink = 1; // at: body
}

fn neverCompiled(x: u32) u32 {
    return x + 1;
}

test "edges: what is not reached is filed, and what was not measured is named" {
    var report: tardis.TargetsReport = .{};
    var o = directed("", &report);
    o.edge_scope = &.{.{ .file = here, .functions = &.{ "stuck", "neverRun", "neverCompiled" } }};
    try tardis.check(gpa, stuck, o);
    const e = &report.edges;
    try std.testing.expectEqual(e.total, e.reached + e.open + e.not_reached + e.no_decision + e.not_entered);
    try std.testing.expect(e.count(here, lineOf("never"), .not_reached) + e.count(here, lineOf("never"), .no_decision) > 0);
    try std.testing.expectEqual(0, e.count(here, lineOf("never"), .open));
    try std.testing.expect(e.not_entered > 0);
    try std.testing.expectEqual(1, e.functions);
    try std.testing.expectEqualStrings("neverCompiled", e.functionList()[0].name());
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try report.write(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "neverCompiled has no edges") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "no edge of its function ran") != null);
}

test "edges: a scope with no compiled code says so" {
    var report: tardis.TargetsReport = .{};
    var o = directed("nothingSoNamed", &report);
    o.iterations = 2;
    try tardis.check(gpa, stuck, o);
    try std.testing.expectEqual(.nothing_in_scope, report.edges.measured);
    // The counters were given back.
    report = .{};
    o = directed("stuck", &report);
    o.iterations = 2;
    try tardis.check(gpa, stuck, o);
    try std.testing.expectEqual(.yes, report.edges.measured);
}

/// Only the second persona has the bug.
noinline fn secondPersona(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    for (0..5) |i| {
        f.writePositionalAll(io, "x", i) catch {
            if (i == 4 and env.persona == .posix_strict) return error.LastLost;
            sink +%= 1;
        };
    }
}

test "edges: a persona that comes later has its own flips" {
    var report: tardis.TargetsReport = .{};
    var o = directed("secondPersona", &report);
    o.personas = &.{ .linux_ext4, .posix_strict };
    try std.testing.expectError(error.LastLost, tardis.check(gpa, secondPersona, o));
}

inline fn pick(x: u32) void {
    if (x == 7) sink +%= 1; // at: inlined-first
    if (x < 100) sink +%= 2; // at: inlined-second
}

/// The last thing it does is a branch, with no draw after it.
noinline fn ends(env: *Env) !void {
    var g = env.sim.generator();
    const x = g.uniform(8);
    pick(@intCast(x));
    if (x == 5) sink +%= 3; // at: end
}

test "edges: a branch after the last draw is seen, and one in an inlined function is gone for" {
    var report: tardis.TargetsReport = .{};
    var o = directed("ends", &report);
    o.iterations = 40;
    o.edge_scope = &.{ .{ .file = here, .functions = &.{ "ends", "pick" } }, .{ .file = here, .functions = &.{"ends"} } };
    try tardis.check(gpa, ends, o);
    for ([_]u32{ lineOf("inlined-first"), lineOf("inlined-second"), lineOf("end") }) |line| {
        try std.testing.expect(report.edges.count(here, line, .reached) > 0);
        try std.testing.expectEqual(0, report.edges.count(here, line, .not_entered));
    }
    // The second scope's function had its edges in the first.
    try std.testing.expectEqual(0, report.edges.functions);
}

noinline fn alwaysFails(env: *Env) !void {
    try lastWrite(env);
    if (sink == 0xffff_fff2) sink = 0;
    return error.Always;
}

test "edges: runs that fail offer no flips" {
    var log: tardis.FailureLog = .{};
    var report: tardis.TargetsReport = .{};
    var o = directed("alwaysFails", &report);
    o.iterations = 12;
    o.shrink = false;
    o.keep_going = &log;
    try std.testing.expectError(error.Always, tardis.check(gpa, alwaysFails, o));
    try std.testing.expect(report.edges.reached > 0);
    try std.testing.expectEqual(0, report.edges.flips);
}

test "edges: runs beside another simulator are not looked at" {
    // A simulator that is there while the check runs.
    const other = try tardis.Sim.create(gpa, .{});
    var report: tardis.TargetsReport = .{};
    var o = directed("ends", &report);
    o.iterations = 5;
    {
        defer other.destroy();
        try tardis.check(gpa, ends, o);
    }
    try std.testing.expectEqual(5, report.edges.mixed);
    try std.testing.expectEqual(0, report.edges.reached);
    try std.testing.expectEqual(.in_use, report.edges.measured);
    report = .{};
    try tardis.check(gpa, ends, o);
    try std.testing.expectEqual(0, report.edges.mixed);
    try std.testing.expect(report.edges.reached > 0);
}

var leaving: ?*tardis.Sim = null;

/// Another simulator that was there when the run began is gone by its end.
noinline fn otherLeaves(env: *Env) !void {
    _ = env;
    if (leaving) |s| s.destroy();
    leaving = null;
    sink +%= 1;
}

test "edges: a simulator that ends during a run is noticed" {
    var report: tardis.TargetsReport = .{};
    var o = directed("otherLeaves", &report);
    o.iterations = 3;
    o.determinism_check_every = 0;
    leaving = try tardis.Sim.create(gpa, .{});
    try tardis.check(gpa, otherLeaves, o);
    try std.testing.expectEqual(1, report.edges.mixed);
    try std.testing.expect(report.edges.reached > 0);
}

test "edges: a scope that fits nothing is named beside one that does" {
    var report: tardis.TargetsReport = .{};
    var o = directed("ends", &report);
    o.iterations = 2;
    o.edge_scope = &.{ .{ .file = here, .functions = &.{ "ends", "ensd" } }, .{ .file = "src/sec/tests/edge_dircted.zig" } };
    try tardis.check(gpa, ends, o);
    try std.testing.expectEqual(1, report.edges.empty);
    try std.testing.expectEqualStrings("src/sec/tests/edge_dircted.zig", report.edges.emptyList()[0]);
    try std.testing.expectEqual(1, report.edges.functions);
    try std.testing.expectEqualStrings("ensd", report.edges.functionList()[0].name());
}

/// A rare choice, thirty others, and a write: its failure is wrong only
/// after the branch the rare choice takes.
noinline fn afterBranch(env: *Env) !void {
    var g = env.sim.generator();
    const rarely = g.uniform(1000) == 999;
    if (rarely) sink +%= 1;
    for (0..30) |_| sink +%= @intCast(g.uniform(7));
    if (rarely) sink +%= 2;
    env.dir.writeFile(env.io, .{ .sub_path = "log", .data = "x" }) catch {
        if (rarely) return error.Both;
    };
}

test "edges: a fault right after a branch is a pair with it" {
    var report: tardis.TargetsReport = .{};
    var o = directed("afterBranch", &report);
    try tardis.check(gpa, afterBranch, o);
    o.directed.pairs = true;
    try std.testing.expectError(error.Both, tardis.check(gpa, afterBranch, o));
}

noinline fn append(env: *Env, f: *std.Io.File, at: u64) bool {
    f.writePositionalAll(env.io, "x", at) catch {
        sink +%= 1;
        return false;
    };
    return true;
}

noinline fn commit(env: *Env, f: *std.Io.File) bool {
    sink +%= 3;
    return append(env, f, 500);
}

/// Of 81 appends to one file, only the one made by `commit` matters.
noinline fn stages(env: *Env) !void {
    var f = env.dir.createFile(env.io, "log", .{}) catch return;
    defer f.close(env.io);
    var kept = true;
    for (0..40) |k| {
        _ = append(env, &f, k);
        if (k == 20) kept = commit(env, &f);
        _ = append(env, &f, k);
    }
    if (!kept) return error.CommitLost;
}

test "pairs: a fault is taken right after the branch, not at a call beside it" {
    var report: tardis.TargetsReport = .{};
    var o = rare;
    o.iterations = 300;
    o.explore = .directed;
    o.targets_report = &report;
    o.edge_scope = &.{.{ .file = here, .functions = &.{ "stages", "append", "commit" } }};
    if (@import("builtin").mode == .debug) try tardis.check(gpa, stages, o);
    for (0..4) |seed| {
        o.campaign_seed = seed;
        o.directed.pairs = true;
        try std.testing.expectError(error.CommitLost, tardis.check(gpa, stages, o));
        try std.testing.expect(report.flips + report.fresh < 60);
    }
}
