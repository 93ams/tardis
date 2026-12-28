//! Directed exploration (plan4.md P0 to P2 and P5, revisions 197 and 200).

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

/// No fault but the crash, and runs whose own crash comes early: a config
/// file replaced by writing a new one and renaming it over the old.
const crashes: tardis.Options = blk: {
    var o = rare;
    o.faults.io_error_ppm = 0;
    o.personas = &.{.linux_ext4};
    break :blk o;
};

fn crashOutcome(survival: tardis.CrashSurvival, nth: u16, before: u8) tardis.TargetOutcome {
    return .{ .kind = .crash, .survival = survival, .nth = nth, .crashes = before };
}

const Work = fn (*Env) std.Io.Cancelable!void;

/// Runs `work` on a task until it ends or the crash does it.
fn runWork(env: *Env, comptime work: Work) !void {
    var g: std.Io.Group = .init;
    try g.concurrent(env.io, work, .{env});
    try g.await(env.io);
}

var acknowledged: u32 = 0;

/// Six records, each written and synced but the last, which is
/// acknowledged without its sync.
fn sixRecords(env: *Env) std.Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "log", .{}) catch return;
    defer f.close(io);
    f.sync(io) catch return;
    for (0..6) |i| {
        f.writePositionalAll(io, "rec!", i * 4) catch return;
        if (i < 5) f.sync(io) catch return;
        acknowledged = @intCast(i + 1);
    }
    env.dir.deleteFile(io, "none") catch return;
}

fn losesTheLast(env: *Env) !void {
    acknowledged = 0;
    // 14 operations: the delete is the only one after the sixth write.
    env.crashAt(.{ .within = 1000 });
    try runWork(env, sixRecords);
    if (env.crashCount() == 0) return;
    if (acknowledged == 0) return;
    var buf: [64]u8 = undefined;
    const got = env.dir.readFile(env.io, "log", &buf) catch return error.Lost;
    if (got.len < acknowledged * 4) return error.Lost;
    for (got[0 .. acknowledged * 4], 0..) |c, i| if (c != "rec!"[i % 4]) return error.Lost;
}

test "directed: a crash at the one operation that loses a record is found and replays" {
    // The crash must come at one operation in a thousand, as a power loss.
    try tardis.check(gpa, losesTheLast, crashes);
    var shrunk: tardis.ShrinkReport = .{};
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.shrink_report = &shrunk;
    o.targets_report = &report;
    try testing.expectError(error.Lost, tardis.check(gpa, losesTheLast, o));
    try testing.expect(report.has(.reached, .delete, "/none", crashOutcome(.lost, 1, 0)));
    try testing.expectError(error.Lost, tardis.check(gpa, losesTheLast, with(crashes, "replay", @as(?[]const u8, shrunk.token()))));
}

/// The new file is not synced before the rename: a power loss can keep the
/// name and lose the data.
fn replaceUnsynced(env: *Env) std.Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "new", .{}) catch return;
    f.writePositionalAll(io, "fresh", 0) catch {};
    f.close(io);
    env.dir.rename("new", env.dir, "config", io) catch return;
    env.dir.deleteFile(io, "none") catch return;
}

var left_empty: u32 = 0;

fn replaces(env: *Env) !void {
    env.crashAt(.{ .within = 100 });
    try runWork(env, replaceUnsynced);
    if (env.crashCount() == 0) return;
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "config", &buf) catch return;
    if (!std.mem.eql(u8, got, "fresh")) left_empty += 1;
}

test "directed: a crash point is reached with each thing a power loss can leave there" {
    left_empty = 0;
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 60;
    o.determinism_check_every = 1;
    o.targets_report = &report;
    try tardis.check(gpa, replaces, o);
    // Nothing is unsynced before the first operation.
    try testing.expect(report.has(.reached, .create, "/new", crashOutcome(.clean, 1, 0)));
    for ([_]tardis.CrashSurvival{ .lost, .names_only, .kept, .process }) |s|
        try testing.expect(report.has(.reached, .delete, "/none", crashOutcome(s, 1, 0)));
    // Without its name the new file's data is lost too.
    for (report.list()) |*t| try testing.expect(t.outcome.kind != .crash or t.outcome.survival != .data_only);
    // The write: a new name, no data yet.
    for ([_]tardis.CrashSurvival{ .lost, .kept, .process }) |s|
        try testing.expect(report.has(.reached, .write, "/new", crashOutcome(s, 1, 0)));
    try testing.expect(!report.has(.reached, .write, "/new", crashOutcome(.names_only, 1, 0)));
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached + report.dropped);
    // The renamed file whose data was lost was met.
    try testing.expect(left_empty > 0);
}

/// The body's own crash, with a name and data unsynced; then recovery on a
/// task, which an armed crash may cut short in its turn.
fn recovers(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "a", .{});
    try f.writePositionalAll(io, "data", 0);
    f.close(io);
    try env.crashAndReboot(.power_loss);
    env.crashAt(.{ .within = 50, .mode = .power_loss });
    try runWork(env, replaceUnsynced);
}

test "directed: what the body's crash leaves is a target, and so is a crash in the recovery after it" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 60;
    o.targets_report = &report;
    try tardis.check(gpa, recovers, o);
    for ([_]tardis.CrashSurvival{ .lost, .names_only, .kept }) |s|
        try testing.expect(report.has(.reached, null, null, crashOutcome(s, 0, 0)));
    try testing.expect(report.has(.reached, .delete, "/none", crashOutcome(.names_only, 1, 1)));
    // The mode was given: no process crash.
    for (report.list()) |*t| try testing.expect(t.outcome.kind != .crash or t.outcome.survival != .process);
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
}

fn crashGiven(env: *Env) !void {
    env.crashAt(.{ .after_file_ops = 1, .mode = .process_crash });
    try runWork(env, replaceUnsynced);
}

test "directed: a crash whose place was given comes nowhere else" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 5;
    o.targets_report = &report;
    try tardis.check(gpa, crashGiven, o);
    try testing.expect(report.has(.reached, .write, "/new", crashOutcome(.process, 1, 0)));
    try testing.expectEqual(@as(u32, 0), report.open + report.flips);
}

fn crashesInSetup(env: *Env) !void {
    env.crashAt(.{ .within = 100, .mode = .power_loss });
}

fn worksAfterSetup(env: *Env) !void {
    try runWork(env, replaceUnsynced);
}

test "directed: a crash armed in setup is steered as one armed in the body" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.setup = crashesInSetup;
    o.iterations = 60;
    o.targets_report = &report;
    try tardis.check(gpa, worksAfterSetup, o);
    try testing.expect(report.has(.reached, .delete, "/none", crashOutcome(.names_only, 1, 0)));
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
}

fn processWork(env: *Env) void {
    replaceUnsynced(env) catch {};
}

fn crashesProcess(env: *Env) !void {
    const p = try env.spawnProcess(1, processWork, .{env});
    env.crashAt(.{ .within = 50, .process = p });
    try env.io.sleep(.fromSeconds(1), .awake);
    try env.always("a process's crash is not its node's", env.crashCount() == 0);
}

test "directed: a process's own crash is a target at each of its operations, a process crash alone" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.nodes = 2;
    // A killed process's exit closes its descriptors (system-call mode),
    // not what it opened through `env.io`.
    o.leak_check = false;
    o.iterations = 30;
    o.targets_report = &report;
    try tardis.check(gpa, crashesProcess, o);
    const p = 1; // the first process started
    try testing.expect(report.has(.reached, .create, "/new", .{ .kind = .crash, .nth = 1, .process = p }));
    try testing.expect(report.has(.reached, .delete, "/none", .{ .kind = .crash, .nth = 1, .process = p }));
    for (report.list()) |*t| if (t.outcome.kind == .crash) {
        try testing.expectEqual(tardis.CrashSurvival.process, t.outcome.survival);
        try testing.expectEqual(@as(u8, 1), t.node);
    };
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached + report.dropped);
}

/// Every node goes down at once, each with a file unsynced.
fn crashesNodes(env: *Env) !void {
    for (0..2) |n| try env.spawnOn(@intCast(n), processWork, .{env});
    try env.io.sleep(.fromSeconds(1), .awake);
    try env.crashAndReboot(.power_loss);
}

test "directed: when every node crashes, what each keeps is its own target" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.nodes = 2;
    o.iterations = 30;
    o.targets_report = &report;
    try tardis.check(gpa, crashesNodes, o);
    var lost: [2]u32 = .{ 0, 0 };
    for (report.list()) |*t| {
        if (t.kind == null and t.status == .reached and t.outcome.survival == .lost) lost[t.node] += 1;
    }
    try testing.expectEqual([2]u32{ 1, 1 }, lost);
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
}

/// Replaces a synced config with a file it did not sync. With the name
/// kept, zfs keeps the data too; ext4 and xfs may lose it, and xfs the length.
fn replaceSynced(env: *Env) std.Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "config", .{}) catch return;
    f.writePositionalAll(io, "old", 0) catch {};
    f.sync(io) catch {};
    f.close(io);
    return replaceUnsynced(env);
}

fn neverEmpty(env: *Env) !void {
    env.crashAt(.{ .within = 100 });
    try runWork(env, replaceSynced);
    if (env.crashCount() == 0) return;
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "config", &buf) catch return;
    if (env.sim.vfs.persona == .linux_xfs and !std.mem.eql(u8, got, "old") and !std.mem.eql(u8, got, "fresh")) left_empty += 1;
}

test "directed: what a crash can leave is asked of each persona, and what it cannot is no target" {
    left_empty = 0;
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.personas = &.{ .linux_ext4, .freebsd_zfs, .linux_xfs };
    o.iterations = 100;
    o.targets_report = &report;
    try tardis.check(gpa, neverEmpty, o);
    var names_only: u32 = 0;
    for (report.list()) |*t| if (t.kind == .delete and t.outcome.kind == .crash and t.outcome.survival == .names_only) {
        names_only += 1;
        try testing.expectEqual(tardis.TargetStatus.reached, t.status);
        try testing.expect(t.persona.? != .freebsd_zfs);
    };
    try testing.expectEqual(@as(u32, 2), names_only);
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
    try testing.expect(left_empty > 0);
}

/// Synced, written over, and lost by the body's crash.
fn overwrites(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "a", .{});
    try f.writePositionalAll(io, "aaaa", 0);
    try f.sync(io);
    try f.writePositionalAll(io, "bbbb", 0);
    f.close(io);
    try env.crashAndReboot(.power_loss);
}

test "directed: four bytes in one sector are kept or lost, not lost in part; a deleted file's are not at risk" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 60;
    o.targets_report = &report;
    try tardis.check(gpa, overwrites, o);
    try testing.expect(report.has(.reached, null, null, crashOutcome(.kept, 0, 0)));
    try testing.expect(report.has(.reached, null, null, crashOutcome(.lost, 0, 0)));
    try testing.expect(!report.has(.reached, null, null, crashOutcome(.part, 0, 0)));
    report = .{};
    try tardis.check(gpa, deletesDirty, o);
    try testing.expect(!report.has(.reached, null, null, crashOutcome(.names_only, 0, 0)));
    try testing.expect(report.has(.reached, null, null, crashOutcome(.data_only, 0, 0)));
    try testing.expectEqual(@as(u32, 0), report.open + report.not_reached);
}

/// The delete kept takes the file; lost, the file's new data may survive.
fn deletesDirty(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "a", .{});
    try f.writePositionalAll(io, "aaaa", 0);
    try f.sync(io);
    try f.writePositionalAll(io, "bbbb", 0);
    f.close(io);
    try env.dir.deleteFile(io, "a");
    try env.crashAndReboot(.power_loss);
}

/// An operation whose path is too long for the call recorder.
fn deepWork(env: *Env) std.Io.Cancelable!void {
    const io = env.io;
    var dir = env.dir;
    const name: [50]u8 = @splat('d');
    for (0..6) |_| {
        dir.createDir(io, &name, .default_dir) catch return;
        dir = dir.openDir(io, &name, .{}) catch return;
    }
    var f = dir.createFile(io, "deep", .{}) catch return;
    env.crashAt(.{ .after_file_ops = 0, .mode = .power_loss });
    f.writePositionalAll(io, "x", 0) catch return;
}

fn crashesDeep(env: *Env) !void {
    try runWork(env, deepWork);
    try env.always("crashed", env.crashCount() == 1);
}

test "directed: a crash at an operation that has no site is counted as left out, not as the test's" {
    var report: tardis.TargetsReport = .{};
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 4;
    o.targets_report = &report;
    try tardis.check(gpa, crashesDeep, o);
    try testing.expect(report.dropped > 0);
    for (report.list()) |*t| try testing.expect(t.outcome.kind != .crash);
}

var fifth_sync = false;

fn syncsTen(env: *Env) std.Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "log", .{}) catch return;
    defer f.close(io);
    for (0..10) |i| {
        f.writePositionalAll(io, "rec!", i * 4) catch return;
        fifth_sync = i == 4;
        f.sync(io) catch return;
        fifth_sync = false;
    }
}

fn failsAtTheFifth(env: *Env) !void {
    fifth_sync = false;
    env.crashAt(.{ .within = 5000 });
    try runWork(env, syncsTen);
    if (env.crashCount() > 0 and fifth_sync) return error.Fifth;
}

test "directed: a crash at a later operation of a site is a target of its own" {
    var o = with(crashes, "explore", tardis.Explore.directed);
    o.iterations = 100;
    try testing.expectError(error.Fifth, tardis.check(gpa, failsAtTheFifth, o));
}

test "directed: a priming run is not taken for the first run's" {
    // Primed, it does what the campaign's runs do not.
    const S = struct {
        var runs: u32 = 0;
        fn body(env: *Env) !void {
            runs += 1;
            if (runs == 1) env.dir.createDir(env.io, "primed", .default_dir) catch {};
            var f = try env.dir.createFile(env.io, "log", .{});
            f.close(env.io);
        }
    };
    var report: tardis.TargetsReport = .{};
    var o = with(rare, "explore", tardis.Explore.directed);
    o.prime = true;
    o.targets_report = &report;
    S.runs = 0;
    try tardis.check(gpa, S.body, o);
    try testing.expect(report.has(.reached, .create, "/log", .{ .kind = .ok }));
    for (report.list()) |*t| try testing.expect(t.kind != .mkdir);
}
