//! plan4.md M1 (revision 194): linearizability histories recorded through
//! the simulator (`Env.linRecorder`), so that `exhaustive`'s partial-order
//! reduction and state merging see them.

const std = @import("std");
const tardis = @import("../root.zig");
const lin = tardis.lin;
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

const H = lin.History(lin.Register);

/// Every draw narrow: the scheduler's choices are the only ones.
const model: tardis.Options = .{
    .nodes = 3,
    .swarm = false,
    .preempt_ppm = 0,
    .async_inline_ppm = 0,
    .faults = .{
        .short_io_ppm = 0,
        .spurious_wakeup_ppm = 0,
        .io_latency_min_ns = 1_000,
        .io_latency_max_ns = 1_000,
    },
};

const K = lin.History(lin.Kv);

/// Writes its own key `n` times, a millisecond apart.
fn keyWriter(io: Io, h: *K, key: u64, n: usize) !void {
    for (0..n) |i| {
        try io.sleep(.fromMilliseconds(1), .awake);
        h.ok(try h.invoke(@intCast(key), .{ .key = key, .op = .{ .write = i } }), .ok);
    }
}

/// The distinct real-time orders of operations the executions of one
/// search recorded.
var orders: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;

fn orderOf(h: *const K) u64 {
    var w = std.hash.Wyhash.init(0);
    for (h.ops.items) |op| std.hash.autoHash(&w, .{ op.client, op.call, op.ret });
    return w.final();
}

const writes = 3;

fn writers(env: *Env, recorded: bool) !void {
    const io = env.io;
    var h = if (recorded) K.initRecorded(gpa, env.linRecorder()) else K.init(gpa);
    defer h.deinit();
    try env.spawnOn(1, keyWriter, .{ io, &h, 1, writes });
    try env.spawnOn(2, keyWriter, .{ io, &h, 2, writes });
    try io.sleep(.fromMilliseconds(10), .awake);
    try orders.put(gpa, orderOf(&h), {});
    try lin.expectLinearizable(gpa, lin.Kv, &h, true);
}

fn writersRecorded(env: *Env) !void {
    return writers(env, true);
}

fn writersInMemory(env: *Env) !void {
    return writers(env, false);
}

fn ordersSeen(comptime body: fn (*Env) anyerror!void, x: tardis.ExhaustiveOptions) !struct { usize, tardis.ExhaustiveResult } {
    orders.clearRetainingCapacity();
    const r = try tardis.exhaustive(gpa, body, model, x);
    try testing.expectEqual(@as(?anyerror, null), r.failure);
    try testing.expect(r.complete);
    return .{ orders.count(), r };
}

test "lin recorded: reduction and merging keep every order of recorded operations (revision 194)" {
    defer orders.deinit(gpa);
    const full = try ordersSeen(writersRecorded, .{ .depth_max = 12 });
    const reduced = try ordersSeen(writersRecorded, .{ .depth_max = 12, .reduce = true });
    const merged = try ordersSeen(writersRecorded, .{ .depth_max = 12, .merge = true });
    const in_memory = try ordersSeen(writersInMemory, .{ .depth_max = 12, .reduce = true });
    // Measured: 16 executions, 8 orders of the six writes; recorded, 9
    // with reduction (3 pruned, of steps that record nothing) and 9 with
    // merging, every order kept. In test memory alone, reduction ran 5
    // executions and saw 4 orders.
    try testing.expectEqual(@as(u32, 16), full[1].executions);
    try testing.expectEqual(full[0], reduced[0]);
    try testing.expectEqual(full[0], merged[0]);
    // Merging alone lost no order here in test memory either (8 orders
    // in 9 executions, as recorded; also with one or two writes each).
    // In test memory alone reduction loses some of them: a pruned
    // execution differed only in the order of the writes. (With a
    // security layer nothing commutes, `-Dsec`.)
    if (!tardis.security_by_default) try testing.expect(in_memory[0] < full[0]);
}

var kept: ?H = null;

fn keepsHistory(env: *Env) !void {
    if (kept == null) kept = H.initRecorded(gpa, env.linRecorder());
    const h = &kept.?;
    h.ok(try h.invoke(0, .{ .write = 1 }), .ok);
    try lin.expectLinearizable(gpa, lin.Register, h, false);
}

test "lin recorded: a history kept from an earlier run is refused (revision 194)" {
    defer if (kept) |*h| {
        h.deinit();
        kept = null;
    };
    try testing.expectError(error.HistoryMisrecorded, tardis.check(gpa, keepsHistory, .{ .iterations = 3, .report = false, .determinism_check_every = 0 }));
}

fn stamped(env: *Env) !void {
    const io = env.io;
    var h = H.initRecorded(gpa, env.linRecorder());
    defer h.deinit();
    try io.sleep(.fromMilliseconds(2), .awake);
    const id = try h.invoke(0, .{ .write = 3 });
    try io.sleep(.fromMilliseconds(5), .awake);
    h.ok(id, .ok);
    try env.always("the call is stamped with its virtual time", h.ops.items[0].call_ns >= 2 * std.time.ns_per_ms);
    try env.always("the return too", h.ops.items[0].ret_ns >= h.ops.items[0].call_ns + 5 * std.time.ns_per_ms);
    try lin.expectLinearizable(gpa, lin.Register, &h, true);
}

test "lin recorded: events carry virtual time, and runs repeat (revision 194)" {
    try tardis.check(gpa, stamped, .{ .iterations = 20, .determinism_check_every = 1 });
}

/// A model whose input holds slices of slices, hashed through every one.
const Names = struct {
    pub const State = u64;
    pub const Input = struct { names: []const []const u8 };
    pub const Output = u64;
    pub fn init() State {
        return 0;
    }
    pub fn hash(s: State) u64 {
        return s;
    }
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        const n = s + input.names.len;
        if (output) |o| if (o != n) return null;
        return n;
    }
};

fn namesBody(env: *Env) !void {
    var h = lin.History(Names).initRecorded(gpa, env.linRecorder());
    defer h.deinit();
    // Fresh copies each run: their addresses differ, their bytes do not.
    const a = try gpa.dupe(u8, "alpha");
    defer gpa.free(a);
    const b = try gpa.dupe(u8, "beta");
    defer gpa.free(b);
    const names = [_][]const u8{ a, b };
    h.ok(try h.invoke(0, .{ .names = &names }), 2);
    try lin.expectLinearizable(gpa, Names, &h, true);
}

test "lin recorded: inputs are hashed by what they hold, so runs repeat (revision 194)" {
    try tardis.check(gpa, namesBody, .{ .iterations = 10, .determinism_check_every = 1 });
}

var outlived: ?H = null;

fn recordsOne(env: *Env) !void {
    if (outlived != null) return;
    outlived = H.initRecorded(gpa, env.linRecorder());
    outlived.?.ok(try outlived.?.invoke(0, .{ .write = 1 }), .ok);
}

test "lin recorded: a history checked after its run's simulator is gone is refused (revision 194)" {
    defer if (outlived) |*h| {
        h.deinit();
        outlived = null;
    };
    try tardis.check(gpa, recordsOne, .{ .iterations = 1, .determinism_check_every = 0 });
    try testing.expectError(error.HistoryMisrecorded, lin.check(gpa, lin.Register, &outlived.?, .{}));
}
