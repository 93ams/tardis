//! Directed exploration (plan4.md P0 to P2 and P5, revision 197).

const std = @import("std");
const tardis = @import("../root.zig");
const testing = std.testing;
const Env = tardis.Env;
const gpa = testing.allocator;

/// A fault in a million: a campaign of random runs meets none.
const rare: tardis.Options = .{
    .iterations = 40,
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

fn with(o: tardis.Options, comptime name: []const u8, value: anytype) tardis.Options {
    var c = o;
    @field(c, name) = value;
    return c;
}

/// Writes a record to its log. When that fails it writes the record to a
/// spare log instead, and when that fails too, the record is lost.
fn spareLog(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    f.writePositionalAll(io, "record", 0) catch {
        var spare = try env.dir.createFile(io, "spare", .{});
        defer spare.close(io);
        spare.writePositionalAll(io, "record", 0) catch return error.Lost;
        return;
    };
    // A sync that fails is retried by the next run (not here).
    f.sync(io) catch {};
}

const io_error: tardis.TargetOutcome = .{ .kind = .fault, .class = .io_error };

test "directed: a loss that needs two faults is found, where random runs meet none" {
    try tardis.check(gpa, spareLog, rare);
    var shrunk: tardis.ShrinkReport = .{};
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.shrink_report = &shrunk;
    o.targets_report = &report;
    try testing.expectError(error.Lost, tardis.check(gpa, spareLog, o));
    // The log's write, the log's sync, then the spare's write with the
    // log's fault kept: three flips.
    try testing.expect(report.has(.reached, .write, "/log", io_error));
    try testing.expect(report.has(.reached, .write, "/spare", io_error));
    try testing.expectEqual(@as(u32, 3), report.flips);
    // The failure replays from its token.
    try testing.expectError(error.Lost, tardis.check(gpa, spareLog, with(rare, "replay", @as(?[]const u8, shrunk.token()))));
}

/// The same, with the spare's failure handled.
fn spareLogFixed(env: *Env) !void {
    spareLog(env) catch |err| switch (err) {
        error.Lost => {},
        else => return err,
    };
}

test "directed: every fault the operations could meet is reached, and the report says where" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.targets_report = &report;
    try tardis.check(gpa, spareLogFixed, o);
    for ([_][]const u8{ "/log", "/spare" }) |p| {
        try testing.expect(report.has(.reached, .write, p, io_error));
        try testing.expect(report.has(.reached, .write, p, .{ .kind = .ok }));
    }
    try testing.expect(report.has(.reached, .sync, "/log", io_error));
    try testing.expect(report.has(.reached, .create, "/log", .{ .kind = .ok }));
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached + report.dropped);
    // Three flips (the log's write and sync, the spare's write), the
    // other iterations fresh.
    try testing.expectEqual(@as(u32, 3), report.flips);
    try testing.expectEqual(@as(u32, rare.iterations - 3), report.fresh);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try report.write(&out.writer);
    try testing.expect(std.mem.startsWith(u8, out.written(), "tardis: directed: "));
    var listed: std.Io.Writer.Allocating = .init(gpa);
    defer listed.deinit();
    for (report.list()) |*t| if (t.kind == .write and t.outcome.kind == .fault) try t.write(&listed.writer);
    try testing.expect(std.mem.indexOf(u8, listed.written(), "write \"/spare\" met a fault: io_error") != null);

    // The same campaign, the same targets in the same order.
    var again: tardis.TargetsReport = .{};
    o.targets_report = &again;
    try tardis.check(gpa, spareLogFixed, o);
    try testing.expectEqual(report.listed_len, again.listed_len);
    for (report.list(), again.list()) |*x, *y| {
        try testing.expectEqual(x.status, y.status);
        try testing.expectEqual(x.kind, y.kind);
        try testing.expectEqual(x.outcome, y.outcome);
        try testing.expectEqualStrings(x.path() orelse "", y.path() orelse "");
    }
}

test "directed: with too few iterations the targets left are open, and named" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.iterations = 2;
    o.targets_report = &report;
    try tardis.check(gpa, spareLogFixed, o);
    // The first run offers the log's write and sync, the second flips the
    // write, which offers the spare's.
    try testing.expectEqual(@as(u32, 2), report.open);
    try testing.expect(report.has(.open, .sync, "/log", io_error));
    try testing.expect(report.has(.open, .write, "/spare", io_error));
}

/// A datagram to itself.
fn echo(env: *Env) !void {
    const io = env.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 700 } };
    const sock = try addr.bind(io, .{ .mode = .dgram });
    defer sock.close(io);
    try sock.send(io, &addr, "ping");
    var buf: [8]u8 = undefined;
    _ = sock.receiveTimeout(io, &buf, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => return,
        else => return err,
    };
}

test "directed: a datagram lost in a send is a target too" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.faults.io_error_ppm = 0;
    o.faults.datagram_loss_ppm = 1;
    o.iterations = 4;
    o.targets_report = &report;
    try tardis.check(gpa, echo, o);
    try testing.expect(report.has(.reached, .send, null, .{ .kind = .fault, .class = .datagram_loss }));
    try testing.expect(report.has(.reached, .send, null, .{ .kind = .ok }));
}

/// Writes the log through a rule that fails a write once in a million.
fn ruleChance(env: *Env) !void {
    env.calls().fail(.write, .{}, error.InputOutput, .{ .chance_ppm = 1 });
    const io = env.io;
    var f = try env.dir.createFile(io, "log", .{});
    defer f.close(io);
    f.writePositionalAll(io, "record", 0) catch {};
}

test "directed: a rule's chance is a target, and the flip that takes it reaches it" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.faults.io_error_ppm = 0;
    o.iterations = 4;
    o.targets_report = &report;
    try tardis.check(gpa, ruleChance, o);
    try testing.expect(report.has(.reached, .write, "/log", .{ .kind = .fault, .class = .rule }));
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
}

test "directed: keeping going, a failure is logged once, and its run's children are not tried" {
    var log: tardis.FailureLog = .{};
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.keep_going = &log;
    o.targets_report = &report;
    try testing.expectError(error.Lost, tardis.check(gpa, spareLog, o));
    try testing.expectEqual(@as(u32, 1), log.failures());
    try testing.expectEqual(@as(u32, 3), report.flips);
}

/// A datagram received with a timeout (a batch), then a file written
/// through `operate`, as the receive was not.
fn echoThenWrite(env: *Env) !void {
    try echo(env);
    const io = env.io;
    var f = try env.dir.createFile(io, "after", .{});
    defer f.close(io);
    var buf: [16]u8 = undefined;
    var w = f.writerStreaming(io, &buf);
    w.interface.writeAll("x") catch {};
    w.interface.flush() catch {};
}

test "directed: a receive in a batch is left out, and lends its site to nothing after it" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.faults.io_error_ppm = 1;
    o.iterations = 6;
    o.targets_report = &report;
    try tardis.check(gpa, echoThenWrite, o);
    try testing.expect(report.has(.reached, .write, "/after", io_error));
    for (report.list()) |*t| try testing.expect(t.kind != .recv);
    try testing.expect(report.dropped > 0);
}

/// A write, more keyed draws than the domain log holds, then a write.
fn manyDraws(env: *Env) !void {
    const io = env.io;
    var early = try env.dir.createFile(io, "early", .{});
    early.writePositionalAll(io, "x", 0) catch {};
    early.close(io);
    for (0..70_000) |_| _ = try env.fuzz(u8);
    var f = try env.dir.createFile(io, "late", .{});
    defer f.close(io);
    f.writePositionalAll(io, "x", 0) catch {};
}

test "directed: an operation after the draws stop being logged is left out, and counted" {
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.faults.io_error_ppm = 500_000;
    o.iterations = 4;
    o.targets_report = &report;
    try tardis.check(gpa, manyDraws, o);
    try testing.expect(report.dropped > 0);
    try testing.expect(report.has(.reached, .write, "/early", io_error));
    for (report.list()) |*t| {
        try testing.expect(t.outcome.kind != .failed);
        try testing.expect(!std.mem.eql(u8, t.path() orelse "", "/late"));
    }
}
