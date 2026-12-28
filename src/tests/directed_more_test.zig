//! Directed exploration: pairs, call sites by line, and what one campaign
//! keeps for the next (`plan5.md` item 16; revision 222).

const std = @import("std");
const tardis = @import("../root.zig");
const testing = std.testing;
const Env = tardis.Env;
const gpa = testing.allocator;

/// A fault in a million: a campaign of random runs meets none.
fn rare(iterations: u32) tardis.Options {
    return .{
        .iterations = iterations,
        .swarm = false,
        .explore = .directed,
        .faults = .{
            .io_error_ppm = 1,
            .short_io_ppm = 0,
            .spurious_wakeup_ppm = 0,
            .datagram_loss_ppm = 0,
            .datagram_duplicate_ppm = 0,
        },
        .report = false,
    };
}

const io_error: tardis.TargetOutcome = .{ .kind = .fault, .class = .io_error };

/// Two copies: either may fail, not both.
fn copies(env: *Env) !void {
    const io = env.io;
    var failed: u32 = 0;
    for ([_][]const u8{ "a", "b" }) |name| {
        env.dir.writeFile(io, .{ .sub_path = name, .data = "x" }) catch {
            failed += 1;
        };
    }
    if (failed == 2) return error.BothLost;
}

test "directed: a loss that needs two faults which each are handled is found by pairs" {
    var report: tardis.TargetsReport = .{};
    var o = rare(60);
    o.targets_report = &report;
    // Each fault is reached, none leads to the other: nothing is found.
    try tardis.check(gpa, copies, o);
    try testing.expectEqual(@as(u32, 0), report.open);
    try testing.expectEqual(@as(u32, 0), report.pairs.reached);
    o.directed.pairs = true;
    try testing.expectError(error.BothLost, tardis.check(gpa, copies, o));
    try testing.expect(report.pairs.reached > 0);
}

/// The same fault twice: the write is made again once.
fn retries(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "a", .{});
    defer f.close(io);
    for (0..2) |_| {
        f.writePositionalAll(io, "x", 0) catch continue;
        return;
    }
    return error.TwiceFailed;
}

test "directed: the same fault twice is a pair" {
    var o = rare(40);
    try tardis.check(gpa, retries, o);
    o.directed.pairs = true;
    try testing.expectError(error.TwiceFailed, tardis.check(gpa, retries, o));
}

test "directed: a target at a line of its own" {
    var report: tardis.TargetsReport = .{};
    var o = rare(40);
    o.targets_report = &report;
    // Two writes of the same file: one site, whose fault is reached at the
    // first and not looked for at the second.
    try tardis.check(gpa, twoLines, o);
    try testing.expect(report.has(.reached, .write, "/a", io_error));
    if (!std.debug.sys_can_stack_trace or std.debug.SelfInfo == void) return error.SkipZigTest;
    o.directed.lines = true;
    try testing.expectError(error.SecondLost, tardis.check(gpa, twoLines, o));
    var lines: [2]u32 = @splat(0);
    for (report.list()) |*t| {
        if (t.kind != .write or t.status != .reached or !std.meta.eql(t.outcome, io_error)) continue;
        try testing.expect(std.mem.endsWith(u8, t.file().?, "src/tests/directed_more_test.zig"));
        lines[if (lines[0] == 0) 0 else 1] = t.line;
    }
    try testing.expect(report.lines.asked and report.lines.places >= 2 and report.lines.lost == 0);
    std.mem.sort(u32, &lines, {}, std.sort.asc(u32));
    try testing.expectEqual(first_line, lines[0]);
    try testing.expectEqual(first_line + 1, lines[1]);
}

/// Where `twoLines` has its first write; the second is on the next line.
var first_line: u32 = 0;
fn twoLines(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "a", .{});
    defer f.close(io);
    first_line = @src().line + 1;
    f.writePositionalAll(io, "one", 0) catch return;
    f.writePositionalAll(io, "two", 3) catch return error.SecondLost;
}

fn kept(dir: []const u8, name: []const u8, iterations: u32, report: *tardis.TargetsReport) tardis.Options {
    var o = rare(iterations);
    o.corpus_dir = dir;
    o.corpus_name = name;
    o.targets_report = report;
    return o;
}

/// Eight writes, each to a file of its own.
fn many(env: *Env) !void {
    for (0..8) |i| {
        var name: [1]u8 = .{'a' + @as(u8, @intCast(i))};
        env.dir.writeFile(env.io, .{ .sub_path = &name, .data = "x" }) catch {};
    }
}

test "directed: a campaign goes on where the one before stopped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    // As one campaign would, in as many flips.
    var whole: tardis.TargetsReport = .{};
    var o = rare(100);
    o.targets_report = &whole;
    try tardis.check(gpa, many, o);
    try testing.expectEqual(@as(u32, 0), whole.open);

    var flips: u32 = 0;
    var fresh: u32 = 0;
    var last: tardis.TargetsReport = .{};
    for (0..100) |i| {
        var report: tardis.TargetsReport = .{};
        try tardis.check(gpa, many, kept(dir, "many", 3, &report));
        flips += report.flips;
        fresh += report.fresh;
        try testing.expectEqual(@as(u32, 3), report.flips + report.fresh);
        try testing.expectEqual(i > 0, report.again > 0);
        last = report;
        if (report.open == 0) break;
    }
    try testing.expectEqual(@as(u32, 0), last.open);
    try testing.expectEqual(whole.reached, last.reached);
    try testing.expectEqual(whole.flips, flips);
}

/// Starts the same way after a crash as the first time, where alone it can
/// do without its state.
fn restarts(env: *Env) !void {
    try start(env);
    env.crashAt(.{ .within = 1000, .mode = .power_loss });
    var g: std.Io.Group = .init;
    try g.concurrent(env.io, struct {
        fn f(e: *Env) std.Io.Cancelable!void {
            e.dir.writeFile(e.io, .{ .sub_path = "log", .data = "x" }) catch {};
        }
    }.f, .{env});
    try g.await(env.io);
    if (env.crashCount() > 0) try start(env);
}

fn start(env: *Env) !void {
    env.dir.writeFile(env.io, .{ .sub_path = "state", .data = "s" }) catch {
        if (env.crashCount() > 0) return error.Stuck;
    };
}

test "directed: a fault in the recovery that was reached before the crash is a pair with it" {
    var report: tardis.TargetsReport = .{};
    var o = rare(100);
    o.targets_report = &report;
    try tardis.check(gpa, restarts, o);
    try testing.expectEqual(@as(u32, 0), report.open);
    o.directed.pairs = true;
    try testing.expectError(error.Stuck, tardis.check(gpa, restarts, o));
}

test "directed: with another program the kept runs are made again, and so are their flips" {
    var d: directed.Directed = try .init(gpa, 1);
    defer d.deinit();
    var k: persist.Directed = .{ .program = 7, .campaign_seed = 3, .fresh = 11 };
    defer k.deinit(gpa);
    try k.runs.append(gpa, .{ .persona = .linux_ext4, .seed = 5, .iteration = 2 });
    try k.runs.append(gpa, .{ .persona = .windows_ntfs, .seed = 6, .iteration = 1 });
    const h = directed.Directed.runHash(0, 5, 2, &.{.{ .key = 9, .value = 1 }});
    try k.ran.append(gpa, h);
    // The same program: what was run is known. Another seed: fresh runs
    // begin at the first.
    try testing.expectEqual(@as(u32, 0), try d.load(&k, &.{.linux_ext4}, 7, 4));
    try testing.expect(d.ran.contains(h));
    const plan = (try d.next(0)).?;
    try testing.expectEqual(@as(u64, 5), plan.seed);
    try testing.expectEqual(@as(u32, 2), plan.iteration);
    try testing.expect(d.suiteOver());
    // It brought nothing new: it is dropped. The other persona's stays.
    try d.observe(0, 5, 2, &.{}, &.{}, &.{}, false, false);
    d.settle();
    try d.keep(0, 5, 2, &.{}, false);
    var after = try d.store(&k, &.{.linux_ext4}, 7, 4, 1);
    defer after.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), after.runs.items.len);
    try testing.expectEqual(tardis.Persona.windows_ntfs, after.runs.items[0].persona);

    var other: directed.Directed = try .init(gpa, 1);
    defer other.deinit();
    try testing.expectEqual(@as(u32, 11), try other.load(&k, &.{.linux_ext4}, 8, 3));
    try testing.expectEqual(@as(usize, 0), other.ran.count());
    // Not come to: it stays.
    var early = try other.store(&k, &.{.linux_ext4}, 8, 3, 11);
    defer early.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), early.runs.items.len);
}

const directed = @import("../search/directed.zig");
const persist = @import("../search/persist.zig");

test "directed: a run that failed is kept as a failure, and the campaign after it goes on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var report: tardis.TargetsReport = .{};
    var o = kept(dir, "copies", 60, &report);
    o.directed.pairs = true;
    try testing.expectError(error.BothLost, tardis.check(gpa, copies, o));
    // It fails at once, from the kept failure.
    try testing.expectError(error.BothLost, tardis.check(gpa, copies, o));
    // Repaired, it passes, and what was found is found again.
    try tardis.check(gpa, struct {
        fn f(env: *Env) !void {
            copies(env) catch {};
        }
    }.f, o);
    try testing.expect(report.again > 0);
    try testing.expect(report.pairs.reached > 0);
}

var call_line: u32 = 0;

fn byCall(env: *Env) !void {
    _ = env;
    if (comptime @import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        const fd: i32 = @intCast(linux.openat(linux.AT.FDCWD, "a", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600));
        defer _ = linux.close(fd);
        call_line = @src().line + 1;
        _ = linux.write(fd, "x", 1);
    }
}

test "system-call mode: a target of directed exploration is at the line of its call" {
    if (!tardis.syscallModeAvailable()) return error.SkipZigTest;
    var report: tardis.TargetsReport = .{};
    var o = rare(30);
    o.mode = .syscalls;
    o.targets_report = &report;
    o.directed.lines = true;
    try tardis.check(gpa, byCall, o);
    const at = for (report.list()) |*t| {
        if (t.kind == .write and t.status == .reached and std.meta.eql(t.outcome, io_error)) break t;
    } else return error.NoTarget;
    try testing.expectEqual(call_line, at.line);
}

/// One crash is armed, wherever it comes.
fn oneCrash(env: *Env) !void {
    env.crashAt(.{ .within = 50 });
    for (0..2) |_| {
        const crashes = env.crashCount();
        var g: std.Io.Group = .init;
        try g.concurrent(env.io, struct {
            fn f(e: *Env) std.Io.Cancelable!void {
                for (0..4) |i| {
                    e.dir.writeFile(e.io, .{ .sub_path = if (i % 2 == 0) "a" else "b", .data = "hello" }) catch {};
                }
            }
        }.f, .{env});
        try g.await(env.io);
        if (env.crashCount() == crashes) break;
    }
}

test "directed: a crash is no pair with itself elsewhere" {
    var report: tardis.TargetsReport = .{};
    var o = rare(1500);
    o.determinism_check_every = 0;
    o.directed.pairs = true;
    o.targets_report = &report;
    try tardis.check(gpa, oneCrash, o);
    try testing.expect(report.pairs.reached > 20);
    // What is open or was not reached is listed first.
    for (report.pairs.list()) |*p| {
        if (p.second == .target) try testing.expect(p.first.outcome.kind != .crash or p.second.target.outcome.kind != .crash);
    }
    // Every run there was to try was made.
    try testing.expectEqual(0, report.pairs.open);
}

test "directed: a campaign without pairs does not keep the next from trying them" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    defer gpa.free(dir);
    var report: tardis.TargetsReport = .{};
    for ([_]bool{ true, false, true, true }, 0..) |pairs, i| {
        var o = kept(dir, "many", 120, &report);
        o.directed.pairs = pairs;
        try tardis.check(gpa, many, o);
        try testing.expectEqual(pairs, report.pairs.reached > 0);
        if (i > 0) try testing.expect(report.again > 0);
    }
    // They are written in the order of their names.
    for (report.pairs.list()) |*p| if (p.second == .target) {
        try testing.expect(std.mem.order(u8, p.first.path().?, p.second.target.path().?) != .gt);
    };
    // All of them: any two of the eight writes.
    try testing.expect(report.pairs.reached >= 28);
    try testing.expectEqual(0, report.pairs.open);
}
