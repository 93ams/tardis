//! Determinism tests (plan §3, §10 tier 3).
//!
//! The golden hash pins the decision sequence and trace encoding of one
//! scenario: it must be identical in Debug and Release builds and on every
//! host. If it changes on purpose (trace format or Decider change), update
//! the constant and say in the CHANGELOG entry that existing seeds change
//! (docs/stability.md; replay tokens carry no version, and
//! `scripts/release.sh` warns when this constant changed unannounced).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;

fn work(io: Io, mutex: *Io.Mutex, dir: Io.Dir, id: u8) !void {
    const name: [6]u8 = .{ 'f', 'i', 'l', 'e', '-', '0' + id };
    try mutex.lock(io);
    defer mutex.unlock(io);
    var f = try dir.createFile(io, &name, .{});
    defer f.close(io);
    try f.writePositionalAll(io, &name, 0);
    try f.sync(io);
}

fn worker(io: Io, mutex: *Io.Mutex, dir: Io.Dir, id: u8, failed: *bool) Io.Cancelable!void {
    work(io, mutex, dir, id) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => failed.* = true,
    };
}

fn scenario(env: *tardis.Env) !void {
    var mutex: Io.Mutex = .init;
    var group: Io.Group = .init;
    var failed = false;
    var i: u8 = 0;
    while (i < 3) : (i += 1) try group.concurrent(env.io, worker, .{ env.io, &mutex, env.dir, i, &failed });
    try group.await(env.io);
    try testing.expect(!failed);
    var buf: [8]u8 = undefined;
    env.io.random(&buf);
    try env.crashAndReboot(.power_loss);
    _ = try env.dir.statFile(env.io, "file-0", .{});
}

/// Recorded on x86_64-windows Debug; must match every build mode and host.
/// Changed once, deliberately, in M3: decisions became key-addressed and
/// crash decisions were phrased so that 0 means "survives".
const golden_hash: u64 = 0xb990de4b5df96b20;

test "trace hash is reproducible" {
    const a = try tardis.traceHash(testing.allocator, scenario, 42, .linux_ext4, .{});
    const b = try tardis.traceHash(testing.allocator, scenario, 42, .linux_ext4, .{});
    try testing.expectEqual(a, b);
}

test "golden trace hash (cross-build, cross-host)" {
    const h = try tardis.traceHash(testing.allocator, scenario, 42, .linux_ext4, .{});
    if (h != golden_hash) {
        std.debug.print("golden trace hash changed: got 0x{x}, expected 0x{x}\n", .{ h, golden_hash });
        return error.GoldenHashMismatch;
    }
}

/// Set up once in the life of the process, as a C library's tables are.
var set_up_once = false;

fn onceOnly(env: *tardis.Env) !void {
    if (!set_up_once) {
        set_up_once = true;
        var f = try env.dir.createFile(env.io, "set-up-once", .{});
        f.close(env.io);
    }
    var buf: [4]u8 = undefined;
    env.io.random(&buf);
}

fn sometimesAtSeedZero(env: *tardis.Env) !void {
    env.sometimes("only the seed the prime run uses", env.seed == 0);
}

test "Options.prime: work done once in the life of the process does not make the first run differ" {
    const gpa = testing.allocator;
    // Without it, the first run of the process is not the second.
    set_up_once = false;
    const first = try tardis.traceHash(gpa, onceOnly, 7, .linux_ext4, .{});
    const second = try tardis.traceHash(gpa, onceOnly, 7, .linux_ext4, .{});
    try testing.expect(first != second);
    // With it, it is: the once-only work is done in a run thrown away.
    set_up_once = false;
    const primed = try tardis.traceHash(gpa, onceOnly, 7, .linux_ext4, .{ .prime = true });
    try testing.expectEqual(second, primed);
    try testing.expectEqual(primed, try tardis.traceHash(gpa, onceOnly, 7, .linux_ext4, .{ .prime = true }));
    // And `check` passes, which re-runs its first seed and compares.
    set_up_once = false;
    try tardis.check(gpa, onceOnly, .{ .iterations = 3, .prime = true });
    // The run thrown away counts for nothing: what only it reached with
    // `sometimes` is still never reached.
    try testing.expectError(error.SometimesNeverTrue, tardis.check(gpa, sometimesAtSeedZero, .{ .iterations = 3, .prime = true, .report = false }));
}

// ---------------------------------------------------------------------------
// `exhaustive` speaks only of executions it ran (revisions 173, 174, 176)

const quiet: tardis.Options = .{ .swarm = false, .preempt_ppm = 0, .async_inline_ppm = 0, .report = false };

fn boolThenRaw(env: *tardis.Env) !void {
    _ = try env.fuzz(bool);
    _ = try env.fuzz(u64);
}

test "exhaustive: a raw draw right after the window makes the result depth-bounded" {
    // With room for every draw, the raw one is inside and not enumerable.
    const wide = try tardis.exhaustive(testing.allocator, boolThenRaw, quiet, .{ .depth_max = 16 });
    try testing.expect(wide.unenumerated > 0 and !wide.complete and !wide.depth_bounded);
    // A window that ends just before it: the raw draw took its benign
    // value, which `depth_bounded` must say (it used to be false).
    const tight = try tardis.exhaustive(testing.allocator, boolThenRaw, quiet, .{ .depth_max = @intCast(wide.depth_seen) });
    try testing.expectEqual(@as(?anyerror, null), tight.failure);
    try testing.expectEqual(@as(u32, 0), tight.unenumerated);
    try testing.expect(tight.complete and tight.depth_bounded);
}

var executions_seen: u32 = 0;

/// Behaves differently in its second execution: state kept across them.
fn forgetful(env: *tardis.Env) !void {
    executions_seen += 1;
    if (executions_seen == 2) _ = try env.fuzz(u8);
    _ = try env.fuzz(bool);
}

test "exhaustive: a child that does not make its parent's first decisions again is NonDeterministic" {
    executions_seen = 0;
    var o = quiet;
    o.determinism_check_every = 0;
    const r = try tardis.exhaustive(testing.allocator, forgetful, o, .{ .depth_max = 16 });
    try testing.expectEqual(@as(?anyerror, error.NonDeterministic), r.failure);
    try testing.expectEqual(@as(u32, 2), r.executions);
}

/// Writes a file in every other execution: the re-run's trace differs.
fn flipFlop(env: *tardis.Env) !void {
    executions_seen += 1;
    if (executions_seen % 2 == 0) {
        var f = try env.dir.createFile(env.io, "x", .{});
        f.close(env.io);
    }
}

test "exhaustive: a sampled re-run with another trace is NonDeterministic" {
    executions_seen = 0;
    var o = quiet;
    o.determinism_check_every = 1;
    const r = try tardis.exhaustive(testing.allocator, flipFlop, o, .{ .depth_max = 16 });
    try testing.expectEqual(@as(?anyerror, error.NonDeterministic), r.failure);
}

fn undecided(env: *tardis.Env) !void {
    if (try env.fuzz(bool)) return error.LinearizabilityUnknown;
}

test "exhaustive: an oracle out of budget is inconclusive, not a failure, and the result not complete" {
    const r = try tardis.exhaustive(testing.allocator, undecided, quiet, .{ .depth_max = 16 });
    try testing.expectEqual(@as(?anyerror, null), r.failure);
    try testing.expectEqual(@as(u32, 1), r.inconclusive);
    try testing.expectEqual(@as(?anyerror, error.LinearizabilityUnknown), r.inconclusive_error);
    try testing.expect(r.inconclusiveToken().len > 0);
    try testing.expect(!r.complete);
}

var prime_done = false;

/// Does once-only work on its first run, which `Options.prime` throws away.
fn onceThenBool(env: *tardis.Env) !void {
    if (!prime_done) {
        prime_done = true;
        _ = try env.fuzz(u8);
    }
    _ = try env.fuzz(bool);
}

test "exhaustive: the prime run's draws are not the first execution's" {
    prime_done = false;
    var o = quiet;
    o.prime = true;
    const r = try tardis.exhaustive(testing.allocator, onceThenBool, o, .{ .depth_max = 16 });
    try testing.expectEqual(@as(?anyerror, null), r.failure);
    try testing.expect(r.complete);
    try testing.expectEqual(@as(u32, 2), r.executions);
}
