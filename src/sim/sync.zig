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
//! `&m.inner`, or use `Condition`.
//!
//! `Event`, `Condition`, `Semaphore` and `Queue` (revision 217) are std's
//! with the same points: their uncontended paths are as silent, and with
//! `Options.atomics = .c11` a silent one seems to order nothing.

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
        const got = m.inner.tryLock();
        // The other locks are scheduling points, and order what tasks see.
        if (got) if (Sim.activeOrNull()) |s| s.weakFence();
        return got;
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

/// `std.Io.Event` with a scheduling point before a wait and around `set`.
pub const Event = struct {
    inner: Io.Event = .unset,

    pub const unset: Event = .{};
    pub const WaitTimeoutError = Io.Event.WaitTimeoutError;

    /// As std's, this takes no `Io`, so it is no scheduling point.
    pub fn isSet(e: *const Event) bool {
        if (Sim.activeOrNull()) |s| s.weakFence();
        return e.inner.isSet();
    }

    pub fn wait(e: *Event, io: Io) Io.Cancelable!void {
        point(io);
        return e.inner.wait(io);
    }

    pub fn waitUncancelable(e: *Event, io: Io) void {
        point(io);
        e.inner.waitUncancelable(io);
    }

    pub fn waitTimeout(e: *Event, io: Io, timeout: Io.Timeout) WaitTimeoutError!void {
        point(io);
        return e.inner.waitTimeout(io, timeout);
    }

    pub fn set(e: *Event, io: Io) void {
        point(io);
        e.inner.set(io);
        point(io);
    }

    pub fn reset(e: *Event) void {
        e.inner.reset();
    }
};

/// `std.Io.Condition` for a `Mutex` of this file.
pub const Condition = struct {
    inner: Io.Condition = .init,

    pub const init: Condition = .{};
    pub const WaitTimeoutError = Io.Condition.WaitTimeoutError;

    /// The lock is given back, and it is a scheduling point as `unlock` is.
    pub fn wait(c: *Condition, io: Io, m: *Mutex) Io.Cancelable!void {
        point(io);
        return c.inner.wait(io, &m.inner);
    }

    pub fn waitUncancelable(c: *Condition, io: Io, m: *Mutex) void {
        point(io);
        c.inner.waitUncancelable(io, &m.inner);
    }

    pub fn waitTimeout(c: *Condition, io: Io, m: *Mutex, timeout: Io.Timeout) WaitTimeoutError!void {
        point(io);
        return c.inner.waitTimeout(io, &m.inner, timeout);
    }

    pub fn signal(c: *Condition, io: Io) void {
        point(io);
        c.inner.signal(io);
    }

    pub fn broadcast(c: *Condition, io: Io) void {
        point(io);
        c.inner.broadcast(io);
    }
};

/// `std.Io.Semaphore` with a scheduling point before a wait and around
/// `post`.
pub const Semaphore = struct {
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    /// It is OK to initialize this field to any value.
    permits: usize = 0,

    pub const WaitTimeoutError = Io.Semaphore.WaitTimeoutError;

    pub fn wait(s: *Semaphore, io: Io) Io.Cancelable!void {
        s.waitTimeout(io, .none) catch |err| switch (err) {
            error.Timeout => unreachable,
            error.Canceled => |e| return e,
        };
    }

    pub fn waitTimeout(s: *Semaphore, io: Io, timeout: Io.Timeout) WaitTimeoutError!void {
        point(io);
        const deadline = timeout.toDeadline(io);
        try s.mutex.lock(io);
        defer s.mutex.unlock(io);
        while (s.permits == 0) try s.cond.waitTimeout(io, &s.mutex, deadline);
        s.permits -= 1;
        if (s.permits > 0) s.cond.signal(io);
    }

    pub fn waitUncancelable(s: *Semaphore, io: Io) void {
        point(io);
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        while (s.permits == 0) s.cond.waitUncancelable(io, &s.mutex);
        s.permits -= 1;
        if (s.permits > 0) s.cond.signal(io);
    }

    pub fn post(s: *Semaphore, io: Io) void {
        point(io);
        {
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            s.permits += 1;
            s.cond.signal(io);
        }
        point(io);
    }
};

/// `std.Io.Queue` with a scheduling point before and after each operation.
pub fn Queue(comptime Elem: type) type {
    return struct {
        inner: Inner,

        const Self = @This();
        const Inner = Io.Queue(Elem);
        const Error = Io.QueueClosedError || Io.Cancelable;

        pub fn init(buffer: []Elem) Self {
            return .{ .inner = .init(buffer) };
        }

        pub fn close(q: *Self, io: Io) void {
            point(io);
            q.inner.close(io);
            point(io);
        }

        pub fn put(q: *Self, io: Io, elements: []const Elem, min: usize) Error!usize {
            point(io);
            defer point(io);
            return q.inner.put(io, elements, min);
        }

        pub fn putAll(q: *Self, io: Io, elements: []const Elem) Error!void {
            point(io);
            defer point(io);
            return q.inner.putAll(io, elements);
        }

        pub fn putUncancelable(q: *Self, io: Io, elements: []const Elem, min: usize) Io.QueueClosedError!usize {
            point(io);
            defer point(io);
            return q.inner.putUncancelable(io, elements, min);
        }

        pub fn putOne(q: *Self, io: Io, item: Elem) Error!void {
            point(io);
            defer point(io);
            return q.inner.putOne(io, item);
        }

        pub fn putOneUncancelable(q: *Self, io: Io, item: Elem) Io.QueueClosedError!void {
            point(io);
            defer point(io);
            return q.inner.putOneUncancelable(io, item);
        }

        pub fn get(q: *Self, io: Io, buffer: []Elem, min: usize) Error!usize {
            point(io);
            defer point(io);
            return q.inner.get(io, buffer, min);
        }

        pub fn getUncancelable(q: *Self, io: Io, buffer: []Elem, min: usize) Io.QueueClosedError!usize {
            point(io);
            defer point(io);
            return q.inner.getUncancelable(io, buffer, min);
        }

        pub fn getOne(q: *Self, io: Io) Error!Elem {
            point(io);
            defer point(io);
            return q.inner.getOne(io);
        }

        pub fn getOneUncancelable(q: *Self, io: Io) Io.QueueClosedError!Elem {
            point(io);
            defer point(io);
            return q.inner.getOneUncancelable(io);
        }

        pub fn capacity(q: *const Self) usize {
            return q.inner.capacity();
        }
    };
}
