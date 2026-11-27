//! A crash at a file operation the simulator draws (`Env.crashAt`).

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const tardis = @import("../root.zig");
const Env = tardis.Env;

/// File operations the workload finished, in the last run.
var finished_ops: u32 = 0;
/// Runs that crashed, and runs, in the last check.
var crashed_runs: u32 = 0;
var runs: u32 = 0;

/// Appends ten 4-byte records to `log`, each written and then synced: two
/// file operations per record, after the open.
fn workload(env: *Env) Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "log", .{ .truncate = false }) catch return;
    defer f.close(io);
    finished_ops += 1;
    var i: u32 = 0;
    while (i < 10) : (i += 1) {
        const rec = [4]u8{ 'r', 'e', 'c', '0' + @as(u8, @intCast(i)) };
        f.writePositionalAll(io, &rec, i * 4) catch return;
        finished_ops += 1;
        f.sync(io) catch return;
        finished_ops += 1;
    }
}

/// The body: arms the crash, runs the workload on a task, waits for it,
/// and then checks what survived.
fn crashesAtDrawnOp(env: *Env, at: Env.CrashAt) !void {
    finished_ops = 0;
    runs += 1;
    env.crashAt(at);
    var group: Io.Group = .init;
    try group.concurrent(env.io, workload, .{env});
    try group.await(env.io);
    if (env.crashCount() == 0) {
        try env.always("no crash, every record", finished_ops == 21);
        return;
    }
    crashed_runs += 1;
    try env.always("the crash came, so the armed one is spent", !env.crashArmed());
    // Every synced record survives, in order.
    var buf: [64]u8 = undefined;
    const got = env.dir.readFile(env.io, "log", &buf) catch |err| switch (err) {
        error.FileNotFound => &buf[0..0].*,
        else => return err,
    };
    const synced = if (finished_ops == 0) 0 else (finished_ops - 1) / 2;
    try env.always("synced records survive", got.len >= synced * 4);
    // Those are whole and in order; an unsynced one after them may be
    // torn by a power loss, as ext4 allows.
    var k: usize = 0;
    while (k < synced * 4) : (k += 4) {
        try env.always("synced records are whole and in order", got[k] == 'r' and got[k + 3] == '0' + @as(u8, @intCast(k / 4)));
    }
}

fn drawn(env: *Env) !void {
    try crashesAtDrawnOp(env, .{ .within = 30 });
}

test "crashAt: the node crashes at a drawn file operation, the body goes on, and what was synced survives" {
    crashed_runs = 0;
    runs = 0;
    try tardis.check(testing.allocator, drawn, .{ .iterations = 60, .personas = &.{.linux_ext4} });
    // 21 operations in all, a crash drawn among the first 30: most runs crash.
    try testing.expect(crashed_runs > runs / 3);
    try testing.expect(crashed_runs < runs);
}

fn exact(env: *Env) !void {
    try crashesAtDrawnOp(env, .{ .after_file_ops = 5, .mode = .power_loss });
    try env.always("five operations, then the crash", env.crashCount() == 1 and finished_ops == 5);
}

test "crashAt: after_file_ops crashes as that operation begins, in the task making it" {
    // An operation is a call to the `Io`: a short write splits one
    // `writePositionalAll` into two, so it is off here for an exact count.
    try tardis.check(testing.allocator, exact, .{ .iterations = 10, .personas = &.{.linux_ext4}, .faults = .{ .short_io_ppm = 0 } });
}

fn bodyOpsDoNotCount(env: *Env) !void {
    env.crashAt(.{ .after_file_ops = 0 });
    // The body's own operations: no crash.
    var f = try env.dir.createFile(env.io, "body", .{});
    try f.writePositionalAll(env.io, "x", 0);
    try f.sync(env.io);
    f.close(env.io);
    try env.always("the body is not crashed", env.crashCount() == 0 and env.crashArmed());
    // The workload's first one is.
    var group: Io.Group = .init;
    try group.concurrent(env.io, workload, .{env});
    try group.await(env.io);
    try env.always("the workload is", env.crashCount() == 1 and finished_ops == 0);
}

test "crashAt: the body's own file operations are not counted" {
    finished_ops = 0;
    try tardis.check(testing.allocator, bodyOpsDoNotCount, .{ .iterations = 5 });
}

/// Writes a record without syncing it, and expects it after the crash: a
/// bug the crash finds, which shrinks and replays.
fn unsyncedWrite(env: *Env) Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "data", .{}) catch return;
    defer f.close(io);
    f.writePositionalAll(io, "committed", 0) catch return;
    finished_ops = 1;
    // The "commit" is acknowledged here, without a sync.
    f.writePositionalAll(io, "!", 9) catch return;
}

fn trustsUnsynced(env: *Env) !void {
    finished_ops = 0;
    env.crashAt(.{ .within = 4 });
    var group: Io.Group = .init;
    try group.concurrent(env.io, unsyncedWrite, .{env});
    try group.await(env.io);
    if (finished_ops == 0) return;
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "data", &buf) catch "";
    try env.always("an acknowledged write survives", std.mem.startsWith(u8, got, "committed"));
}

test "crashAt: a crash finds an unsynced write, and the failure shrinks and replays" {
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, trustsUnsynced, .{
        .iterations = 100,
        .personas = &.{.linux_ext4},
        .report = false,
        .shrink_report = &report,
    }));
    try testing.expect(report.shrunk);
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, trustsUnsynced, .{
        .replay = report.token(),
        .report = false,
        .shrink = false,
    }));
}

var locked = false;

/// Takes an exclusive lock on `l`, holds it a while, then writes: the
/// crash comes at the write.
fn lockHolder(env: *Env) Io.Cancelable!void {
    const io = env.io;
    var f = env.dir.createFile(io, "l", .{ .truncate = false }) catch return;
    defer f.close(io);
    f.lock(io, .exclusive) catch return;
    locked = true;
    io.sleep(.fromMilliseconds(10), .awake) catch return;
    f.writePositionalAll(io, "x", 0) catch return;
}

fn waitsForTheLock(env: *Env) !void {
    locked = false;
    env.crashAt(.{ .after_file_ops = 1, .mode = .process_crash });
    var g: Io.Group = .init;
    try g.concurrent(env.io, lockHolder, .{env});
    while (!locked) try env.io.sleep(.fromMilliseconds(1), .awake);
    var f = try env.dir.openFile(env.io, "l", .{ .mode = .read_write });
    // Blocks until the crash, which closes the node's files: the holder's,
    // and this one too, as `crashAndReboot` does, so the lock call wakes
    // and fails instead of waiting for ever.
    const got = if (f.lock(env.io, .exclusive)) |_| true else |_| false;
    f.close(env.io);
    try env.always("the waiter woke, with its handle gone", !got);
    try g.await(env.io);
    try env.always("crashed", env.crashCount() == 1);
}

test "crashAt: a body waiting for a lock the crashed node held gets it" {
    try tardis.check(testing.allocator, waitsForTheLock, .{ .iterations = 5, .faults = .{ .short_io_ppm = 0 } });
}

fn armsInSetup(env: *Env) !void {
    env.crashAt(.{ .after_file_ops = 0 });
}

fn crashesAfterSetup(env: *Env) !void {
    var group: Io.Group = .init;
    try group.concurrent(env.io, workload, .{env});
    try group.await(env.io);
    try env.always("the crash setup armed comes in every run", env.crashCount() == 1);
}

test "crashAt: a crash armed in setup comes in every run (no warm snapshot holds it)" {
    try tardis.check(testing.allocator, crashesAfterSetup, .{ .iterations = 40, .setup = armsInSetup });
}

fn holdsMemoryAcrossTheCrash(env: *Env) !void {
    // The body's own memory, on node 0's heap: the crash of node 0 must not
    // take it back while the body holds it.
    const buf = try env.allocator.alloc(u8, 64);
    defer env.allocator.free(buf);
    @memset(buf, 'Q');
    env.crashAt(.{ .after_file_ops = 2 });
    var group: Io.Group = .init;
    try group.concurrent(env.io, workload, .{env});
    try group.await(env.io);
    try env.always("crashed", env.crashCount() == 1);
    const again = try env.allocator.alloc(u8, 64);
    defer env.allocator.free(again);
    @memset(again, 'Z');
    try env.always("a new block is not the one the body holds", again.ptr != buf.ptr);
    try env.always("and the body's is as it left it", std.mem.allEqual(u8, buf, 'Q'));
}

test "crashAt: a crash of the body's node leaves the body's memory alone" {
    try tardis.check(testing.allocator, holdsMemoryAcrossTheCrash, .{ .iterations = 10, .faults = .{ .short_io_ppm = 0 } });
}

/// A dropped task's memory, from a heap the body lives on.
fn allocatesThenWrites(env: *Env) Io.Cancelable!void {
    _ = env.allocator.alloc(u8, 32) catch return;
    workload(env) catch {};
}

fn droppedTaskHoldsMemory(env: *Env) !void {
    env.crashAt(.{ .after_file_ops = 1 });
    var group: Io.Group = .init;
    try group.concurrent(env.io, allocatesThenWrites, .{env});
    try group.await(env.io);
    try env.always("crashed", env.crashCount() == 1);
}

test "crashAt: what a dropped task held on the body's heap is not a leak" {
    try tardis.check(testing.allocator, droppedTaskHoldsMemory, .{ .iterations = 5, .faults = .{ .short_io_ppm = 0 } });
}

var other_node_done = false;

fn otherNodeWork(env: *Env) !void {
    // A task of node 1: `env.dir` is that node's file system.
    var f = try env.dir.createFile(env.io, "log", .{});
    defer f.close(env.io);
    var i: u32 = 0;
    while (i < 5) : (i += 1) try f.writePositionalAll(env.io, "rec!", i * 4);
    other_node_done = true;
}

fn crashesAnotherNode(env: *Env) !void {
    other_node_done = false;
    env.crashAt(.{ .after_file_ops = 2, .node = 1 });
    try env.spawnOn(1, otherNodeWork, .{env});
    while (!other_node_done and env.crashCount() == 0) try env.io.sleep(.fromMilliseconds(1), .awake);
    try env.always("node 1 crashed in the middle of its work", env.crashCount() == 1 and !other_node_done);
}

test "crashAt: .node crashes another node, as a spawnOn task of it works" {
    try tardis.check(testing.allocator, crashesAnotherNode, .{ .iterations = 5, .nodes = 2, .faults = .{ .short_io_ppm = 0 } });
}
