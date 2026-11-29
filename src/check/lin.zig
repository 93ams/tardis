//! Linearizability checking (plan §9 M4), in the style of Porcupine.
//!
//! Record a history of operations as the test runs (`History.invoke`, then
//! `ok`, `failed`, or nothing for an operation whose outcome is unknown),
//! then ask whether some total order of the operations both respects
//! real time (an operation that returned before another was invoked comes
//! first) and is a legal sequential execution of a model.
//!
//! The search is Wing & Gong's algorithm with Lowe's memoization: an
//! iterative depth-first search over a doubly linked list of call/return
//! entries, with an explicit stack and a cache of
//! `(set of linearized operations, model state)` already explored. Models
//! with a `partition` function are checked one partition (key) at a time
//! (P-compositionality), which is what keeps realistic KV histories cheap.
//!
//! A model is a type with:
//!   `State`, `Input`, `Output` types,
//!   `fn init() State`,
//!   `fn step(state: State, input: Input, output: ?Output) ?State`
//!       (null: this output is impossible here; `output == null` means the
//!       operation's outcome is unknown, so accept any result),
//!   `fn hash(state: State) u64` (equal states must hash alike; the search
//!   finds visited states by this hash and the set of operations placed,
//!   then compares both exactly, so a collision costs time, never a wrong
//!   answer; revision 175: each configuration seen is kept, one bit per
//!   operation of the partition plus the state, until the check ends),
//!   `fn eql(a: State, b: State) bool` when `State` holds a pointer or a
//!   slice (else a compile error; a plain value is compared with
//!   `std.meta.eql`),
//!   optionally `fn partition(input: Input) u64`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");

/// Limits for `check`.
pub const Options = struct {
    /// Search steps per partition before giving up with `.unknown`.
    steps_max: u64 = 10_000_000,
};

/// A recorded history of operations against model `M` (see the file header
/// for what a model must declare). Operations are timestamped by a logical
/// clock that ticks on every `invoke` and `ok`, so call them in the order
/// the events happened.
pub fn History(comptime M: type) type {
    return struct {
        const Self = @This();

        /// Outcome of an operation. `pending`: no answer was recorded, so it may
        /// or may not have taken effect. `failed`: it definitely did not.
        pub const Status = enum(u8) { pending, ok, failed };

        /// One recorded operation. `call` and `ret` are logical clock values;
        /// `output` is null and `ret` is the maximum `u64` unless `status` is `.ok`.
        pub const Op = struct {
            client: u32,
            input: M.Input,
            output: ?M.Output,
            call: u64,
            ret: u64,
            status: Status,
        };

        gpa: Allocator,
        ops: std.ArrayList(Op),
        clock: u64,

        /// An empty history. `gpa` is kept and used by `invoke` to grow the
        /// operation list; release it with `deinit`.
        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa, .ops = .empty, .clock = 0 };
        }

        /// Frees the operation list. The history must not be used afterwards.
        pub fn deinit(h: *Self) void {
            h.ops.deinit(h.gpa);
            h.* = undefined;
        }

        /// Records that `client` invoked `input`; returns the operation id.
        pub fn invoke(h: *Self, client: u32, input: M.Input) !usize {
            h.clock += 1;
            try h.ops.append(h.gpa, .{ .client = client, .input = input, .output = null, .call = h.clock, .ret = std.math.maxInt(u64), .status = .pending });
            return h.ops.items.len - 1;
        }

        /// Records that operation `id` completed with `output`.
        pub fn ok(h: *Self, id: usize, output: M.Output) void {
            const op = &h.ops.items[id];
            assert(op.status == .pending);
            h.clock += 1;
            op.output = output;
            op.ret = h.clock;
            op.status = .ok;
        }

        /// Records that operation `id` definitely did not take effect (for
        /// example, the request was refused before being sent). Operations
        /// left pending are treated as "may or may not have happened".
        pub fn failed(h: *Self, id: usize) void {
            const op = &h.ops.items[id];
            assert(op.status == .pending);
            op.status = .failed;
        }

        /// Prints the operations of one partition, ordered by invocation.
        pub fn dump(h: *const Self, v: Violation) void {
            std.debug.print("tardis: linearizability violation in partition 0x{x}: no order of its {d} operations is legal (deepest partial order: {d} ops)\n", .{ v.partition, v.ops, v.deepest });
            for (h.ops.items, 0..) |op, i| {
                if (op.status == .failed or partitionOf(M, op.input) != v.partition) continue;
                const mark: []const u8 = if (i == v.stuck) "  <-- cannot be placed" else "";
                if (op.status == .pending) {
                    std.debug.print("  #{d:<4} client {d:<3} [{d}, ...)  {any} -> (unknown){s}\n", .{ i, op.client, op.call, op.input, mark });
                } else {
                    std.debug.print("  #{d:<4} client {d:<3} [{d}, {d}]  {any} -> {any}{s}\n", .{ i, op.client, op.call, op.ret, op.input, op.output.?, mark });
                }
            }
        }
    };
}

/// Why a history is not linearizable: the partition that has no legal order
/// and how far the search got in it. Pass it to `History.dump` to print it.
pub const Violation = struct {
    partition: u64,
    /// Operations in that partition.
    ops: usize,
    /// Most operations any partial linearization reached.
    deepest: usize,
    /// History index of an operation that could not be linearized before
    /// its return at the deepest point of the search.
    stuck: usize,
};

/// Verdict of `check`. Partitions are checked in first-seen order and the
/// first one that is not `linearizable` decides the result.
pub const Result = union(enum) {
    linearizable,
    not_linearizable: Violation,
    /// The search budget ran out.
    unknown: struct { partition: u64 },
};

fn partitionOf(comptime M: type, input: M.Input) u64 {
    if (@hasDecl(M, "partition")) return M.partition(input);
    return 0;
}

/// Checks `h`. Allocates scratch memory from `gpa` only.
pub fn check(gpa: Allocator, comptime M: type, h: *const History(M), options: Options) !Result {
    const ops = h.ops.items;
    // Distinct partitions, in first-seen order (deterministic).
    var parts: std.ArrayList(u64) = .empty;
    defer parts.deinit(gpa);
    for (ops) |op| {
        if (op.status == .failed) continue;
        const p = partitionOf(M, op.input);
        if (std.mem.indexOfScalar(u64, parts.items, p) == null) try parts.append(gpa, p);
    }
    var members: std.ArrayList(usize) = .empty;
    defer members.deinit(gpa);
    for (parts.items) |p| {
        members.clearRetainingCapacity();
        for (ops, 0..) |op, i| {
            if (op.status != .failed and partitionOf(M, op.input) == p) try members.append(gpa, i);
        }
        const r = try checkPartition(gpa, M, ops, members.items, options);
        switch (r) {
            .linearizable => {},
            .not_linearizable => |v| return .{ .not_linearizable = .{ .partition = p, .ops = members.items.len, .deepest = v.deepest, .stuck = v.stuck } },
            .unknown => return .{ .unknown = .{ .partition = p } },
        }
    }
    return .linearizable;
}

const none = std.math.maxInt(u32);

const Entry = struct {
    time: u64,
    /// Index into the partition's member list.
    op: u32,
    is_call: bool,
    /// For a call: index of its return entry.
    match: u32,
    prev: u32,
    next: u32,
};

fn checkPartition(gpa: Allocator, comptime M: type, ops: []const History(M).Op, members: []const usize, options: Options) !Result {
    const n = members.len;
    if (n == 0) return .linearizable;

    // Entries sorted by time; index `2n` is the list head sentinel.
    const entries = try gpa.alloc(Entry, 2 * n + 1);
    defer gpa.free(entries);
    for (members, 0..) |hi, k| {
        const op = ops[hi];
        // Pending returns sort after everything, in member order.
        const ret_time = if (op.status == .pending) std.math.maxInt(u64) - (n - k) else op.ret;
        entries[2 * k] = .{ .time = op.call, .op = @intCast(k), .is_call = true, .match = 0, .prev = 0, .next = 0 };
        entries[2 * k + 1] = .{ .time = ret_time, .op = @intCast(k), .is_call = false, .match = 0, .prev = 0, .next = 0 };
    }
    std.mem.sort(Entry, entries[0 .. 2 * n], {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return a.time < b.time;
        }
    }.less);
    const ret_of = try gpa.alloc(u32, n);
    defer gpa.free(ret_of);
    for (entries[0 .. 2 * n], 0..) |e, i| {
        if (!e.is_call) ret_of[e.op] = @intCast(i);
    }
    for (entries[0 .. 2 * n]) |*e| {
        if (e.is_call) e.match = ret_of[e.op];
    }
    const head: u32 = @intCast(2 * n);
    entries[head] = .{ .time = 0, .op = none, .is_call = false, .match = 0, .prev = none, .next = 0 };
    for (0..2 * n) |i| {
        entries[i].prev = if (i == 0) head else @intCast(i - 1);
        entries[i].next = if (i + 1 == 2 * n) none else @intCast(i + 1);
    }

    const linearized = try gpa.alloc(bool, n);
    defer gpa.free(linearized);
    @memset(linearized, false);

    var completed_left: usize = 0;
    for (members) |hi| {
        if (ops[hi].status == .ok) completed_left += 1;
    }

    // Visited (set of linearized operations, state) pairs, found by a hash
    // of both and compared exactly: a hash collision must not make the
    // search skip a configuration it has not seen.
    const Seen = struct { words: []u64, state: M.State, next: ?*@This() };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var cache: std.AutoHashMapUnmanaged(u64, *Seen) = .empty;
    defer cache.deinit(gpa);
    const words = try gpa.alloc(u64, (n + 63) / 64);
    defer gpa.free(words);
    @memset(words, 0);

    const Frame = struct { call: u32, state: M.State, zobrist: u64 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);

    var state = M.init();
    var zobrist: u64 = 0;
    var deepest: usize = 0;
    var stuck: usize = members[0];
    var steps: u64 = 0;
    var cur = entries[head].next;

    while (true) {
        if (completed_left == 0) return .linearizable;
        steps += 1;
        if (steps > options.steps_max) return .{ .unknown = .{ .partition = 0 } };
        if (cur == none) {
            // Only pending operations remain unplaced beyond this point but
            // a completed one is still unlinearized: backtrack.
            if (stack.items.len == 0) return .{ .not_linearizable = .{ .partition = 0, .ops = n, .deepest = deepest, .stuck = stuck } };
            cur = backtrack(M, entries, &stack, &state, &zobrist, linearized, words, ops, members, &completed_left);
            continue;
        }
        const e = entries[cur];
        if (e.is_call) {
            const op = ops[members[e.op]];
            if (M.step(state, op.input, op.output)) |next_state| {
                const z = zobrist ^ decide.splitmix64(@as(u64, e.op) +% 0x51ed);
                const key = decide.mix(z, M.hash(next_state));
                const gop = try cache.getOrPut(gpa, key);
                var seen = false;
                if (gop.found_existing) {
                    var p: ?*Seen = gop.value_ptr.*;
                    while (p) |v| : (p = v.next) {
                        if (sameSetWith(v.words, words, e.op) and stateEql(M, v.state, next_state)) {
                            seen = true;
                            break;
                        }
                    }
                }
                if (!seen) {
                    const v = try arena.allocator().create(Seen);
                    v.* = .{ .words = try arena.allocator().dupe(u64, words), .state = next_state, .next = if (gop.found_existing) gop.value_ptr.* else null };
                    v.words[e.op / 64] |= @as(u64, 1) << @intCast(e.op % 64);
                    gop.value_ptr.* = v;
                    try stack.append(gpa, .{ .call = cur, .state = state, .zobrist = zobrist });
                    state = next_state;
                    zobrist = z;
                    linearized[e.op] = true;
                    words[e.op / 64] |= @as(u64, 1) << @intCast(e.op % 64);
                    if (op.status == .ok) completed_left -= 1;
                    lift(entries, cur);
                    if (stack.items.len > deepest) deepest = stack.items.len;
                    cur = entries[head].next;
                    continue;
                }
            }
            cur = e.next;
        } else {
            // A return: its operation must be linearized before anything
            // after this point. It is not, so backtrack.
            if (stack.items.len >= deepest) stuck = members[e.op];
            if (stack.items.len == 0) return .{ .not_linearizable = .{ .partition = 0, .ops = n, .deepest = deepest, .stuck = stuck } };
            cur = backtrack(M, entries, &stack, &state, &zobrist, linearized, words, ops, members, &completed_left);
        }
    }
}

fn lift(entries: []Entry, call: u32) void {
    const c = entries[call];
    entries[c.prev].next = c.next;
    if (c.next != none) entries[c.next].prev = c.prev;
    const r = entries[c.match];
    entries[r.prev].next = r.next;
    if (r.next != none) entries[r.next].prev = r.prev;
}

fn unlift(entries: []Entry, call: u32) void {
    // Reverse order of `lift` (dancing links).
    const r_idx = entries[call].match;
    const r = entries[r_idx];
    entries[r.prev].next = r_idx;
    if (r.next != none) entries[r.next].prev = r_idx;
    const c = entries[call];
    entries[c.prev].next = call;
    if (c.next != none) entries[c.next].prev = call;
}

fn backtrack(
    comptime M: type,
    entries: []Entry,
    stack: anytype,
    state: *M.State,
    zobrist: *u64,
    linearized: []bool,
    words: []u64,
    ops: []const History(M).Op,
    members: []const usize,
    completed_left: *usize,
) u32 {
    const f = stack.pop().?;
    state.* = f.state;
    zobrist.* = f.zobrist;
    const e = entries[f.call];
    linearized[e.op] = false;
    words[e.op / 64] &= ~(@as(u64, 1) << @intCast(e.op % 64));
    if (ops[members[e.op]].status == .ok) completed_left.* += 1;
    unlift(entries, f.call);
    return e.next;
}

/// `seen` is the set `current` would be with operation `op` added.
fn sameSetWith(seen: []const u64, current: []const u64, op: u32) bool {
    for (seen, current, 0..) |a, b, i| {
        const add: u64 = if (i == op / 64) @as(u64, 1) << @intCast(op % 64) else 0;
        if (a != b | add) return false;
    }
    return true;
}

fn stateEql(comptime M: type, a: M.State, b: M.State) bool {
    if (comptime @hasDecl(M, "eql")) return M.eql(a, b);
    // By address, two equal states would never meet, and the search would
    // lose its memory of them.
    if (comptime holdsPointer(M.State)) @compileError("lin: a model whose State holds a pointer or slice needs fn eql(a: State, b: State) bool");
    return std.meta.eql(a, b);
}

fn holdsPointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .array => |a| holdsPointer(a.child),
        .optional => |o| holdsPointer(o.child),
        .error_union => |e| holdsPointer(e.payload),
        .@"struct" => |st| inline for (st.fields) |f| {
            if (holdsPointer(f.type)) break true;
        } else false,
        .@"union" => |u| inline for (u.fields) |f| {
            if (holdsPointer(f.type)) break true;
        } else false,
        else => false,
    };
}

/// Checks `h` and, on a violation, prints the partition (if `report`) and
/// returns `error.NotLinearizable`. `error.LinearizabilityUnknown` if the
/// search budget ran out.
pub fn expectLinearizable(gpa: Allocator, comptime M: type, h: *const History(M), report: bool) !void {
    switch (try check(gpa, M, h, .{})) {
        .linearizable => {},
        .not_linearizable => |v| {
            if (report) h.dump(v);
            return error.NotLinearizable;
        },
        .unknown => return error.LinearizabilityUnknown,
    }
}

// ----------------------------------------------------------------------
// Ready-made models

/// A single read/write/compare-and-set register, initially 0.
pub const Register = struct {
    pub const State = u64;
    /// An operation on the register. `cas` writes `to` only if the value is `from`.
    pub const Input = union(enum) {
        read,
        write: u64,
        cas: struct { from: u64, to: u64 },
    };
    /// What an operation returned: `value` for a read, `ok` for a write, and
    /// `cas` (whether the swap happened) for a compare-and-set.
    pub const Output = union(enum) {
        value: u64,
        ok,
        cas: bool,
    };

    /// The initial state: the register holds 0.
    pub fn init() State {
        return 0;
    }

    /// The state is its own hash (the register's value).
    pub fn hash(s: State) u64 {
        return s;
    }

    /// The state after applying `input` to `s`, or null if `output` cannot be
    /// its result in `s`: a read of another value, or a `cas` reporting the
    /// wrong outcome. A null `output` (unknown outcome) is always accepted.
    /// The output of a write is not inspected.
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        switch (input) {
            .read => {
                const out = output orelse return s;
                return if (out == .value and out.value == s) s else null;
            },
            .write => |v| return v,
            .cas => |c| {
                const succeeded = s == c.from;
                if (output) |out| {
                    if (out != .cas or out.cas != succeeded) return null;
                }
                return if (succeeded) c.to else s;
            },
        }
    }
};

/// A map of independent registers (checked one key at a time).
pub const Kv = struct {
    pub const State = u64;
    /// A `Register` operation applied to the register stored under `key`.
    pub const Input = struct { key: u64, op: Register.Input };
    pub const Output = Register.Output;

    /// The initial state of one key: every key starts at 0.
    pub fn init() State {
        return 0;
    }

    /// The state is its own hash (the value of the key being checked).
    pub fn hash(s: State) u64 {
        return s;
    }

    /// Operations on different keys are independent, so the key is the partition.
    pub fn partition(input: Input) u64 {
        return input.key;
    }

    /// `Register.step` on the one key of the partition being checked; `s` is
    /// that key's value and `input.key` is not consulted.
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        return Register.step(s, input.op, output);
    }
};

// ----------------------------------------------------------------------
// Tests

const testing = std.testing;

test "sequential register history is linearizable" {
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    const a = try h.invoke(0, .{ .write = 5 });
    h.ok(a, .ok);
    const b = try h.invoke(0, .read);
    h.ok(b, .{ .value = 5 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Register, &h, .{}));
}

test "states whose hashes collide are still told apart (revision 175)" {
    // Every state hashes alike. Two orders of the concurrent writes reach
    // the same set of operations in different states; only the second
    // order (2, then 1) explains the read. A search that knew states by
    // their hash alone skipped it and called the history not linearizable.
    const Colliding = struct {
        pub const State = Register.State;
        pub const Input = Register.Input;
        pub const Output = Register.Output;
        pub fn init() State {
            return Register.init();
        }
        pub fn hash(_: State) u64 {
            return 0;
        }
        pub fn step(s: State, input: Input, output: ?Output) ?State {
            return Register.step(s, input, output);
        }
    };
    var h = History(Colliding).init(testing.allocator);
    defer h.deinit();
    const w1 = try h.invoke(0, .{ .write = 1 });
    const w2 = try h.invoke(1, .{ .write = 2 });
    h.ok(w1, .ok);
    h.ok(w2, .ok);
    const r = try h.invoke(2, .read);
    h.ok(r, .{ .value = 1 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Colliding, &h, .{}));
}

test "a stale read after a completed write is not linearizable" {
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    const w = try h.invoke(0, .{ .write = 1 });
    h.ok(w, .ok);
    const r = try h.invoke(1, .read);
    h.ok(r, .{ .value = 0 });
    const res = try check(testing.allocator, Register, &h, .{});
    try testing.expect(res == .not_linearizable);
    try testing.expectEqual(@as(usize, 1), res.not_linearizable.stuck);
}

test "concurrent operations may be ordered either way" {
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    const w = try h.invoke(0, .{ .write = 1 });
    const r = try h.invoke(1, .read); // overlaps the write
    h.ok(r, .{ .value = 1 });
    h.ok(w, .ok);
    const r2 = try h.invoke(1, .read);
    h.ok(r2, .{ .value = 1 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Register, &h, .{}));
}

test "a pending write may or may not have happened" {
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    _ = try h.invoke(0, .{ .write = 9 }); // never answered
    const r1 = try h.invoke(1, .read);
    h.ok(r1, .{ .value = 0 });
    const r2 = try h.invoke(1, .read);
    h.ok(r2, .{ .value = 9 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Register, &h, .{}));
    // ...but it cannot un-happen.
    const r3 = try h.invoke(1, .read);
    h.ok(r3, .{ .value = 0 });
    try testing.expect((try check(testing.allocator, Register, &h, .{})) == .not_linearizable);
}

test "failed operations are ignored; cas outcomes are checked" {
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    const f = try h.invoke(0, .{ .write = 3 });
    h.failed(f);
    const c = try h.invoke(0, .{ .cas = .{ .from = 0, .to = 4 } });
    h.ok(c, .{ .cas = true });
    const c2 = try h.invoke(0, .{ .cas = .{ .from = 0, .to = 5 } });
    h.ok(c2, .{ .cas = true }); // impossible: the value is 4
    try testing.expect((try check(testing.allocator, Register, &h, .{})) == .not_linearizable);
}

test "kv partitions are checked independently" {
    var h = History(Kv).init(testing.allocator);
    defer h.deinit();
    // Many concurrent writers across keys: a single partition would blow up.
    var ids: [40]usize = undefined;
    for (&ids, 0..) |*id, i| id.* = try h.invoke(@intCast(i), .{ .key = i % 4, .op = .{ .write = i } });
    for (ids, 0..) |id, i| {
        _ = i;
        h.ok(id, .ok);
    }
    const r = try h.invoke(99, .{ .key = 2, .op = .read });
    h.ok(r, .{ .value = 38 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Kv, &h, .{}));
    const bad = try h.invoke(99, .{ .key = 3, .op = .read });
    h.ok(bad, .{ .value = 2 }); // key 3 was last written... any of 3,7,..,39 concurrently; 2 never
    const res = try check(testing.allocator, Kv, &h, .{});
    try testing.expect(res == .not_linearizable);
    try testing.expectEqual(@as(u64, 3), res.not_linearizable.partition);
}
