//! A happens-before data-race detector for instrumented code (plan2.md
//! §4.5): vector clocks per task, fed by the loads, stores and atomic
//! operations the sanitizer's callbacks report (`shadow.zig`) and by what
//! core says orders tasks (`seam.TaskSync`).
//!
//! The simulator runs one task at a time, so two tasks never touch a word
//! at the same instant. A race here is the pair real threads could
//! interleave: two accesses to one address from two tasks of one node, at
//! least one a store, with nothing ordering the first before the second.
//!
//! What orders them:
//! - a spawn (the child comes after the parent's steps so far);
//! - a wake (the woken task continues after the waker's steps);
//! - an await of a future or a group (the waiter comes after the tasks
//!   awaited);
//! - an atomic operation: a `.release` store or read-modify-write
//!   publishes the task's clock at that address, an `.acquire` load or
//!   read-modify-write takes it. `std.Io.Mutex` and what `std.Io` builds on
//!   it are atomics and wakes, so data guarded by a mutex locked in
//!   instrumented code is ordered;
//! - a message: a task that reads from a file or a socket comes after
//!   every task of its node that wrote to one before (the engine's
//!   `messageKey`: one key per node for files, one for sockets);
//! - an end: whoever crashes a node or kills a process, or sees that one is
//!   gone, comes after what its tasks did, and so does what is started
//!   there next (`seam.endedKey`, `seam.downKey`).
//!
//! Each eight bytes of memory remember up to four accesses, with the
//! bytes each touched, so a race may be missed and none is invented by the
//! shadow itself. The table is indexed by address, and holds 512 KiB of
//! places at most, the longest unused going first: which are in each
//! other's way follows where the process was loaded, so a race found in one process can be missed in
//! another run of the same seed. Atomic minimum and maximum operations
//! are left to the processor by the compiler and order nothing. Fixed
//! capacities, no allocation after `init`.

const std = @import("std");

/// Task slots tracked; at most 255, since a cell names a slot in a byte.
pub const tasks_max = 128;
const cells_len = 1 << 16;
/// Cells an address may be in: two places of a program are as far apart in
/// every run, so with one they would hide each other in every run.
const set_len = 4;
const ways = 4;
pub const syncs_max = 4096;
const sync_slots = syncs_max * 2;
const page_slots = 1 << 15; // 64 MiB of heap at half full
const none: u16 = std.math.maxInt(u16);

pub const Clock = [tasks_max]u32;

/// The bytes of a copy or a fill that are looked at.
const range_max = 4096;

const Access = struct {
    clock: u32,
    /// Task slot in the low byte, its node in the high byte: a slot is
    /// reused by tasks of other nodes, an access keeps the node it had.
    who: u16,
    /// The bytes of the eight it touched.
    mask: u8,
    write: bool,
    /// Where in the code it was made.
    site: usize,
};

/// What was done to eight bytes of memory.
const Cell = struct {
    /// The address, divided by 8.
    granule: usize,
    /// When it began (`Detector.epochOf`): older cells are empty.
    epoch: u64,
    /// When it was last used (`Detector.checked`).
    used: u64,
    len: u8,
    /// Which access the next one replaces, once all are used.
    next: u8,
    accesses: [ways]Access,
};

fn who(task: usize, node: u8) u16 {
    return @intCast(task | (@as(usize, node) << 8));
}

fn slotOf(w: u16) usize {
    return w & 0xff;
}

fn nodeOf(w: u16) u8 {
    return @intCast(w >> 8);
}

pub const Race = struct {
    /// The earlier access's task, and whether it was a store.
    other: u16,
    other_write: bool,
    other_site: usize = 0,
};

pub const Detector = struct {
    clocks: []Clock,
    cells: []Cell,
    /// Open addressing: key + 1, or 0 for an empty slot.
    sync_keys: []usize,
    sync_index: []u16,
    sync_clocks: []Clock,
    syncs_len: u16 = 0,
    /// The run's number, among those `epochs` gives.
    run: u64 = 1,
    epochs: u64 = 1,
    /// The tasks' stacks: a slot's is another task's from its spawn on, and
    /// what was done there before is not this task's history.
    stacks: struct { base: usize = 0, len: usize = 0, slot: usize = 1 } = .{},
    stack_epochs: [tasks_max]u64 = @splat(0),
    /// Each slot's next own clock value: never reused within a run, so a
    /// new task in an old slot is not mistaken for the old one.
    next_own: [tasks_max]u32 = @splat(1),
    /// Highest task slot seen this run (what `reset` must clear).
    tasks_high: u16 = 0,
    /// The run outgrew a table: ordering was lost, so nothing more is
    /// reported in it.
    blind: bool = false,
    /// Accesses checked this run.
    checked: u64 = 0,
    /// The pages the simulated heaps have had blocks on, this run: open
    /// addressing, page number + 1. Kept with `owned_only`.
    pages: []usize = &.{},
    pages_len: usize = 0,

    /// `owned`: the standard library reports its accesses too, so which
    /// memory is the program's has to be known (`onHeap`).
    pub fn init(gpa: std.mem.Allocator, owned: bool) error{OutOfMemory}!Detector {
        const pages: []usize = if (owned) try gpa.alloc(usize, page_slots) else &.{};
        errdefer gpa.free(pages);
        @memset(pages, 0);
        const clocks = try gpa.alloc(Clock, tasks_max);
        errdefer gpa.free(clocks);
        const cells = try gpa.alloc(Cell, cells_len);
        errdefer gpa.free(cells);
        const sync_keys = try gpa.alloc(usize, sync_slots);
        errdefer gpa.free(sync_keys);
        const sync_index = try gpa.alloc(u16, sync_slots);
        errdefer gpa.free(sync_index);
        const sync_clocks = try gpa.alloc(Clock, syncs_max);
        for (clocks) |*c| c.* = @splat(0);
        for (cells) |*c| c.* = .{ .granule = 0, .epoch = 0, .used = 0, .len = 0, .next = 0, .accesses = undefined };
        @memset(sync_keys, 0);
        var d: Detector = .{ .clocks = clocks, .cells = cells, .sync_keys = sync_keys, .sync_index = sync_index, .sync_clocks = sync_clocks, .pages = pages };
        d.tasks_high = tasks_max - 1;
        d.reset();
        return d;
    }

    pub fn deinit(d: *Detector, gpa: std.mem.Allocator) void {
        gpa.free(d.pages);
        gpa.free(d.clocks);
        gpa.free(d.cells);
        gpa.free(d.sync_keys);
        gpa.free(d.sync_index);
        gpa.free(d.sync_clocks);
    }

    /// A new run: every cell is empty, every clock starts over.
    pub fn reset(d: *Detector) void {
        d.epochs += 1;
        d.run = d.epochs;
        d.stack_epochs = @splat(d.run);
        for (d.clocks[0 .. @as(usize, d.tasks_high) + 1], 0..) |*c, i| {
            c.* = @splat(0);
            c[i] = 1;
        }
        d.next_own = @splat(2);
        d.tasks_high = 0;
        if (d.syncs_len != 0) @memset(d.sync_keys, 0);
        d.syncs_len = 0;
        d.blind = false;
        d.checked = 0;
        if (d.pages_len != 0) @memset(d.pages, 0);
        d.pages_len = 0;
    }

    fn known(d: *Detector, task: usize) bool {
        if (task >= tasks_max) {
            d.blind = true;
            return false;
        }
        d.tasks_high = @max(d.tasks_high, @as(u16, @intCast(task)));
        return true;
    }

    fn join(into: *Clock, from: *const Clock) void {
        for (into, from) |*a, b| a.* = @max(a.*, b);
    }

    fn tick(d: *Detector, task: usize) void {
        d.clocks[task][task] = d.next_own[task];
        d.next_own[task] += 1;
    }

    pub fn spawn(d: *Detector, parent: usize, child: usize) void {
        if (!d.known(parent) or !d.known(child)) return;
        d.epochs += 1;
        d.stack_epochs[child] = d.epochs;
        d.clocks[child] = d.clocks[parent];
        d.tick(child);
        d.tick(parent);
        // A future this slot left unawaited is not this task's.
        if (d.sync(child * 2 + 1, false)) |s| s.* = @splat(0);
    }

    pub fn wake(d: *Detector, from: usize, to: usize) void {
        if (from == to or !d.known(from) or !d.known(to)) return;
        join(&d.clocks[to], &d.clocks[from]);
        d.tick(from);
    }

    fn sync(d: *Detector, key: usize, create: bool) ?*Clock {
        var slot: usize = (key *% 0x9E37_79B9_7F4A_7C15) >> (@bitSizeOf(usize) - std.math.log2(sync_slots));
        while (true) : (slot = (slot + 1) % sync_slots) {
            const k = d.sync_keys[slot];
            if (k == key +% 1) return &d.sync_clocks[d.sync_index[slot]];
            if (k != 0) continue;
            if (!create) return null;
            if (d.syncs_len == syncs_max) {
                d.blind = true;
                return null;
            }
            d.sync_keys[slot] = key +% 1;
            d.sync_index[slot] = d.syncs_len;
            const c = &d.sync_clocks[d.syncs_len];
            d.syncs_len += 1;
            c.* = @splat(0);
            return c;
        }
    }

    /// `task` publishes its steps so far at `key`.
    pub fn release(d: *Detector, task: usize, key: usize) void {
        if (!d.known(task)) return;
        const s = d.sync(key, true) orelse return;
        join(s, &d.clocks[task]);
        d.tick(task);
    }

    /// `task` comes after everything published at `key`.
    pub fn acquire(d: *Detector, task: usize, key: usize) void {
        if (!d.known(task)) return;
        const s = d.sync(key, false) orelse return;
        join(&d.clocks[task], s);
    }

    /// Which stretch of time the history of `addr` is kept for.
    fn epochOf(d: *const Detector, addr: usize) u64 {
        const at = addr -% d.stacks.base;
        if (at >= d.stacks.len) return d.run;
        // The driver, task 0, has no stack here.
        const task = at / d.stacks.slot + 1;
        return if (task < tasks_max) d.stack_epochs[task] else d.run;
    }

    fn index(granule: usize) usize {
        return ((granule *% 0x9E37_79B9_7F4A_7C15) >> (@bitSizeOf(usize) - std.math.log2(cells_len / set_len))) * set_len;
    }

    /// The cell of `granule`, if it has one.
    fn cellOf(d: *Detector, granule: usize, epoch: u64) ?*Cell {
        const at = index(granule);
        for (d.cells[at..][0..set_len]) |*c| if (c.granule == granule and c.epoch == epoch) return c;
        return null;
    }

    /// ... or one made for it, in place of an empty one or the longest
    /// unused.
    fn cellFor(d: *Detector, granule: usize, epoch: u64) *Cell {
        if (d.cellOf(granule, epoch)) |c| return c;
        const at = index(granule);
        var oldest = &d.cells[at];
        for (d.cells[at..][0..set_len]) |*c| {
            if (c.epoch != d.epochOf(c.granule * 8)) {
                oldest = c;
                break;
            }
            if (c.used < oldest.used) oldest = c;
        }
        oldest.* = .{ .granule = granule, .epoch = epoch, .used = 0, .len = 0, .next = 0, .accesses = undefined };
        return oldest;
    }

    /// The bytes of `granule` that are in `[addr, end)`.
    fn maskOf(granule: usize, addr: usize, end: usize) u8 {
        const base = granule * 8;
        var mask: u8 = 0xff;
        if (addr > base) mask <<= @intCast(addr - base);
        if (end - base < 8) mask &= (@as(u8, 1) << @intCast(end - base)) - 1;
        return mask;
    }

    /// `task` (on `node`), at `site` in the code, is about to load or
    /// store the `len` bytes at `addr`.
    pub fn access(d: *Detector, task: usize, node: u8, addr: usize, len: usize, write: bool, site: usize) ?Race {
        if (d.blind or len == 0 or !d.known(task)) return null;
        const end = addr +| @min(len, range_max);
        var found: ?Race = null;
        for (addr / 8..(end - 1) / 8 + 1) |granule| {
            const r = d.one(granule, .{ .clock = d.clocks[task][task], .who = who(task, node), .mask = maskOf(granule, addr, end), .write = write, .site = site });
            if (found == null) found = r;
        }
        return found;
    }

    fn one(d: *Detector, granule: usize, mine: Access) ?Race {
        d.checked += 1;
        const me = &d.clocks[slotOf(mine.who)];
        const c = d.cellFor(granule, d.epochOf(granule * 8));
        c.used = d.checked;
        var found: ?Race = null;
        var kept: u8 = 0;
        for (c.accesses[0..c.len]) |a| {
            const before = slotOf(a.who) == slotOf(mine.who) or a.clock <= me[slotOf(a.who)];
            if (!before and a.mask & mine.mask != 0 and (a.write or mine.write) and nodeOf(a.who) == nodeOf(mine.who)) {
                if (found == null or (a.write and !found.?.other_write)) found = .{ .other = @intCast(slotOf(a.who)), .other_write = a.write, .other_site = a.site };
            }
            // What comes after this access and not after that one races
            // with this one too: that one need not be kept.
            if (a.mask & ~mine.mask == 0 and (mine.write or (!a.write and before))) continue;
            c.accesses[kept] = a;
            kept += 1;
        }
        c.len = kept;
        for (c.accesses[0..kept]) |*a| {
            if (a.clock != mine.clock or a.who != mine.who or a.write != mine.write or a.site != mine.site) continue;
            a.mask |= mine.mask;
            return found;
        }
        if (kept < ways) {
            c.accesses[kept] = mine;
            c.len += 1;
        } else {
            c.accesses[c.next] = mine;
            c.next = (c.next + 1) % ways;
        }
        return found;
    }

    fn pageSlot(page: usize) usize {
        return (page *% 0x9E37_79B9_7F4A_7C15) >> (@bitSizeOf(usize) - std.math.log2(page_slots));
    }

    fn addPage(d: *Detector, page: usize) void {
        var slot = pageSlot(page);
        while (d.pages[slot] != 0) : (slot = (slot + 1) % page_slots) if (d.pages[slot] == page + 1) return;
        if (d.pages_len == page_slots / 2) {
            d.blind = true;
            return;
        }
        d.pages[slot] = page + 1;
        d.pages_len += 1;
    }

    /// Whether a block of a simulated heap was at `addr`, or next to it.
    pub fn onHeap(d: *const Detector, addr: usize) bool {
        const page = addr >> 12;
        var slot = pageSlot(page);
        while (d.pages[slot] != 0) : (slot = (slot + 1) % page_slots) if (d.pages[slot] == page + 1) return true;
        return false;
    }

    /// The heap handed out `[addr, addr + len)`: what earlier owners did
    /// there is not this block's history.
    pub fn forget(d: *Detector, addr: usize, len: usize) void {
        if (d.pages.len != 0 and len != 0) for (addr >> 12..((addr + len - 1) >> 12) + 1) |page| d.addPage(page);
        if (len == 0) return;
        const end = addr + len;
        if (len / 8 >= cells_len) {
            for (d.cells) |*c| {
                if (c.granule * 8 + 8 > addr and c.granule * 8 < end) forgetIn(c, maskOf(c.granule, addr, end));
            }
            return;
        }
        for (addr / 8..(end - 1) / 8 + 1) |granule| {
            const c = d.cellOf(granule, d.epochOf(granule * 8)) orelse continue;
            forgetIn(c, maskOf(granule, addr, end));
        }
    }

    fn forgetIn(c: *Cell, mask: u8) void {
        var kept: u8 = 0;
        for (c.accesses[0..c.len]) |a| {
            if (a.mask & ~mask == 0) continue;
            c.accesses[kept] = a;
            c.accesses[kept].mask &= ~mask;
            kept += 1;
        }
        c.len = kept;
        c.next = 0;
    }
};

test "unordered accesses race, ordered ones do not" {
    var d = try Detector.init(std.testing.allocator, true);
    defer d.deinit(std.testing.allocator);
    const x: usize = 0x1000;
    // Task 0 spawns 1 and 2; both store to x.
    d.spawn(0, 1);
    d.spawn(0, 2);
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 1));
    const r = d.access(2, 0, x, 8, true, 1).?;
    try std.testing.expectEqual(@as(u16, 1), r.other);
    try std.testing.expect(r.other_write);
    try std.testing.expectEqual(1, r.other_site);

    d.reset();
    d.spawn(0, 1);
    d.spawn(0, 2);
    // Two loads never race; a store after an unordered load does.
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, false, 0));
    try std.testing.expectEqual(null, d.access(2, 0, x, 8, false, 0));
    try std.testing.expect(!d.access(1, 0, x, 8, true, 1).?.other_write);

    // Who is woken comes after what the waker did, not after what it does
    // next.
    d.reset();
    d.spawn(0, 1);
    d.spawn(0, 2);
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 1));
    d.wake(1, 2);
    try std.testing.expectEqual(null, d.access(2, 0, x, 8, true, 2));
    try std.testing.expectEqual(null, d.access(1, 0, x + 8, 8, true, 3));
    try std.testing.expect(d.access(2, 0, x + 8, 8, true, 4) != null);

    // A load does not hide the store its own task made before it.
    d.reset();
    d.spawn(0, 1);
    d.spawn(0, 2);
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 7));
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, false, 8));
    try std.testing.expectEqual(7, d.access(2, 0, x, 8, false, 9).?.other_site);

    d.reset();
    // The parent stores before the spawn: the child comes after.
    try std.testing.expectEqual(null, d.access(0, 0, x, 8, true, 1));
    d.spawn(0, 1);
    try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 1));
    // The parent awaits the child: its store comes after the child's.
    d.release(1, 3);
    d.acquire(0, 3);
    try std.testing.expectEqual(null, d.access(0, 0, x, 8, true, 1));
    // Without the await it races.
    d.spawn(0, 2);
    try std.testing.expectEqual(null, d.access(2, 0, x, 8, true, 1));
    try std.testing.expect(d.access(0, 0, x, 8, true, 1) != null);
}

test "an atomic orders what it guards, nodes are apart, and blocks start clean" {
    var d = try Detector.init(std.testing.allocator, true);
    defer d.deinit(std.testing.allocator);
    const x: usize = 0x2000;
    const lock: usize = 0x3000;
    d.spawn(0, 1);
    d.spawn(0, 2);
    // lock (read-modify-write), store, unlock (store), on each task.
    for ([_]usize{ 1, 2, 1 }) |t| {
        d.acquire(t, lock);
        d.release(t, lock);
        try std.testing.expectEqual(null, d.access(t, 0, x, 8, true, 1));
        d.release(t, lock);
    }
    // Another node's task is another process, and stays one when its
    // slot goes to a task of this node: the store below is node 1's.
    try std.testing.expectEqual(null, d.access(2, 1, x + 24, 8, true, 1));
    d.spawn(0, 2);
    try std.testing.expectEqual(null, d.access(2, 0, x + 32, 8, true, 1));
    try std.testing.expectEqual(null, d.access(1, 0, x + 24, 8, true, 1));
    // Another node's task is another process.
    try std.testing.expectEqual(null, d.access(2, 1, x + 8, 8, true, 1));
    try std.testing.expectEqual(null, d.access(1, 0, x + 8, 8, true, 1));
    // A block handed out again has no history.
    try std.testing.expectEqual(null, d.access(1, 0, x + 16, 8, true, 1));
    d.forget(x + 16, 8);
    try std.testing.expectEqual(null, d.access(2, 0, x + 16, 8, true, 1));
    try std.testing.expect(d.onHeap(x + 100) and !d.onHeap(x + 4096));
    d.reset();
    try std.testing.expect(!d.onHeap(x + 16));
}

test "bytes in common race, whatever each access begins with, and only those" {
    var d = try Detector.init(std.testing.allocator, false);
    defer d.deinit(std.testing.allocator);
    const x: usize = 0x4000;
    d.spawn(0, 1);
    d.spawn(0, 2);
    // A copy of 16 bytes against a load of 4 in the middle.
    try std.testing.expectEqual(null, d.access(1, 0, x, 16, true, 1));
    try std.testing.expect(d.access(2, 0, x + 4, 4, false, 2) != null);
    // Neighbours in one word.
    try std.testing.expectEqual(null, d.access(1, 0, x + 32, 4, true, 1));
    try std.testing.expectEqual(null, d.access(2, 0, x + 36, 4, true, 2));
    try std.testing.expectEqual(null, d.access(1, 0, x + 32, 4, true, 1));
    try std.testing.expect(d.access(1, 0, x + 39, 1, false, 1).?.other_write);
    // Unaligned, across two words.
    try std.testing.expectEqual(null, d.access(1, 0, x + 61, 4, true, 1));
    try std.testing.expectEqual(null, d.access(2, 0, x + 60, 1, true, 2));
    try std.testing.expectEqual(null, d.access(2, 0, x + 65, 1, true, 2));
    try std.testing.expect(d.access(2, 0, x + 64, 1, true, 2) != null);
    // Every one of a few readers is remembered.
    d.spawn(0, 3);
    try std.testing.expectEqual(null, d.access(1, 0, x + 80, 8, false, 1));
    try std.testing.expectEqual(null, d.access(2, 0, x + 80, 8, false, 2));
    d.wake(2, 3);
    try std.testing.expectEqual(1, d.access(3, 0, x + 80, 8, true, 3).?.other);
    // A block given out again takes its own bytes' history along, not its
    // neighbour's.
    try std.testing.expectEqual(null, d.access(1, 0, x + 96, 8, true, 1));
    d.forget(x + 96, 4);
    try std.testing.expectEqual(null, d.access(2, 0, x + 96, 4, true, 2));
    try std.testing.expect(d.access(2, 0, x + 100, 4, true, 2) != null);
}

test "places in one set are kept, the longest unused goes first" {
    var d = try Detector.init(std.testing.allocator, false);
    defer d.deinit(std.testing.allocator);
    d.spawn(0, 1);
    d.spawn(0, 2);
    // Enough places for one set.
    var same: [set_len + 1]usize = undefined;
    var n: usize = 0;
    var granule: usize = 0x8000;
    while (n < same.len) : (granule += 1) if (Detector.index(granule) == Detector.index(0x8000)) {
        same[n] = granule * 8;
        n += 1;
    };
    for (same[0..set_len]) |x| try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 1));
    for (same[0..set_len]) |x| try std.testing.expect(d.access(2, 0, x, 8, false, 1) != null);
    d.reset();
    d.spawn(0, 1);
    d.spawn(0, 2);
    for (same) |x| try std.testing.expectEqual(null, d.access(1, 0, x, 8, true, 1));
    try std.testing.expect(d.access(2, 0, same[1], 8, false, 1) != null);
    try std.testing.expectEqual(null, d.access(2, 0, same[0], 8, false, 1));
}

test "a stack begins with the task that is on it" {
    var d = try Detector.init(std.testing.allocator, false);
    defer d.deinit(std.testing.allocator);
    d.stacks = .{ .base = 0x10000, .len = 0x4000, .slot = 0x1000 };
    d.spawn(0, 1);
    d.spawn(1, 2);
    // Task 2 stores into task 1's stack, which then is another task's.
    try std.testing.expectEqual(null, d.access(2, 0, 0x10100, 8, true, 1));
    d.spawn(0, 1);
    try std.testing.expectEqual(null, d.access(1, 0, 0x10100, 8, true, 1));
    try std.testing.expect(d.access(2, 0, 0x10100, 8, true, 1) != null);
    // The neighbour's stack keeps its history.
    try std.testing.expectEqual(null, d.access(1, 0, 0x11100, 8, true, 1));
    d.spawn(0, 1);
    try std.testing.expect(d.access(2, 0, 0x11100, 8, true, 1) != null);
}
