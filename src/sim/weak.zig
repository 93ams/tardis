//! The C11 memory model for `tardis.atomic.Value` (`Options.atomics =
//! .c11`, revision 217, plan5.md item 11).
//!
//! Each atomic keeps the stores made to it, in the order they have for
//! every thread (the modification order). Each task has a view: how far
//! along each atomic's order it has come. A load may read any store its
//! view does not already lie past, not the last one only; a store may take
//! its place before stores the task has not seen. What carries a view from
//! one task to another:
//!
//! - a release store keeps the storing task's view, and an acquire load
//!   that reads it takes it over;
//! - a read-modify-write stands right after the store it reads, and passes
//!   on the view it found there whatever its own order (a release
//!   sequence). It may read any store its view does not lie past and
//!   nothing stands right after, not the last one only;
//! - a `.seq_cst` operation comes after the `.seq_cst` stores to the same
//!   atomic made before it runs;
//! - a simulated operation (any `std.Io` call, a spawn, an await, a wait)
//!   is a full fence: the views meet in one common to all.
//!
//! This is RC11, C11 as repaired by Lahav and others (2017), without
//! fences, which Zig has no operation for, and with C++20's release
//! sequences, which compilers keep to: a later `.monotonic` store of the
//! thread that made a release store does not pass its view on, as it did
//! up to C11 and C++17. RC11 forbids one thing C11 and
//! ARM allow, and so it is not produced here: a load that reads a store
//! whose own thread had to read a later store of the loading thread first
//! (load buffering). A load gives its value at once, and that one depends
//! on what has not run.
//!
//! What another way of making threads agree does, that no simulated
//! operation is part of, is not seen: an uncontended `std.Io.Mutex`, a
//! `std.atomic.Value`. `tardis.sync` has locks that are seen.
//!
//! Memory used again: an atomic that begins at an address with another
//! value than the last one stored there has no history. With the same
//! value it would keep the old one's, so the simulator says when
//! `env.allocator` hands memory out anew (`forget`). A stack used again
//! needs no word: the task that had it met the others when it ended, or
//! when it was dropped. Of another allocator's memory it does not know.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AtomicOrder = std.builtin.AtomicOrder;

/// Stores kept of each atomic: older ones are not read any more.
pub const history_max = 8;
/// Atomics with a history. The others hold their last value alone, and an
/// operation on one is a full fence. A release store keeps a view of all of
/// them, so this bounds the memory: 64 MiB at most.
pub const locations_max = 1024;

/// The chance that a load that may read an older store does.
pub const odds_ppm = 500_000;

/// Between two stores in the order, room for others.
const gap = 1 << 32;

const View = struct {
    /// By location: the place of the last store seen, 0 for none.
    at: std.ArrayList(u64) = .empty,

    fn get(v: *const View, location: usize) u64 {
        return if (location < v.at.items.len) v.at.items[location] else 0;
    }

    fn raise(v: *View, gpa: Allocator, location: usize, to: u64) error{OutOfMemory}!void {
        if (location >= v.at.items.len) try v.at.appendNTimes(gpa, 0, location + 1 - v.at.items.len);
        v.at.items[location] = @max(v.at.items[location], to);
    }

    fn join(v: *View, gpa: Allocator, other: *const View) error{OutOfMemory}!void {
        const from = other.at.items;
        if (from.len > v.at.items.len) try v.at.appendNTimes(gpa, 0, from.len - v.at.items.len);
        for (v.at.items[0..from.len], from) |*mine, theirs| mine.* = @max(mine.*, theirs);
    }
};

const Store = struct {
    place: u64,
    bits: u64,
    /// What an acquire load of it takes over.
    view: View = .{},
    /// A read-modify-write stands right after it.
    closed: bool = false,
};

const Location = struct {
    stores: [history_max]Store = undefined,
    len: usize = 0,
    /// The place of the last `.seq_cst` store.
    agreed: u64 = 0,
    /// Its memory is another's now: the next operation begins a new one.
    gone: bool = false,

    fn last(l: *Location) *Store {
        return &l.stores[l.len - 1];
    }
};

pub const Weak = struct {
    gpa: Allocator,
    views: []View,
    common: View = .{},
    index: std.AutoHashMapUnmanaged(usize, u32) = .empty,
    locations: std.ArrayList(Location) = .empty,

    pub fn create(gpa: Allocator, tasks: usize) error{OutOfMemory}!*Weak {
        const w = try gpa.create(Weak);
        errdefer gpa.destroy(w);
        const views = try gpa.alloc(View, tasks);
        errdefer gpa.free(views);
        @memset(views, .{});
        w.* = .{ .gpa = gpa, .views = views };
        return w;
    }

    pub fn destroy(w: *Weak) void {
        const gpa = w.gpa;
        w.reset();
        for (w.views) |*v| v.at.deinit(gpa);
        w.common.at.deinit(gpa);
        w.index.deinit(gpa);
        w.locations.deinit(gpa);
        gpa.free(w.views);
        gpa.destroy(w);
    }

    /// A new run.
    pub fn reset(w: *Weak) void {
        for (w.locations.items) |*l| for (l.stores[0..l.len]) |*st| st.view.at.deinit(w.gpa);
        w.locations.clearRetainingCapacity();
        w.index.clearRetainingCapacity();
        for (w.views) |*v| v.at.clearRetainingCapacity();
        w.common.at.clearRetainingCapacity();
    }

    /// The task in this slot is a new one: it has seen what every task that
    /// met the others had.
    pub fn begin(w: *Weak, task: usize) void {
        w.views[task].at.clearRetainingCapacity();
        w.fence(task);
    }

    /// `task` and the view common to all take over each other's.
    pub fn fence(w: *Weak, task: usize) void {
        const v = &w.views[task];
        v.join(w.gpa, &w.common) catch oom();
        w.common.join(w.gpa, v) catch oom();
    }

    /// The atomic at `address`, which holds `bits` in memory. Null: one too
    /// many, and the caller fences.
    pub fn locate(w: *Weak, address: usize, bits: u64) ?u32 {
        const entry = w.index.getOrPut(w.gpa, address) catch oom();
        if (!entry.found_existing) {
            if (w.locations.items.len == locations_max) {
                _ = w.index.remove(address);
                return null;
            }
            entry.value_ptr.* = @intCast(w.locations.items.len);
            const l = w.locations.addOne(w.gpa) catch oom();
            l.* = .{ .len = 1 };
            l.stores[0] = .{ .place = gap, .bits = bits };
            return entry.value_ptr.*;
        }
        const l = &w.locations.items[entry.value_ptr.*];
        if (l.gone or l.last().bits != bits) {
            // Written by something but an atomic operation: another atomic,
            // or this one set up anew.
            l.gone = false;
            const place = l.last().place + gap;
            for (l.stores[0..l.len]) |*st| st.view.at.deinit(w.gpa);
            l.len = 1;
            l.stores[0] = .{ .place = place, .bits = bits };
            l.agreed = 0;
        }
        return entry.value_ptr.*;
    }

    /// The memory from `start`, `len` bytes, is given out anew.
    pub fn forget(w: *Weak, start: usize, len: usize) void {
        if (w.index.count() == 0) return;
        if (len <= w.index.count()) {
            for (start..start + len) |address| if (w.index.get(address)) |at| {
                w.locations.items[at].gone = true;
            };
            return;
        }
        var it = w.index.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.* -% start < len) w.locations.items[e.value_ptr.*].gone = true;
        }
    }

    /// The place of the last store `task` has to read, or be after.
    fn reached(w: *Weak, task: usize, at: u32, order: AtomicOrder) u64 {
        const seen = w.views[task].get(at);
        return if (order == .seq_cst) @max(seen, w.locations.items[at].agreed) else seen;
    }

    /// How many stores a load may read: the last one, and so many before.
    pub fn readable(w: *Weak, task: usize, at: u32, order: AtomicOrder) usize {
        const from = w.reached(task, at, order);
        const l = &w.locations.items[at];
        var n: usize = 1;
        while (n < l.len and l.stores[l.len - 1 - n].place >= from) n += 1;
        return n;
    }

    /// A load that reads the last store but `back`.
    pub fn load(w: *Weak, task: usize, at: u32, back: usize, order: AtomicOrder) u64 {
        const l = &w.locations.items[at];
        const st = &l.stores[l.len - 1 - back];
        const v = &w.views[task];
        v.raise(w.gpa, at, st.place) catch oom();
        if (acquires(order)) v.join(w.gpa, &st.view) catch oom();
        return st.bits;
    }

    /// The places a store may take: bit `n` is before the last `n` stores.
    pub fn placeable(w: *Weak, task: usize, at: u32, order: AtomicOrder) u8 {
        const after = w.reached(task, at, order);
        const l = &w.locations.items[at];
        var places: u8 = 1;
        for (1..l.len) |back| {
            const before = &l.stores[l.len - 1 - back];
            if (before.place < after) break;
            if (!before.closed and l.stores[l.len - back].place - before.place >= 2) places |= @as(u8, 1) << @intCast(back);
        }
        return places;
    }

    /// A store that goes before the last `back` ones. Whether it is the
    /// last, which memory then holds.
    pub fn store(w: *Weak, task: usize, at: u32, back: usize, bits: u64, order: AtomicOrder) bool {
        const l = &w.locations.items[at];
        const before = l.stores[l.len - 1 - back].place;
        const place = if (back == 0) before + gap else before + (l.stores[l.len - back].place - before) / 2;
        w.put(l, l.len - back, .{ .place = place, .bits = bits, .view = w.viewOf(task, at, place, order) });
        if (order == .seq_cst) l.agreed = @max(l.agreed, place);
        return back == 0;
    }

    /// The stores a compare and swap may read (bit `n`: the last but `n`):
    /// where one holds `expected` it stands right after it, elsewhere it
    /// fails, as a load with `failure`. `expected` null: any other
    /// read-modify-write.
    pub fn exchangeable(w: *Weak, task: usize, at: u32, expected: ?u64, success: AtomicOrder, failure: AtomicOrder) u8 {
        const places = w.placeable(task, at, success);
        const want = expected orelse return places;
        const n = w.readable(task, at, failure);
        const l = &w.locations.items[at];
        var may: u8 = 0;
        for (0..l.len) |back| {
            const one = @as(u8, 1) << @intCast(back);
            if (l.stores[l.len - 1 - back].bits == want) may |= places & one else if (back < n) may |= one;
        }
        return may;
    }

    pub fn bitsAt(w: *Weak, at: u32, back: usize) u64 {
        const l = &w.locations.items[at];
        return l.stores[l.len - 1 - back].bits;
    }

    /// A read-modify-write that read the last store but `back` and stores
    /// `bits` right after it. Whether that is the last now.
    pub fn modify(w: *Weak, task: usize, at: u32, back: usize, bits: u64, order: AtomicOrder) bool {
        const l = &w.locations.items[at];
        _ = w.load(task, at, back, order);
        const read = &l.stores[l.len - 1 - back];
        const place = if (back == 0) read.place + gap else read.place + (l.stores[l.len - back].place - read.place) / 2;
        read.closed = true;
        var view = w.viewOf(task, at, place, order);
        view.join(w.gpa, &read.view) catch oom();
        w.put(l, l.len - back, .{ .place = place, .bits = bits, .view = view });
        if (order == .seq_cst) l.agreed = @max(l.agreed, place);
        return back == 0;
    }

    /// The task has seen its own store; what a release store hands on.
    fn viewOf(w: *Weak, task: usize, at: u32, place: u64, order: AtomicOrder) View {
        const v = &w.views[task];
        v.raise(w.gpa, at, place) catch oom();
        var view: View = .{};
        if (releases(order)) view.join(w.gpa, v) catch oom();
        return view;
    }

    fn put(w: *Weak, l: *Location, slot: usize, st: Store) void {
        var i = slot;
        if (l.len == history_max) {
            // The oldest goes. A store with one place left before it is it.
            l.stores[0].view.at.deinit(w.gpa);
            std.mem.copyForwards(Store, l.stores[0 .. history_max - 1], l.stores[1..]);
            l.len -= 1;
            i -= 1;
        }
        std.mem.copyBackwards(Store, l.stores[i + 1 .. l.len + 1], l.stores[i..l.len]);
        l.stores[i] = st;
        l.len += 1;
    }
};

fn acquires(order: AtomicOrder) bool {
    return switch (order) {
        .acquire, .acq_rel, .seq_cst => true,
        else => false,
    };
}

fn releases(order: AtomicOrder) bool {
    return switch (order) {
        .release, .acq_rel, .seq_cst => true,
        else => false,
    };
}

fn oom() noreturn {
    @panic("tardis: out of memory for the histories of atomics");
}
