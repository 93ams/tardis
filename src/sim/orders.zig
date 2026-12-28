//! What each task of a run has done, seen from what came before it
//! (revision 223): how `verify` tells that two executions which ran their
//! tasks in different orders are in the same state, so that only one of
//! them has to be gone on with.
//!
//! Each task has a hash of all it has done. When two tasks use one thing,
//! and at least one of them changes it, the later takes in the earlier's
//! hash as it was then. So the hashes of all tasks together say which
//! steps came before which, for every two steps that could tell; what
//! they do not say is the order of steps that share nothing, which no
//! task can see. Equal hashes, equal states.
//!
//! That is only so if everything two tasks can share is told to `use`:
//! the simulator does so for what it keeps, and the program's memory is
//! told by the loads and stores of a program built with `addRaceTest`.
//! What the simulator is not sure of orders everything (`fence`).

const std = @import("std");
const decide = @import("decide.zig");

pub const Orders = struct {
    /// By task: what it has done.
    done: []u64,
    /// By task: how many calls into the simulator it is in, of those that
    /// use more than they tell.
    calls: []u16,
    /// By task: how many calls it is in of any kind, whose loads and stores
    /// are the simulator's.
    inside: []u16,
    places: []Place,
    /// The run, among those this has seen: an older place is empty.
    run: u32 = 0,
    used: usize = 0,
    /// More places than fit: no state is known any more.
    full: bool = false,
    /// Loads and stores the program told of. None at all: it is not built
    /// to tell.
    accesses: u64 = 0,

    const Place = struct {
        key: u64 = 0,
        run: u32 = 0,
        /// What its last change had come after, itself included.
        changed: u64 = 0,
        /// The looks at it since, in no order: a sum.
        looked: u64 = 0,
    };

    /// What a key names, beside memory.
    pub const Kind = enum(u8) {
        memory,
        /// All a node has that is not told apart: files, sockets.
        node,
        inbox,
        heap,
        /// Which task slots are free, and the next thread's number.
        slots,
        /// The records of a test (`Sim.ownWork`).
        records,
        /// A key of `seam.TaskSync`.
        sync,
        /// Tasks that wait on an address.
        futex,
    };

    pub fn key(kind: Kind, value: u64) u64 {
        return decide.mix(@as(u64, @backingInt(kind)) << 56 | 1, value) | 1;
    }

    pub fn init(gpa: std.mem.Allocator, tasks: usize, places: usize) error{OutOfMemory}!Orders {
        const done = try gpa.alloc(u64, tasks);
        errdefer gpa.free(done);
        const calls = try gpa.alloc(u16, tasks);
        errdefer gpa.free(calls);
        const inside = try gpa.alloc(u16, tasks);
        errdefer gpa.free(inside);
        const p = try gpa.alloc(Place, std.math.ceilPowerOfTwoAssert(usize, places));
        @memset(p, .{});
        return .{ .done = done, .calls = calls, .inside = inside, .places = p };
    }

    pub fn deinit(o: *Orders, gpa: std.mem.Allocator) void {
        gpa.free(o.done);
        gpa.free(o.calls);
        gpa.free(o.inside);
        gpa.free(o.places);
    }

    /// Before a run.
    pub fn reset(o: *Orders) void {
        @memset(o.done, 0);
        @memset(o.calls, 0);
        @memset(o.inside, 0);
        o.run += 1;
        o.used = 0;
        o.full = false;
        o.accesses = 0;
    }

    fn place(o: *Orders, k: u64) ?*Place {
        const mask = o.places.len - 1;
        var i: usize = @intCast((k *% 0x9E37_79B9_7F4A_7C15) >> 32 & mask);
        while (true) : (i = (i + 1) & mask) {
            const p = &o.places[i];
            if (p.run == o.run) {
                if (p.key == k) return p;
                continue;
            }
            if (o.used >= o.places.len / 4 * 3) {
                o.full = true;
                return null;
            }
            o.used += 1;
            p.* = .{ .key = k, .run = o.run };
            return p;
        }
    }

    /// The task did something only it knows of.
    pub fn note(o: *Orders, task: usize, what: u64) void {
        o.done[task] = decide.mix(o.done[task], what);
    }

    /// The task looked at what `k` names, or changed it.
    pub fn use(o: *Orders, task: usize, k: u64, changes: bool) void {
        const p = o.place(k) orelse return;
        const d = &o.done[task];
        if (changes) {
            d.* = decide.mix(decide.mix(d.*, p.changed), p.looked +% 1);
            p.changed = d.*;
            p.looked = 0;
        } else {
            d.* = decide.mix(d.*, p.changed);
            p.looked +%= decide.mix(d.*, 1);
        }
    }

    /// The task is about to load or store `len` bytes. By eights: two tasks
    /// at different bytes of one are taken to share it.
    pub fn memory(o: *Orders, task: usize, addr: usize, len: usize, changes: bool) void {
        if (len == 0) return;
        const last = (addr +| (len - 1)) >> 3;
        var g = addr >> 3;
        if (last - g > o.places.len) {
            o.full = true;
            return;
        }
        while (g <= last) : (g += 1) {
            if (o.full) return;
            o.use(task, @as(u64, g) << 1, changes);
        }
    }

    /// `then` goes on after what `task` has done.
    pub fn after(o: *Orders, task: usize, then: usize) void {
        o.done[then] = decide.mix(o.done[then], o.done[task]);
    }

    /// `child` begins, in a slot another task may have had.
    pub fn begin(o: *Orders, task: usize, child: usize) void {
        o.done[child] = decide.mix(o.done[task], 0x6265_6769_6E);
        o.calls[child] = 0;
        o.inside[child] = 0;
        o.note(task, 0x7370_6177_6E);
    }

    /// Everything so far, in whatever order, and what no task did.
    pub fn state(o: *Orders) u64 {
        var sum: u64 = 0;
        for (o.done, 0..) |d, i| {
            if (d != 0) sum +%= decide.mix(i + 1, d);
        }
        const slots = o.place(key(.slots, 0)) orelse return sum;
        return decide.mix(sum, slots.changed);
    }

    /// All that follows comes after all there was.
    pub fn fence(o: *Orders, what: u64) void {
        const all = decide.mix(o.state(), what);
        for (o.done, 0..) |*d, i| d.* = decide.mix(all, i);
    }
};

const testing = std.testing;

/// What two tasks do, in the order given, on a state of its own.
fn after(comptime steps: anytype) !u64 {
    var o = try Orders.init(testing.allocator, 4, 64);
    defer o.deinit(testing.allocator);
    o.reset();
    inline for (steps) |s| o.memory(s[0], s[1], s[2], s[3] == .w);
    try testing.expect(!o.full);
    return o.state();
}

test "orders: steps that share nothing leave the same state in either order" {
    // Two tasks at two places, and two that only look at one.
    try testing.expectEqual(try after(.{ .{ 1, 0x100, 8, .w }, .{ 2, 0x200, 8, .w } }), try after(.{ .{ 2, 0x200, 8, .w }, .{ 1, 0x100, 8, .w } }));
    try testing.expectEqual(try after(.{ .{ 0, 0x100, 8, .w }, .{ 1, 0x100, 8, .r }, .{ 2, 0x100, 8, .r } }), try after(.{ .{ 0, 0x100, 8, .w }, .{ 2, 0x100, 8, .r }, .{ 1, 0x100, 8, .r } }));
    // Also with a change after both.
    try testing.expectEqual(
        try after(.{ .{ 1, 0x100, 8, .r }, .{ 2, 0x100, 8, .r }, .{ 0, 0x100, 8, .w } }),
        try after(.{ .{ 2, 0x100, 8, .r }, .{ 1, 0x100, 8, .r }, .{ 0, 0x100, 8, .w } }),
    );
}

test "orders: a change and another use of one place are told apart by their order" {
    try testing.expect(try after(.{ .{ 1, 0x100, 8, .w }, .{ 2, 0x100, 8, .w } }) != try after(.{ .{ 2, 0x100, 8, .w }, .{ 1, 0x100, 8, .w } }));
    try testing.expect(try after(.{ .{ 1, 0x100, 8, .w }, .{ 2, 0x100, 8, .r } }) != try after(.{ .{ 2, 0x100, 8, .r }, .{ 1, 0x100, 8, .w } }));
    // Bytes that overlap, across the end of an eight.
    try testing.expect(try after(.{ .{ 1, 0x106, 4, .w }, .{ 2, 0x108, 1, .r } }) != try after(.{ .{ 2, 0x108, 1, .r }, .{ 1, 0x106, 4, .w } }));
    // Through a third task.
    try testing.expect(try after(.{ .{ 1, 0x100, 8, .w }, .{ 2, 0x100, 8, .r }, .{ 2, 0x200, 8, .w }, .{ 3, 0x200, 8, .r } }) !=
        try after(.{ .{ 2, 0x100, 8, .r }, .{ 2, 0x200, 8, .w }, .{ 3, 0x200, 8, .r }, .{ 1, 0x100, 8, .w } }));
}

test "orders: too many places are said, and a new run starts from none" {
    var o = try Orders.init(testing.allocator, 2, 64);
    defer o.deinit(testing.allocator);
    o.reset();
    const none = o.state();
    o.memory(1, 0x1000, 40 * 8, true);
    try testing.expect(!o.full);
    o.memory(1, 0x9000, 40 * 8, true);
    try testing.expect(o.full);
    o.reset();
    try testing.expect(!o.full);
    try testing.expectEqual(none, o.state());
    o.memory(1, 0, std.math.maxInt(usize), false);
    try testing.expect(o.full);
}

test "orders: a fence orders what shares nothing" {
    var hashes: [2]u64 = undefined;
    for (&hashes, [_][2]usize{ .{ 1, 2 }, .{ 2, 1 } }) |*h, order| {
        var o = try Orders.init(testing.allocator, 4, 64);
        defer o.deinit(testing.allocator);
        o.reset();
        o.memory(order[0], order[0] * 0x100, 8, true);
        o.fence(7);
        o.memory(order[1], order[1] * 0x100, 8, true);
        h.* = o.state();
    }
    try testing.expect(hashes[0] != hashes[1]);
}
