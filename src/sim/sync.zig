//! Locks the simulator can interleave (revision 187).
//!
//! `std.Io.Mutex` and `std.Io.RwLock` take an uncontended lock with one
//! atomic instruction and never call into the `Io`, so the simulator does
//! not see it: two tasks that each lock, change memory and unlock, with no
//! I/O in between, run one after the other in every run, and a bug that
//! needs one to run between the other's unlock and its next lock (a value
//! read under a shared lock and written back under an exclusive one, a
//! check under one critical section and the use under the next) is never
//! found.
//!
//! The types here are the same locks with a scheduling point before every
//! acquire and after every release: under a simulated `Io` another task
//! may run there, drawn as any other scheduling decision is (so it is
//! replayed and shrunk); under any other `Io` they are the plain locks.
//! The signatures are std's, so changing the type of a field is the whole
//! change. `std.Io.Condition.wait` takes a `*std.Io.Mutex`: pass
//! `&m.inner`.

const std = @import("std");
const Io = std.Io;
const Sim = @import("Sim.zig");

/// `tardis.yield()` for code that has an `Io`: a scheduling point under a
/// simulated one, nothing under any other (so a library that takes its
/// `Io` as a parameter can call it without asking where it runs).
pub fn point(io: Io) void {
    if (Sim.fromIo(io) == null) return;
    const s = Sim.activeOrNull() orelse return;
    s.yieldPoint();
}

/// Whether the lock being taken is left out (`tardis.strength`). `address`:
/// where it is taken from, which names it.
fn leftOut(io: Io, address: usize, lock: *const anyopaque) bool {
    if (Sim.fromIo(io) == null) return false;
    const s = Sim.activeOrNull() orelse return false;
    return s.omit != null and s.omitsLock(address, @intFromPtr(lock));
}

fn neverHeld(io: Io, lock: *const anyopaque) bool {
    if (Sim.fromIo(io) == null) return false;
    const s = Sim.activeOrNull() orelse return false;
    return s.omit != null and s.omittedLock(@intFromPtr(lock));
}

/// `std.Io.Mutex` with a scheduling point before `lock` and after `unlock`.
pub const Mutex = struct {
    inner: Io.Mutex = .init,

    pub const init: Mutex = .{};

    /// As std's, this takes no `Io`, so it is no scheduling point.
    pub fn tryLock(m: *Mutex) bool {
        return m.inner.tryLock();
    }

    pub fn lock(m: *Mutex, io: Io) Io.Cancelable!void {
        point(io);
        if (leftOut(io, @returnAddress(), m)) return;
        return m.inner.lock(io);
    }

    pub fn lockUncancelable(m: *Mutex, io: Io) void {
        point(io);
        if (leftOut(io, @returnAddress(), m)) return;
        m.inner.lockUncancelable(io);
    }

    pub fn unlock(m: *Mutex, io: Io) void {
        if (!neverHeld(io, m)) m.inner.unlock(io);
        point(io);
    }
};

/// `std.Io.RwLock` with a scheduling point before every acquire and after
/// every release, shared or exclusive.
pub const RwLock = struct {
    inner: Io.RwLock = .init,

    pub const init: RwLock = .{};

    pub fn tryLock(rl: *RwLock, io: Io) bool {
        point(io);
        return rl.inner.tryLock(io);
    }

    pub fn lock(rl: *RwLock, io: Io) Io.Cancelable!void {
        point(io);
        if (leftOut(io, @returnAddress(), rl)) return;
        return rl.inner.lock(io);
    }

    pub fn lockUncancelable(rl: *RwLock, io: Io) void {
        point(io);
        if (leftOut(io, @returnAddress(), rl)) return;
        rl.inner.lockUncancelable(io);
    }

    pub fn unlock(rl: *RwLock, io: Io) void {
        if (!neverHeld(io, rl)) rl.inner.unlock(io);
        point(io);
    }

    pub fn tryLockShared(rl: *RwLock, io: Io) bool {
        point(io);
        return rl.inner.tryLockShared(io);
    }

    pub fn lockShared(rl: *RwLock, io: Io) Io.Cancelable!void {
        point(io);
        if (leftOut(io, @returnAddress(), rl)) return;
        return rl.inner.lockShared(io);
    }

    pub fn lockSharedUncancelable(rl: *RwLock, io: Io) void {
        point(io);
        if (leftOut(io, @returnAddress(), rl)) return;
        rl.inner.lockSharedUncancelable(io);
    }

    pub fn unlockShared(rl: *RwLock, io: Io) void {
        if (!neverHeld(io, rl)) rl.inner.unlockShared(io);
        point(io);
    }
};
