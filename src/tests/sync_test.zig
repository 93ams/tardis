//! Schedule coverage for `std.Io.Group` worker pools and for locks
//! (revision 187): the bugs that hide between two critical sections, which
//! std's uncontended lock keeps from the simulator and `tardis.sync`'s
//! locks show it.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;

const quiet: tardis.Options = .{ .iterations = 200, .report = false, .faults = .{ .io_error_ppm = 0 } };

// --- A value read in one critical section and written back in the next ---

fn Counter(comptime M: type) type {
    return struct {
        mutex: M = .init,
        value: u32 = 0,

        /// The bug: the lock is let go between the read and the write.
        fn bumpBroken(c: *@This(), io: Io) Io.Cancelable!void {
            try c.mutex.lock(io);
            const v = c.value;
            c.mutex.unlock(io);
            try c.mutex.lock(io);
            c.value = v + 1;
            c.mutex.unlock(io);
        }

        fn bump(c: *@This(), io: Io) Io.Cancelable!void {
            try c.mutex.lock(io);
            defer c.mutex.unlock(io);
            c.value += 1;
        }
    };
}

fn twoBumps(comptime M: type, comptime broken: bool) fn (*tardis.Env) anyerror!void {
    return struct {
        fn run(env: *tardis.Env) !void {
            const C = Counter(M);
            var c: C = .{};
            var group: Io.Group = .init;
            const f = if (broken) C.bumpBroken else C.bump;
            try group.concurrent(env.io, f, .{ &c, env.io });
            try group.concurrent(env.io, f, .{ &c, env.io });
            try group.await(env.io);
            try env.always("no lost update", c.value == 2);
        }
    }.run;
}

test "a lock let go between read and write: std.Io.Mutex hides it, sync.Mutex finds it" {
    // With std's lock nothing in the worker calls into the Io, so each
    // worker runs from start to end and the bug never shows.
    try tardis.check(testing.allocator, twoBumps(Io.Mutex, true), quiet);
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, twoBumps(tardis.sync.Mutex, true), quiet));
    try tardis.check(testing.allocator, twoBumps(tardis.sync.Mutex, false), quiet);
}

test "sync.point lets another task run between two plain steps" {
    const Body = struct {
        fn racy(io: Io, counter: *u32) void {
            const v = counter.*;
            tardis.sync.point(io);
            counter.* = v + 1;
        }
        fn run(env: *tardis.Env) !void {
            var counter: u32 = 0;
            var group: Io.Group = .init;
            try group.concurrent(env.io, racy, .{ env.io, &counter });
            try group.concurrent(env.io, racy, .{ env.io, &counter });
            try group.await(env.io);
            try env.always("no lost update", counter == 2);
        }
    };
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, Body.run, quiet));
}

test "sync locks are plain locks under an Io that is not simulated" {
    const io = testing.io;
    var m: tardis.sync.Mutex = .init;
    try m.lock(io);
    try testing.expect(!m.tryLock());
    m.unlock(io);
    m.lockUncancelable(io);
    m.unlock(io);
    var rl: tardis.sync.RwLock = .init;
    try rl.lockShared(io);
    try testing.expect(rl.tryLockShared(io));
    try testing.expect(!rl.tryLock(io));
    rl.unlockShared(io);
    rl.unlockShared(io);
    try testing.expect(rl.tryLock(io));
    rl.unlock(io);
    rl.lockSharedUncancelable(io);
    rl.unlockShared(io);
    rl.lockUncancelable(io);
    rl.unlock(io);
    tardis.sync.point(io);
}

// --- Io.RwLock ------------------------------------------------------------

/// Two words a writer changes together, and what the tasks saw.
const Pair = struct {
    lock: tardis.sync.RwLock = .init,
    a: u32 = 0,
    b: u32 = 0,
    readers_in: u32 = 0,
    writer_in: bool = false,
    torn: bool = false,
    exclusion_broken: bool = false,
    readers_together: bool = false,

    fn reader(p: *Pair, io: Io, rounds: u32) Io.Cancelable!void {
        var i: u32 = 0;
        while (i < rounds) : (i += 1) {
            try p.lock.lockShared(io);
            defer p.lock.unlockShared(io);
            if (p.writer_in) p.exclusion_broken = true;
            p.readers_in += 1;
            if (p.readers_in > 1) p.readers_together = true;
            const a = p.a;
            tardis.sync.point(io);
            if (a != p.b) p.torn = true;
            p.readers_in -= 1;
        }
    }

    fn writer(p: *Pair, io: Io, rounds: u32, comptime locked: bool) Io.Cancelable!void {
        var i: u32 = 0;
        while (i < rounds) : (i += 1) {
            if (locked) try p.lock.lock(io);
            defer if (locked) p.lock.unlock(io);
            if (locked and (p.writer_in or p.readers_in != 0)) p.exclusion_broken = true;
            if (locked) p.writer_in = true;
            p.a += 1;
            tardis.sync.point(io);
            p.b += 1;
            if (locked) p.writer_in = false;
        }
    }

    fn lockedWriter(p: *Pair, io: Io, rounds: u32) Io.Cancelable!void {
        return p.writer(io, rounds, true);
    }

    fn unlockedWriter(p: *Pair, io: Io, rounds: u32) Io.Cancelable!void {
        return p.writer(io, rounds, false);
    }
};

fn pairBody(comptime writer: anytype) fn (*tardis.Env) anyerror!void {
    return struct {
        fn run(env: *tardis.Env) !void {
            var p: Pair = .{};
            var group: Io.Group = .init;
            var i: u32 = 0;
            while (i < 3) : (i += 1) try group.concurrent(env.io, Pair.reader, .{ &p, env.io, 4 });
            i = 0;
            while (i < 2) : (i += 1) try group.concurrent(env.io, writer, .{ &p, env.io, 3 });
            try group.await(env.io);
            try env.always("a writer is alone, and no reader is in with one", !p.exclusion_broken);
            try env.always("no reader sees half of a write", !p.torn);
            try env.always("every write landed", p.a == 6 and p.b == 6);
            env.sometimes("two readers held the lock at once", p.readers_together);
        }
    }.run;
}

test "Io.RwLock: readers share, a writer excludes, under adversarial schedules" {
    try tardis.check(testing.allocator, pairBody(Pair.lockedWriter), quiet);
    var pct = quiet;
    pct.schedule = .pct;
    try tardis.check(testing.allocator, pairBody(Pair.lockedWriter), pct);
}

test "Io.RwLock: a writer that skips the lock is found" {
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, pairBody(Pair.unlockedWriter), quiet));
}

/// The upgrade bug: read under the shared lock, write under the exclusive
/// one, with the lock let go in between.
fn upgrade(io: Io, lock: *tardis.sync.RwLock, value: *u32) Io.Cancelable!void {
    try lock.lockShared(io);
    const v = value.*;
    lock.unlockShared(io);
    try lock.lock(io);
    defer lock.unlock(io);
    value.* = v + 1;
}

test "Io.RwLock: a shared read written back under the exclusive lock loses an update" {
    const Body = struct {
        fn run(env: *tardis.Env) !void {
            var lock: tardis.sync.RwLock = .init;
            var value: u32 = 0;
            var group: Io.Group = .init;
            try group.concurrent(env.io, upgrade, .{ env.io, &lock, &value });
            try group.concurrent(env.io, upgrade, .{ env.io, &lock, &value });
            try group.await(env.io);
            try env.always("no lost update", value == 2);
        }
    };
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, Body.run, quiet));
}

fn holdShared(io: Io, lock: *tardis.sync.RwLock, held: *u32) Io.Cancelable!void {
    try lock.lockShared(io);
    defer lock.unlockShared(io);
    held.* += 1;
    defer held.* -= 1;
    try io.sleep(.fromSeconds(1), .awake);
}

fn takeExclusive(io: Io, lock: *tardis.sync.RwLock, held: *const u32, saw_reader: *bool) Io.Cancelable!void {
    try lock.lock(io);
    defer lock.unlock(io);
    if (held.* != 0) saw_reader.* = true;
}

test "Io.RwLock: a canceled writer leaves the lock usable" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            var lock: tardis.sync.RwLock = .init;
            var held: u32 = 0;
            var saw_reader = false;
            var readers: Io.Group = .init;
            try readers.concurrent(env.io, holdShared, .{ env.io, &lock, &held });
            try readers.concurrent(env.io, holdShared, .{ env.io, &lock, &held });
            var writers: Io.Group = .init;
            try writers.concurrent(env.io, takeExclusive, .{ env.io, &lock, &held, &saw_reader });
            // The writer waits for the readers, or has not started; either
            // way it is canceled while they hold the lock.
            try env.io.sleep(.fromMilliseconds(1), .awake);
            writers.cancel(env.io);
            try readers.await(env.io);
            try env.always("the writer never got in with a reader", !saw_reader);
            // Nothing is left behind: both kinds of lock can be taken.
            try env.always("exclusive after the cancel", lock.tryLock(env.io));
            lock.unlock(env.io);
            try env.always("shared after the cancel", lock.tryLockShared(env.io));
            lock.unlockShared(env.io);
        }
    }.run, quiet);
}

// --- An Io.Group worker pool ----------------------------------------------

const Pool = struct {
    queue: Io.Queue(u32),
    lock: tardis.sync.Mutex = .init,
    sum: u64 = 0,
    done: u32 = 0,
    busy: u32 = 0,
    busy_max: u32 = 0,

    fn worker(p: *Pool, io: Io) Io.Cancelable!void {
        return p.work(io, false);
    }

    /// Asks whether it was canceled between taking an item and working on
    /// it: the item it holds then is lost.
    fn impatientWorker(p: *Pool, io: Io) Io.Cancelable!void {
        return p.work(io, true);
    }

    fn work(p: *Pool, io: Io, comptime impatient: bool) Io.Cancelable!void {
        while (true) {
            const item = p.queue.getOne(io) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => |e| return e,
            };
            if (impatient) try io.checkCancel();
            try p.lock.lock(io);
            defer p.lock.unlock(io);
            p.busy += 1;
            p.busy_max = @max(p.busy_max, p.busy);
            p.sum += item;
            p.done += 1;
            p.busy -= 1;
        }
    }
};

const pool_items = 12;

/// Canceling a pool whose workers never ask loses nothing: each is
/// canceled only where it would wait for an item, and by then the queue
/// is empty.
fn canceledPatientPool(env: *tardis.Env) !void {
    var buffer: [4]u32 = undefined;
    var pool: Pool = .{ .queue = .init(&buffer) };
    var group: Io.Group = .init;
    var i: u32 = 0;
    while (i < 3) : (i += 1) try group.concurrent(env.io, Pool.worker, .{ &pool, env.io });
    i = 1;
    while (i <= pool_items) : (i += 1) try pool.queue.putOne(env.io, i);
    group.cancel(env.io);
    try env.always("every item was worked on", pool.done == pool_items);
}

fn poolBody(comptime stop: enum { close_and_wait, cancel }) fn (*tardis.Env) anyerror!void {
    return struct {
        fn run(env: *tardis.Env) !void {
            var buffer: [4]u32 = undefined;
            var pool: Pool = .{ .queue = .init(&buffer) };
            var group: Io.Group = .init;
            var i: u32 = 0;
            const worker = if (stop == .cancel) Pool.impatientWorker else Pool.worker;
            while (i < 3) : (i += 1) try group.concurrent(env.io, worker, .{ &pool, env.io });
            var want: u64 = 0;
            i = 1;
            while (i <= pool_items) : (i += 1) {
                try pool.queue.putOne(env.io, i);
                want += i;
            }
            switch (stop) {
                .close_and_wait => {
                    pool.queue.close(env.io);
                    try group.await(env.io);
                },
                // The bug: the pool is stopped by canceling it, and its
                // workers drop what they hold when they are canceled. (A
                // worker that never asks is canceled only where it would
                // wait, with the queue empty, and loses nothing.)
                .cancel => group.cancel(env.io),
            }
            try env.always("one worker in the critical section at a time", pool.busy_max <= 1);
            try env.always("every item was worked on, once", pool.done == pool_items and pool.sum == want);
        }
    }.run;
}

test "Io.Group worker pool: every item is worked on once, under adversarial schedules" {
    try tardis.check(testing.allocator, poolBody(.close_and_wait), quiet);
    try tardis.check(testing.allocator, canceledPatientPool, quiet);
    var pct = quiet;
    pct.schedule = .pct;
    try tardis.check(testing.allocator, poolBody(.close_and_wait), pct);
}

test "Io.Group worker pool: a pool canceled before it drained is found" {
    try testing.expectError(error.AssertionFailed, tardis.check(testing.allocator, poolBody(.cancel), quiet));
}

fn lockThenWait(io: Io, lock: *tardis.sync.Mutex, entered: *u32) Io.Cancelable!void {
    try lock.lock(io);
    defer lock.unlock(io);
    entered.* += 1;
    try io.sleep(.fromSeconds(3600), .awake);
}

test "Io.Group: members canceled while they hold or wait for a lock let it go" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            var lock: tardis.sync.Mutex = .init;
            var entered: u32 = 0;
            var group: Io.Group = .init;
            var i: u32 = 0;
            while (i < 4) : (i += 1) try group.concurrent(env.io, lockThenWait, .{ env.io, &lock, &entered });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            group.cancel(env.io);
            try env.always("the lock is free after the cancel", lock.tryLock());
            lock.unlock(env.io);
            env.sometimes("a member held the lock when the group was canceled", entered > 0);
        }
    }.run, quiet);
}
