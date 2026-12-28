//! Linearizability checking (plan §9 M4), in the style of Porcupine.
//!
//! Record a history of operations as the test runs (`History.invoke`, then
//! `ok`, `failed`, `indefinite`, or nothing for an operation whose outcome
//! is unknown), then ask whether some total order of the operations both
//! respects real time (an operation that returned before another was
//! invoked comes first) and is a legal sequential execution of a model.
//!
//! In a simulated test, record through the simulator
//! (`History.initRecorded(gpa, env.linRecorder())`; revision 194): each
//! event is then also an event of the run. `tardis.exhaustive`'s `reduce`
//! never swaps two steps across one, and its `merge` tells two states apart
//! by the histories recorded so far. A history in test memory alone is
//! shared memory the simulator does not see: `reduce` can then run one
//! order of two operations on different nodes and never the other, and
//! `merge` compares states without it.
//! `check` also refuses a recorded history whose events did not come from
//! the run being checked, in the order the run made them: one kept from an
//! earlier run or iteration, filled by two runs, or recorded once its
//! simulator was gone. Whether the test recorded each call and return at
//! the right moment (not early, not late) is still the test's to get
//! right.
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
//!   optionally `fn partition(input: Input) u64`,
//!   optionally `fn crash(state: State, node: u32, i: u32) ?State`, for
//!   histories with crashes (`History.crash`; plan4.md M1, revision 193):
//!   the `i`-th state (`i` = 0, 1, ...) a crash of `node` may leave behind,
//!   and null after the last one. A crash usually has several: a store
//!   that acknowledges before its data is durable may keep any prefix of
//!   what it had not synced (`Log` is such a model). The search tries each.
//!   A model may not declare both `crash` and `partition` (`History` does
//!   not compile for one): one key may keep a later write while another
//!   loses an earlier one, which checking keys apart would accept.

const std = @import("std");
const Sim = @import("../sim/Sim.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");

/// Which event of a history (`Recorder`). Revision 194. Experimental
/// (docs/stability.md).
pub const Event = enum(u8) { invoke, ok, failed, indefinite, crash, check };

/// Where an event fell in the run that recorded it: the run (unique in the
/// process), the event's place in the run's trace, the task and the
/// virtual time. `run` 0: no run could record it (the simulator was
/// gone, or it was another thread's). Revision 194. Experimental
/// (docs/stability.md).
pub const Stamp = struct { run: u64, seq: u64, task: u32, ns: u64 };

/// Records a history's events as events of a simulated run
/// (`Env.linRecorder`). `content` hashes what the event carries.
/// Revision 194. Experimental (docs/stability.md).
pub const Recorder = struct {
    ctx: *anyopaque,
    stamp: *const fn (ctx: *anyopaque, event: Event, id: u64, content: u64) Stamp,
};

/// Limits for `check`.
pub const Options = struct {
    /// Search steps per partition before giving up with `.unknown`.
    steps_max: u64 = 10_000_000,
};

/// A recorded history of operations against model `M` (see the file header
/// for what a model must declare). Operations are timestamped by a logical
/// clock that ticks on every `invoke`, `ok`, `indefinite` and `crash`, so
/// call them in the order the events happened.
pub fn History(comptime M: type) type {
    if (@hasDecl(M, "crash") and @hasDecl(M, "partition")) @compileError("lin: a model with crash may not declare partition: a crash spans every key");
    return struct {
        const Self = @This();

        /// Outcome of an operation. `pending`: no answer was recorded, so it may
        /// or may not have taken effect, at any time after its call. `failed`:
        /// it definitely did not. `indefinite` (revision 193; experimental,
        /// docs/stability.md): it returned at `ret`, or a crash of its node
        /// cut it off then, without saying whether it took effect; if it did,
        /// it took effect before `ret`.
        pub const Status = enum(u8) { pending, ok, failed, indefinite };

        /// One recorded operation. `call` and `ret` are logical clock values;
        /// `output` is null unless `status` is `.ok`, and `ret` is the maximum
        /// `u64` while `status` is `.pending` or `.failed`. `node` is the node the operation
        /// ran on (revision 193; 0 unless given to `invokeOn`): a crash of
        /// that node cuts it off. `call_ns` and `ret_ns` are the virtual
        /// times of the call and of the return when the history is recorded
        /// through the simulator, else 0 (revision 194).
        pub const Op = struct {
            client: u32,
            node: u32 = 0,
            call_ns: u64 = 0,
            ret_ns: u64 = 0,
            input: M.Input,
            output: ?M.Output,
            call: u64,
            ret: u64,
            status: Status,
        };

        /// A crash of `node`, recorded by `crash` (revision 193;
        /// experimental, docs/stability.md). It happened after every event
        /// recorded before it and before every event recorded after it.
        pub const Crash = struct {
            node: u32,
            call: u64,
            ret: u64,
        };

        gpa: Allocator,
        ops: std.ArrayList(Op),
        crashes: std.ArrayList(Crash) = .empty,
        clock: u64,
        recorder: ?Recorder = null,
        /// Hashes of inputs and outputs, for the recorder; set by
        /// `initRecorded`, so a model whose types `std.hash.autoHash`
        /// cannot hash still compiles when nothing is recorded.
        hash_input: ?*const fn (M.Input) u64 = null,
        hash_output: ?*const fn (M.Output) u64 = null,
        /// The run the first recorded event came from.
        run: ?u64 = null,
        last_seq: u64 = 0,
        /// An event came from another run, or out of the run's order.
        misrecorded: bool = false,

        /// An empty history. `gpa` is kept and used by `invoke` to grow the
        /// operation list; release it with `deinit`.
        pub fn init(gpa: Allocator) Self {
            return .{ .gpa = gpa, .ops = .empty, .crashes = .empty, .clock = 0 };
        }

        /// An empty history whose events are also recorded through the
        /// simulator (`Env.linRecorder()`): see the file header. The
        /// model's `Input` and `Output` are hashed by what they hold,
        /// through every pointer (`std.hash.autoHashStrat(.DeepRecursive)`),
        /// so they must hold no cycle, float or untagged union; a model
        /// can give `fn hashInput(Input) u64` and `fn hashOutput(Output)
        /// u64` instead. The hash must not depend on addresses, or runs
        /// stop repeating. Revision 194. Experimental (docs/stability.md).
        pub fn initRecorded(gpa: Allocator, recorder: Recorder) Self {
            var h = init(gpa);
            h.recorder = recorder;
            h.hash_input = if (@hasDecl(M, "hashInput")) &M.hashInput else &hashOf(M.Input);
            h.hash_output = if (@hasDecl(M, "hashOutput")) &M.hashOutput else &hashOf(M.Output);
            return h;
        }

        fn hashOf(comptime T: type) fn (T) u64 {
            return struct {
                fn f(v: T) u64 {
                    var w = std.hash.Wyhash.init(0x6c696e);
                    std.hash.autoHashStrat(&w, v, .DeepRecursive);
                    return w.final();
                }
            }.f;
        }

        /// Records `event` through the recorder, if any; returns the
        /// virtual time, or 0.
        fn stamp(h: *Self, event: Event, id: u64, content: u64) u64 {
            const r = h.recorder orelse return 0;
            const st = r.stamp(r.ctx, event, id, content);
            if (st.run == 0) {
                h.misrecorded = true;
            } else if (h.run) |run| {
                if (st.run != run or st.seq <= h.last_seq) h.misrecorded = true;
            } else h.run = st.run;
            h.last_seq = st.seq;
            return st.ns;
        }

        /// Frees the operation list. The history must not be used afterwards.
        pub fn deinit(h: *Self) void {
            h.ops.deinit(h.gpa);
            h.crashes.deinit(h.gpa);
            h.* = undefined;
        }

        /// Records that `client` invoked `input`; returns the operation id.
        /// The operation runs on node 0.
        pub fn invoke(h: *Self, client: u32, input: M.Input) !usize {
            return h.invokeOn(0, client, input);
        }

        /// Records that `client`, on `node`, invoked `input`; returns the
        /// operation id. A `crash` of `node` while the operation is pending
        /// cuts it off. Revision 193. Experimental (docs/stability.md).
        pub fn invokeOn(h: *Self, node: u32, client: u32, input: M.Input) !usize {
            const own = Sim.ownWork();
            defer own.end();
            try h.ops.ensureUnusedCapacity(h.gpa, 1);
            h.clock += 1;
            const id = h.ops.items.len;
            const content = if (h.hash_input) |f| decide.mix(f(input), @as(u64, client) << 32 | node) else 0;
            const ns = h.stamp(.invoke, id, content);
            h.ops.appendAssumeCapacity(.{ .client = client, .node = node, .call_ns = ns, .input = input, .output = null, .call = h.clock, .ret = std.math.maxInt(u64), .status = .pending });
            Sim.orderOwn(h, true);
            Sim.orderOwn(&h.ops.items[id], true);
            return id;
        }

        /// Records that operation `id` completed with `output`.
        pub fn ok(h: *Self, id: usize, output: M.Output) void {
            const own = Sim.ownWork();
            defer own.end();
            const op = &h.ops.items[id];
            Sim.orderOwn(h, true);
            Sim.orderOwn(op, true);
            assert(op.status == .pending);
            h.clock += 1;
            op.ret_ns = h.stamp(.ok, id, if (h.hash_output) |f| f(output) else 0);
            op.output = output;
            op.ret = h.clock;
            op.status = .ok;
        }

        /// Records that operation `id` definitely did not take effect (for
        /// example, the request was refused before being sent). Operations
        /// left pending are treated as "may or may not have happened".
        /// An error after which the operation may still take effect, such
        /// as a failed `write` or `fsync` (the data may still reach the
        /// disk) or a timeout, is not this: leave such an operation pending.
        pub fn failed(h: *Self, id: usize) void {
            const own = Sim.ownWork();
            defer own.end();
            const op = &h.ops.items[id];
            Sim.orderOwn(h, true);
            Sim.orderOwn(op, true);
            assert(op.status == .pending);
            op.ret_ns = h.stamp(.failed, id, 0);
            op.status = .failed;
        }

        /// Records that operation `id` returned now without saying whether
        /// it took effect, and can no longer take effect: it did before now
        /// or not at all. Use it only for an error that ends the operation,
        /// such as a server's answer that it stopped the request at an
        /// unknown point. A failed `write` or `fsync` is not one (its data
        /// may still reach the disk later): leave that pending, and a crash
        /// of its node then cuts it off. Revision 193.
        /// Experimental (docs/stability.md).
        pub fn indefinite(h: *Self, id: usize) void {
            const own = Sim.ownWork();
            defer own.end();
            const op = &h.ops.items[id];
            Sim.orderOwn(h, true);
            Sim.orderOwn(op, true);
            assert(op.status == .pending);
            h.clock += 1;
            op.ret_ns = h.stamp(.indefinite, id, 0);
            op.ret = h.clock;
            op.status = .indefinite;
        }

        /// Records a crash of `node`, now. Every operation pending on `node`
        /// is cut off: it becomes `indefinite`, having taken effect before
        /// the crash or not at all, and must not be answered afterwards.
        /// Operations on other nodes stay pending. The check then applies
        /// one of the states `M.crash(state, node, i)` allows at this point.
        /// `M` must declare `crash`.
        /// Revision 193. Experimental (docs/stability.md).
        pub fn crash(h: *Self, node: u32) !void {
            if (comptime !@hasDecl(M, "crash")) @compileError("lin: History.crash needs a model with fn crash(state: State, node: u32, i: u32) ?State");
            const own = Sim.ownWork();
            defer own.end();
            try h.crashes.ensureUnusedCapacity(h.gpa, 1);
            Sim.orderOwn(h, true);
            for (h.ops.items) |*op| Sim.orderOwn(op, true);
            h.clock += 1;
            const ns = h.stamp(.crash, h.crashes.items.len, node);
            for (h.ops.items) |*op| {
                if (op.status != .pending or op.node != node) continue;
                op.ret = h.clock;
                op.ret_ns = ns;
                op.status = .indefinite;
            }
            h.clock += 1;
            const call = h.clock;
            h.clock += 1;
            h.crashes.appendAssumeCapacity(.{ .node = node, .call = call, .ret = h.clock });
        }

        /// Prints the operations of one partition, ordered by invocation,
        /// with the crashes among them.
        pub fn dump(h: *const Self, v: Violation) void {
            std.debug.print("tardis: linearizability violation in partition 0x{x}: no order of its {d} operations and crashes is legal (deepest partial order: {d} of them placed or left out)\n", .{ v.partition, v.ops, v.deepest });
            var c: usize = 0;
            for (h.ops.items, 0..) |op, i| {
                while (c < h.crashes.items.len and h.crashes.items[c].call < op.call) : (c += 1) h.dumpCrash(c, v);
                if (op.status == .failed or partitionOf(M, op.input) != v.partition) continue;
                const mark: []const u8 = if (v.stuck_crash == null and i == v.stuck) "  <-- cannot be placed" else "";
                switch (op.status) {
                    .pending => std.debug.print("  #{d:<4} client {d:<3} [{d}, ...)  {any} -> (unknown){s}\n", .{ i, op.client, op.call, op.input, mark }),
                    .indefinite => std.debug.print("  #{d:<4} client {d:<3} [{d}, {d}]  {any} -> (unknown){s}\n", .{ i, op.client, op.call, op.ret, op.input, mark }),
                    else => std.debug.print("  #{d:<4} client {d:<3} [{d}, {d}]  {any} -> {any}{s}\n", .{ i, op.client, op.call, op.ret, op.input, op.output.?, mark }),
                }
            }
            while (c < h.crashes.items.len) : (c += 1) h.dumpCrash(c, v);
        }

        /// Prints every operation, ordered by invocation, and the crashes.
        pub fn dumpAll(h: *const Self) void {
            var c: usize = 0;
            for (h.ops.items, 0..) |op, i| {
                while (c < h.crashes.items.len and h.crashes.items[c].call < op.call) : (c += 1) h.dumpCrash(c, null);
                if (op.output) |out| {
                    std.debug.print("  #{d:<4} client {d:<3} [{d}, {d}]  {any} -> {any}\n", .{ i, op.client, op.call, op.ret, op.input, out });
                } else std.debug.print("  #{d:<4} client {d:<3} [{d}, ...)  {any} -> (none)\n", .{ i, op.client, op.call, op.input });
            }
            while (c < h.crashes.items.len) : (c += 1) h.dumpCrash(c, null);
        }

        fn dumpCrash(h: *const Self, c: usize, violation: ?Violation) void {
            const x = h.crashes.items[c];
            const mark: []const u8 = if (violation != null and violation.?.stuck_crash == c) "  <-- no state it may leave fits" else "";
            std.debug.print("  crash of node {d} at {d}{s}\n", .{ x.node, x.call, mark });
        }
    };
}

/// Why a history is not linearizable: the partition that has no legal order
/// and how far the search got in it. Pass it to `History.dump` to print it.
pub const Violation = struct {
    partition: u64,
    /// Operations in that partition (crashes included).
    ops: usize,
    /// Most items (operations and crashes) any partial linearization
    /// placed or left out.
    deepest: usize,
    /// History index of an operation that could not be linearized before
    /// its return at the deepest point of the search. Not meaningful when
    /// `stuck_crash` is set.
    stuck: usize,
    /// Index into `History.crashes` when what could not be placed was a
    /// crash. Revision 193. Experimental (docs/stability.md).
    stuck_crash: ?usize = null,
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

/// What the search places: an operation that must be placed (it returned
/// ok), one that may be left out (pending or indefinite), or a crash, which
/// must be placed and may leave one of several states.
const Item = struct {
    call: u64,
    ret: u64,
    kind: enum { required, optional, crash },
    /// History index of the operation, or index into `History.crashes`.
    index: usize,
};

/// Checks `h`. Allocates scratch memory from `gpa` only. A history
/// recorded through the simulator must come from the run that checks it,
/// in the run's order: else `error.HistoryMisrecorded` (revision 194), as
/// for one kept from an earlier run or iteration, or filled by two runs.
pub fn check(gpa: Allocator, comptime M: type, h: *const History(M), options: Options) !Result {
    if (h.recorder) |r| {
        const st = r.stamp(r.ctx, .check, h.ops.items.len, h.crashes.items.len);
        if (h.misrecorded or st.run == 0 or (h.run != null and st.run != h.run.?)) return error.HistoryMisrecorded;
    }
    const ops = h.ops.items;
    const crashes = h.crashes.items;
    // `History.crash` does not compile for a partitioned model.
    assert(crashes.len == 0 or !@hasDecl(M, "partition"));
    // Distinct partitions, in first-seen order (deterministic).
    var parts: std.ArrayList(u64) = .empty;
    defer parts.deinit(gpa);
    for (ops) |op| {
        if (op.status == .failed) continue;
        const p = partitionOf(M, op.input);
        if (std.mem.indexOfScalar(u64, parts.items, p) == null) try parts.append(gpa, p);
    }
    if (crashes.len != 0 and parts.items.len == 0) try parts.append(gpa, 0);
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    for (parts.items) |p| {
        items.clearRetainingCapacity();
        for (ops, 0..) |op, i| {
            if (op.status == .failed or partitionOf(M, op.input) != p) continue;
            try items.append(gpa, .{
                .call = op.call,
                .ret = op.ret,
                .kind = if (op.status == .ok) .required else .optional,
                .index = i,
            });
        }
        // Crashes only in an unpartitioned history, whose one partition is 0.
        for (crashes, 0..) |c, i| try items.append(gpa, .{ .call = c.call, .ret = c.ret, .kind = .crash, .index = i });
        const r = try checkPartition(gpa, M, h, items.items, options);
        switch (r) {
            .linearizable => {},
            .not_linearizable => |v| {
                var out = v;
                out.partition = p;
                return .{ .not_linearizable = out };
            },
            .unknown => return .{ .unknown = .{ .partition = p } },
        }
    }
    return .linearizable;
}

const none = std.math.maxInt(u32);

const Entry = struct {
    time: u64,
    /// Index into the partition's item list.
    op: u32,
    is_call: bool,
    /// For a call: index of its return entry. For a return: of its call.
    match: u32,
    prev: u32,
    next: u32,
};

fn Search(comptime M: type) type {
    return struct {
        const S = @This();
        const Seen = struct { words: []u64, state: M.State, next: ?*Seen };
        /// A placed item. `alt` is the crash state tried (`M.crash`'s `i`);
        /// `dropped`: an optional operation left out rather than placed.
        const Frame = struct { call: u32, state: M.State, zobrist: u64, alt: u32, dropped: bool };

        gpa: Allocator,
        arena: Allocator,
        cache: std.AutoHashMapUnmanaged(u64, *Seen) = .empty,
        entries: []Entry,
        items: []const Item,
        words: []u64,
        stack: std.ArrayList(Frame) = .empty,
        state: M.State,
        zobrist: u64 = 0,
        required_left: usize,

        fn itemHash(k: u32) u64 {
            return decide.splitmix64(@as(u64, k) +% 0x51ed);
        }

        /// Whether the configuration "the current set with item `k`, in
        /// state `next`" is new; remembers it if so. Configurations are
        /// found by a hash of both and compared exactly: a hash collision
        /// must not make the search skip one it has not seen.
        fn fresh(s: *S, k: u32, next: M.State) !bool {
            const z = s.zobrist ^ itemHash(k);
            const gop = try s.cache.getOrPut(s.gpa, decide.mix(z, M.hash(next)));
            if (gop.found_existing) {
                var p: ?*Seen = gop.value_ptr.*;
                while (p) |v| : (p = v.next) {
                    if (sameSetWith(v.words, s.words, k) and stateEql(M, v.state, next)) return false;
                }
            }
            const v = try s.arena.create(Seen);
            v.* = .{ .words = try s.arena.dupe(u64, s.words), .state = next, .next = if (gop.found_existing) gop.value_ptr.* else null };
            v.words[k / 64] |= @as(u64, 1) << @intCast(k % 64);
            gop.value_ptr.* = v;
            return true;
        }

        fn place(s: *S, call: u32, next: M.State, alt: u32, dropped: bool) !void {
            const k = s.entries[call].op;
            try s.stack.append(s.gpa, .{ .call = call, .state = s.state, .zobrist = s.zobrist, .alt = alt, .dropped = dropped });
            s.state = next;
            s.zobrist ^= itemHash(k);
            s.words[k / 64] |= @as(u64, 1) << @intCast(k % 64);
            if (s.items[k].kind != .optional) s.required_left -= 1;
            lift(s.entries, call);
        }

        /// Undoes the last placement and says where to go on: the entry
        /// after the placed call, or the same crash with its next state.
        /// A left-out operation was the last thing tried where it was left
        /// out, so the placement before it is undone too. Null: nothing is
        /// left to try.
        fn backtrack(s: *S) ?struct { cur: u32, alt: u32 } {
            while (s.stack.pop()) |f| {
                s.state = f.state;
                s.zobrist = f.zobrist;
                const e = s.entries[f.call];
                s.words[e.op / 64] &= ~(@as(u64, 1) << @intCast(e.op % 64));
                if (s.items[e.op].kind != .optional) s.required_left += 1;
                unlift(s.entries, f.call);
                if (f.dropped) continue;
                if (s.items[e.op].kind == .crash) return .{ .cur = f.call, .alt = f.alt + 1 };
                return .{ .cur = e.next, .alt = 0 };
            }
            return null;
        }
    };
}

fn checkPartition(gpa: Allocator, comptime M: type, h: *const History(M), items: []const Item, options: Options) !Result {
    const n = items.len;
    if (n == 0) return .linearizable;
    const ops = h.ops.items;

    // Entries sorted by time; index `2n` is the list head sentinel.
    const entries = try gpa.alloc(Entry, 2 * n + 1);
    defer gpa.free(entries);
    for (items, 0..) |it, k| {
        // Pending returns sort after everything, in item order.
        const ret_time = if (it.ret == std.math.maxInt(u64)) std.math.maxInt(u64) - (n - k) else it.ret;
        entries[2 * k] = .{ .time = it.call, .op = @intCast(k), .is_call = true, .match = 0, .prev = 0, .next = 0 };
        entries[2 * k + 1] = .{ .time = ret_time, .op = @intCast(k), .is_call = false, .match = 0, .prev = 0, .next = 0 };
    }
    std.mem.sort(Entry, entries[0 .. 2 * n], {}, struct {
        fn less(_: void, a: Entry, b: Entry) bool {
            return a.time < b.time;
        }
    }.less);
    const where = try gpa.alloc([2]u32, n);
    defer gpa.free(where);
    for (entries[0 .. 2 * n], 0..) |e, i| where[e.op][@intFromBool(!e.is_call)] = @intCast(i);
    for (entries[0 .. 2 * n]) |*e| e.match = where[e.op][@intFromBool(e.is_call)];
    const head: u32 = @intCast(2 * n);
    entries[head] = .{ .time = 0, .op = none, .is_call = false, .match = 0, .prev = none, .next = 0 };
    for (0..2 * n) |i| {
        entries[i].prev = if (i == 0) head else @intCast(i - 1);
        entries[i].next = if (i + 1 == 2 * n) none else @intCast(i + 1);
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const words = try gpa.alloc(u64, (n + 63) / 64);
    defer gpa.free(words);
    @memset(words, 0);

    var required: usize = 0;
    for (items) |it| {
        if (it.kind != .optional) required += 1;
    }
    var s: Search(M) = .{ .gpa = gpa, .arena = arena.allocator(), .entries = entries, .items = items, .words = words, .state = M.init(), .required_left = required };
    defer s.cache.deinit(gpa);
    defer s.stack.deinit(gpa);

    var deepest: usize = 0;
    var stuck: ?u32 = null;
    var steps: u64 = 0;
    var cur = entries[head].next;
    var alt_start: u32 = 0;

    while (true) {
        if (s.required_left == 0) return .linearizable;
        steps += 1;
        if (steps > options.steps_max) return .{ .unknown = .{ .partition = 0 } };
        if (cur == none) {
            // Only optional operations remain unplaced beyond this point but
            // a required item is still unplaced: backtrack.
            const r = s.backtrack() orelse break;
            cur = r.cur;
            alt_start = r.alt;
            continue;
        }
        const e = entries[cur];
        const it = items[e.op];
        if (e.is_call) {
            const alt0 = alt_start;
            alt_start = 0;
            if (it.kind == .crash) {
                if (comptime @hasDecl(M, "crash")) {
                    var alt = alt0;
                    const placed = while (M.crash(s.state, h.crashes.items[it.index].node, alt)) |next| : (alt += 1) {
                        if (try s.fresh(e.op, next)) {
                            try s.place(cur, next, alt, false);
                            break true;
                        }
                    } else false;
                    if (placed) {
                        if (s.stack.items.len > deepest) deepest = s.stack.items.len;
                        cur = entries[head].next;
                        continue;
                    }
                } else unreachable;
            } else {
                const op = ops[it.index];
                if (M.step(s.state, op.input, op.output)) |next| {
                    if (try s.fresh(e.op, next)) {
                        try s.place(cur, next, 0, false);
                        if (s.stack.items.len > deepest) deepest = s.stack.items.len;
                        cur = entries[head].next;
                        continue;
                    }
                }
            }
            cur = e.next;
        } else {
            // A return: its item must be placed before anything after this
            // point. It is not. An optional operation may still be left
            // out; else backtrack.
            if (it.kind == .optional) {
                if (try s.fresh(e.op, s.state)) {
                    try s.place(e.match, s.state, 0, true);
                    if (s.stack.items.len > deepest) deepest = s.stack.items.len;
                    cur = entries[head].next;
                    continue;
                }
            } else if (stuck == null or s.stack.items.len >= deepest) stuck = e.op;
            const r = s.backtrack() orelse break;
            cur = r.cur;
            alt_start = r.alt;
        }
    }
    // A required item's return always blocks before the search ends.
    const blocked = items[stuck.?];
    return .{ .not_linearizable = .{
        .partition = 0,
        .ops = n,
        .deepest = deepest,
        .stuck = if (blocked.kind == .crash) std.math.maxInt(usize) else blocked.index,
        .stuck_crash = if (blocked.kind == .crash) blocked.index else null,
    } };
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
        .@"struct" => |st| inline for (st.field_types) |f| {
            if (holdsPointer(f)) break true;
        } else false,
        .@"union" => |u| inline for (u.field_types) |f| {
            if (holdsPointer(f)) break true;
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

/// An append-only log whose appends are acknowledged before they are
/// durable, as a write-ahead log or group commit does: `sync` makes every
/// append so far durable, and a crash keeps the durable entries plus any
/// prefix of the rest, never a later entry without an earlier one (plan4.md
/// M1's prefix durability). A `read` returns the length and a `digest` of
/// the entries. At most `capacity` entries. Revision 193. Experimental
/// (docs/stability.md).
pub const Log = struct {
    /// Entries a log may hold; one more append panics.
    pub const capacity = 32;
    /// The entries, and how many of them are durable. Entries past `len`
    /// are zero, so equal logs are equal values.
    pub const State = struct {
        len: u8 = 0,
        durable: u8 = 0,
        values: [capacity]u64 = @splat(0),
    };
    /// `append` adds an entry; `sync` makes every entry durable; `read`
    /// returns the entries' count and digest.
    pub const Input = union(enum) {
        append: u64,
        sync,
        read,
    };
    /// `ok` for `append` and `sync`; `contents` for `read`, with
    /// `digest` computed by `Log.digest` over the entries in order.
    pub const Output = union(enum) {
        ok,
        contents: struct { len: u64, digest: u64 },
    };

    /// The digest a `read` reports for `values`.
    pub fn digest(values: []const u64) u64 {
        return std.hash.Wyhash.hash(0x6c6f67, std.mem.sliceAsBytes(values));
    }

    /// The empty log.
    pub fn init() State {
        return .{};
    }

    /// A hash of the entries and of how many are durable.
    pub fn hash(s: State) u64 {
        return decide.mix(digest(s.values[0..s.len]), @as(u64, s.len) << 8 | s.durable);
    }

    /// The log after `input`, or null if `output` cannot be its result: a
    /// read of other contents, or `contents` for an append or a sync.
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        var n = s;
        switch (input) {
            .append => |v| {
                if (output) |o| if (o != .ok) return null;
                if (s.len == capacity) @panic("tardis: lin.Log holds at most 32 entries");
                n.values[n.len] = v;
                n.len += 1;
            },
            .sync => {
                if (output) |o| if (o != .ok) return null;
                n.durable = n.len;
            },
            .read => {
                const o = output orelse return s;
                if (o != .contents) return null;
                if (o.contents.len != s.len or o.contents.digest != digest(s.values[0..s.len])) return null;
            },
        }
        return n;
    }

    /// The `i`-th log a crash may leave: the durable entries and the next
    /// `i` of the others, all durable now.
    pub fn crash(s: State, node: u32, i: u32) ?State {
        _ = node;
        const keep = @as(u32, s.durable) + i;
        if (keep > s.len) return null;
        var n = s;
        n.len = @intCast(keep);
        n.durable = n.len;
        @memset(n.values[keep..], 0);
        return n;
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

fn readOf(values: []const u64) Log.Output {
    return .{ .contents = .{ .len = values.len, .digest = Log.digest(values) } };
}

fn logAfterCrash(sync_first: bool, seen: []const u64) !Result {
    var h = History(Log).init(testing.allocator);
    defer h.deinit();
    h.ok(try h.invoke(0, .{ .append = 1 }), .ok);
    if (sync_first) h.ok(try h.invoke(0, .sync), .ok);
    h.ok(try h.invoke(0, .{ .append = 2 }), .ok);
    h.ok(try h.invoke(0, .{ .append = 3 }), .ok);
    try h.crash(0);
    h.ok(try h.invoke(0, .read), readOf(seen));
    return check(testing.allocator, Log, &h, .{});
}

test "lin crash: a crash keeps the synced entries and any prefix of the rest (revision 193)" {
    // Unsynced, every prefix may survive.
    for ([_][]const u64{ &.{}, &.{1}, &.{ 1, 2 }, &.{ 1, 2, 3 } }) |seen| {
        try testing.expectEqual(Result.linearizable, try logAfterCrash(false, seen));
    }
    // A later entry without an earlier one is not a prefix.
    try testing.expect((try logAfterCrash(false, &.{ 1, 3 })) == .not_linearizable);
    try testing.expect((try logAfterCrash(false, &.{2})) == .not_linearizable);
    // A synced entry survives.
    try testing.expect((try logAfterCrash(true, &.{})) == .not_linearizable);
    try testing.expectEqual(Result.linearizable, try logAfterCrash(true, &.{ 1, 2 }));
}

test "lin crash: what a crash kept stays kept, and two crashes compose (revision 193)" {
    var h = History(Log).init(testing.allocator);
    defer h.deinit();
    h.ok(try h.invoke(0, .{ .append = 1 }), .ok);
    h.ok(try h.invoke(0, .{ .append = 2 }), .ok);
    try h.crash(0);
    h.ok(try h.invoke(0, .read), readOf(&.{1}));
    try h.crash(0);
    h.ok(try h.invoke(0, .{ .append = 5 }), .ok);
    h.ok(try h.invoke(0, .read), readOf(&.{ 1, 5 }));
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Log, &h, .{}));
    // Entry 1 survived the first crash, so the second cannot lose it.
    try h.crash(0);
    h.ok(try h.invoke(0, .read), readOf(&.{}));
    const res = try check(testing.allocator, Log, &h, .{});
    try testing.expect(res == .not_linearizable);
    try testing.expectEqual(@as(?usize, null), res.not_linearizable.stuck_crash);
}

test "lin crash: a crash with no state left to give is the one reported (revision 193)" {
    // A model whose crash leaves no state at all: the crash cannot be
    // placed, and it is what the violation names.
    const NoSurvivor = struct {
        pub const State = Log.State;
        pub const Input = Log.Input;
        pub const Output = Log.Output;
        pub fn init() State {
            return Log.init();
        }
        pub fn hash(s: State) u64 {
            return Log.hash(s);
        }
        pub fn step(s: State, input: Input, output: ?Output) ?State {
            return Log.step(s, input, output);
        }
        pub fn crash(s: State, node: u32, i: u32) ?State {
            _ = node;
            _ = i;
            _ = s;
            return null;
        }
    };
    var h = History(NoSurvivor).init(testing.allocator);
    defer h.deinit();
    h.ok(try h.invoke(0, .{ .append = 1 }), .ok);
    try h.crash(0);
    const res = try check(testing.allocator, NoSurvivor, &h, .{});
    try testing.expect(res == .not_linearizable);
    try testing.expectEqual(@as(?usize, 0), res.not_linearizable.stuck_crash);
}

test "lin crash: an operation cut off by its node's crash took effect before it or never (revision 193)" {
    for ([_]bool{ false, true }) |same_node| {
        var h = History(Log).init(testing.allocator);
        defer h.deinit();
        // Node 0 crashes; the append runs on node 0 or on node 1, and is
        // never answered.
        _ = try h.invokeOn(if (same_node) 0 else 1, 1, .{ .append = 7 });
        try h.crash(0);
        h.ok(try h.invoke(0, .read), readOf(&.{}));
        h.ok(try h.invoke(0, .read), readOf(&.{7}));
        const res = try check(testing.allocator, Log, &h, .{});
        // Cut off, it cannot appear after a read that did not see it; on
        // a node that survived, it is still in flight and can.
        if (same_node) {
            try testing.expect(res == .not_linearizable);
            try testing.expectEqual(History(Log).Status.indefinite, h.ops.items[0].status);
        } else {
            try testing.expectEqual(Result.linearizable, res);
        }
    }
}

test "lin crash: an append before the crash may survive it, cut off or not (revision 193)" {
    var h = History(Log).init(testing.allocator);
    defer h.deinit();
    _ = try h.invoke(1, .{ .append = 7 });
    try h.crash(0);
    h.ok(try h.invoke(0, .read), readOf(&.{7}));
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Log, &h, .{}));
}

test "lin: an indefinite operation took effect before its return or never (revision 193)" {
    for ([_]bool{ false, true }) |indefinite| {
        var h = History(Register).init(testing.allocator);
        defer h.deinit();
        const w = try h.invoke(0, .{ .write = 7 });
        if (indefinite) h.indefinite(w);
        h.ok(try h.invoke(1, .read), .{ .value = 0 });
        h.ok(try h.invoke(1, .read), .{ .value = 7 });
        const res = try check(testing.allocator, Register, &h, .{});
        // Pending, it may take effect late; indefinite, it returned before
        // the first read, which did not see it.
        if (indefinite) try testing.expect(res == .not_linearizable) else try testing.expectEqual(Result.linearizable, res);
    }
    // Indefinite, it may also have taken effect.
    var h = History(Register).init(testing.allocator);
    defer h.deinit();
    h.indefinite(try h.invoke(0, .{ .write = 7 }));
    h.ok(try h.invoke(1, .read), .{ .value = 7 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Register, &h, .{}));
    // Or not.
    h.ok(try h.invoke(1, .{ .write = 8 }), .ok);
    h.ok(try h.invoke(1, .read), .{ .value = 8 });
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Register, &h, .{}));
}

test "lin crash: a failed sync may or may not have made the entries durable (revision 193)" {
    for ([_][]const u64{ &.{}, &.{1} }) |seen| {
        var h = History(Log).init(testing.allocator);
        defer h.deinit();
        h.ok(try h.invoke(0, .{ .append = 1 }), .ok);
        h.indefinite(try h.invoke(0, .sync));
        try h.crash(0);
        h.ok(try h.invoke(0, .read), readOf(seen));
        try testing.expectEqual(Result.linearizable, try check(testing.allocator, Log, &h, .{}));
    }
}

test "lin crash: many concurrent appends across crashes stay within budget (revision 193)" {
    var h = History(Log).init(testing.allocator);
    defer h.deinit();
    var expect: [Log.capacity]u64 = undefined;
    var len: usize = 0;
    var v: u64 = 1;
    for (0..3) |round| {
        var ids: [6]usize = undefined;
        for (&ids, 0..) |*id, c| id.* = try h.invoke(@intCast(c), .{ .append = v + c });
        // Answered in reverse: any order of the six is allowed.
        var c: usize = ids.len;
        while (c > 0) {
            c -= 1;
            h.ok(ids[c], .ok);
        }
        // Clients append in index order here, so that is one legal order.
        for (0..ids.len) |k| {
            expect[len] = v + k;
            len += 1;
        }
        v += ids.len;
        if (round == 1) h.ok(try h.invoke(0, .sync), .ok);
        try h.crash(0);
        // The crash after the sync keeps everything up to it; the first
        // crash lost everything; the last kept two of its six.
        len = switch (round) {
            0 => 0,
            1 => len,
            else => len - 4,
        };
        h.ok(try h.invoke(0, .read), readOf(expect[0..len]));
    }
    try testing.expectEqual(Result.linearizable, try check(testing.allocator, Log, &h, .{ .steps_max = 1_000_000 }));
}
