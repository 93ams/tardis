//! `verify` that skips what another order has shown (`Skip`, revision 223),
//! against `verify` that runs everything. Part of the instrumented test
//! (`race_test.zig`): `.equivalent` has to see the program's memory.

const std = @import("std");
const tardis = @import("tardis");
const testing = std.testing;
const assert = std.debug.assert;
const gpa = testing.allocator;
const Env = tardis.Env;
const Io = std.Io;
const Kind = tardis.Verdict.Kind;

const quiet: tardis.Options = .{
    .swarm = false,
    .async_inline_ppm = 0,
    .faults = .{
        .short_io_ppm = 0,
        .spurious_wakeup_ppm = 0,
        .io_latency_min_ns = 0,
        .io_latency_max_ns = 0,
        .datagram_loss_ppm = 0,
        .datagram_duplicate_ppm = 0,
    },
    .net = .{ .latency_min_ns = 100_000, .latency_max_ns = 100_000 },
    .report = false,
    .leak_check = false,
};

// --- random programs -------------------------------------------------------

const Op = enum { read, write, add, load, store, locked, file_write, file_read, sleep, yield, heap, child, group, datagram, clock, put, get, timed, env_file, looks_file, stream, slow_disk, draw };
const Step = struct {
    op: Op,
    at: u8,

    pub fn format(s: Step, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t}{d}", .{ s.op, s.at & 1 });
    }
};
const tasks_max = 3;
const steps_max = 4;
/// By hand: more.
const programs = 101;
/// Says how many runs each took.
const loud = false;

/// The program all of whose orders are run.
var program: struct { tasks: usize, steps: usize, code: [tasks_max][steps_max]Step } = undefined;
/// What the program ended with, in all its executions.
var ends: std.AutoHashMapUnmanaged(u64, void) = .empty;

const home: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 700 } };

const World = struct {
    socket: Io.net.Socket = undefined,
    queue: Io.Queue(u8) = undefined,
    room: [1]u8 = undefined,
    word: u32 = 0,
    plain: [2]u64 = @splat(0),
    atomic: [2]tardis.atomic.Value(u64) = @splat(.init(0)),
    mutex: Io.Mutex = .init,
    held: u64 = 0,
    saw: [tasks_max]u64 = @splat(0),

    /// One that a fault ends has seen that.
    fn one(w: *World, env: *Env, me: usize, s: Step) anyerror!void {
        w.does(env, me, s) catch |err| {
            w.saw[me] = w.saw[me] *% 31 +% @intFromError(err);
        };
    }

    fn does(w: *World, env: *Env, me: usize, s: Step) anyerror!void {
        const io = env.io;
        const saw = &w.saw[me];
        const x = s.at & 1;
        switch (s.op) {
            .read => saw.* = saw.* *% 31 +% w.plain[x] +% 1,
            .write => w.plain[x] = saw.* *% 7 +% me + 1,
            .add => saw.* = saw.* *% 31 +% w.atomic[x].fetchAdd(me + 1, .seq_cst),
            .load => saw.* = saw.* *% 31 +% w.atomic[x].load(.seq_cst),
            .store => w.atomic[x].store(saw.* +% me, .seq_cst),
            .locked => {
                try w.mutex.lock(io);
                defer w.mutex.unlock(io);
                const was = w.held;
                tardis.sync.point(io);
                w.held = was *% 5 +% me + 1;
            },
            .file_write => {
                var f = try env.dir.createFile(io, "f", .{ .truncate = false });
                defer f.close(io);
                try f.writePositionalAll(io, &.{@intCast((saw.* *% 4 + me) & 0x7f)}, x);
            },
            .file_read => {
                var b: [2]u8 = @splat(0);
                var f = env.dir.openFile(io, "f", .{}) catch return;
                defer f.close(io);
                saw.* = saw.* *% 31 +% try f.readPositionalAll(io, &b, 0) +% b[x];
            },
            .sleep => try io.sleep(.fromMicroseconds(1 + x), .awake),
            .yield => tardis.sync.point(io),
            .heap => {
                // Which block it gets depends on who else has some.
                const p = try env.allocator.create(u64);
                p.* = me;
                tardis.sync.point(io);
                saw.* = saw.* *% 31 +% p.*;
                env.allocator.destroy(p);
            },
            .child => {
                var c = try io.concurrent(bump, .{ w, x });
                c.await(io);
            },
            .group => {
                var g: Io.Group = .init;
                try g.concurrent(io, bump, .{ w, x });
                try g.concurrent(io, bump, .{ w, x });
                try g.await(io);
            },
            .datagram => try w.socket.send(io, &home, &.{@intCast(me)}),
            .clock => saw.* = saw.* *% 31 +% @as(u64, @intCast(Io.Clock.awake.now(io).nanoseconds)),
            .put => _ = try w.queue.put(io, &.{@intCast(me)}, 0),
            .get => {
                var b: [1]u8 = undefined;
                const n = try w.queue.get(io, &b, 0);
                saw.* = saw.* *% 31 +% n * (@as(u64, b[0]) + 1);
            },
            // Through the test's own way, which is no call of `std.Io`.
            .env_file => try env.seedFile("f", &.{ @intCast(me + 1), x }),
            .looks_file => saw.* = saw.* *% 31 +% env.stats().disk_write_bytes,
            // What the other's next step takes, by the test's own hand.
            .slow_disk => env.slowDisk(0, 500),
            .draw => saw.* = saw.* *% 31 +% (try env.fuzz(u8)),
            // To whoever takes it, in the order they came.
            .stream => {
                const c = try home.connect(io, .{ .mode = .stream });
                defer c.close(io);
                var buf: [1]u8 = undefined;
                var out = c.writer(io, &buf);
                try out.interface.writeByte(@intCast(me));
                try out.interface.flush();
            },
            // Until another writes, or not at all.
            .timed => {
                io.futexWaitTimeout(u32, &w.word, 0, .{ .duration = .{ .raw = .fromMicroseconds(1 + x), .clock = .awake } }) catch {};
                @atomicStore(u32, &w.word, 1, .seq_cst);
                io.futexWake(u32, &w.word, 1);
            },
        }
    }

    fn bump(w: *World, x: u8) void {
        w.plain[x] = w.plain[x] *% 3 +% 1;
    }

    fn run(w: *World, env: *Env, me: usize) anyerror!void {
        for (program.code[me][0..program.steps]) |s| {
            try w.one(env, me, s);
            tardis.sync.point(env.io);
        }
    }
};

fn runsProgram(env: *Env) !void {
    var w: World = .{};
    w.queue = .init(&w.room);
    w.socket = try home.bind(env.io, .{ .mode = .dgram });
    defer w.socket.close(env.io);
    var server = try home.listen(env.io, .{});
    defer server.deinit(env.io);
    var g: [tasks_max]Io.Future(anyerror!void) = undefined;
    for (g[0..program.tasks], 0..) |*f, i| f.* = try env.io.concurrent(World.run, .{ &w, env, i });
    for (g[0..program.tasks]) |*f| try f.await(env.io);
    var h: u64 = env.nowNs();
    for (w.saw ++ w.plain) |v| h = tardis.decide.mix(h, v);
    for (&w.atomic) |*a| h = tardis.decide.mix(h, a.load(.seq_cst));
    h = tardis.decide.mix(h, w.held);
    if (env.dir.openFile(env.io, "f", .{})) |f| {
        defer f.close(env.io);
        var b: [2]u8 = @splat(0);
        h = tardis.decide.mix(h, f.readPositionalAll(env.io, &b, 0) catch 9);
        h = tardis.decide.mix(h, @as(u64, b[0]) << 8 | b[1]);
    } else |_| {}
    for (program.code[0..program.tasks]) |*t| for (t[0..program.steps]) |x| if (x.op == .stream) {
        const c = server.accept(env.io) catch break;
        defer c.close(env.io);
        var b: [1]u8 = undefined;
        var in = c.reader(env.io, &b);
        h = tardis.decide.mix(h, in.interface.takeByte() catch 77);
    };
    // Who sent, in the order it came.
    for (0..tasks_max * steps_max) |_| {
        var b: [8]u8 = undefined;
        const m = w.socket.receiveTimeout(env.io, &b, .{ .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake } }) catch break;
        h = tardis.decide.mix(h, m.data[0]);
    }
    try ends.put(std.heap.page_allocator, h, {});
}

const Found = struct { verdict: tardis.Verdict, ends: std.AutoHashMapUnmanaged(u64, void) };

fn search(skip: tardis.Skip, preemptions: ?u16, latency: u64, errors: bool) !Found {
    ends = .empty;
    var o = quiet;
    o.faults.io_latency_min_ns = latency;
    o.faults.io_latency_max_ns = latency;
    o.faults.io_error_ppm = if (errors) 1000 else 0;
    const v = try tardis.verify(gpa, runsProgram, o, .{ .skip = skip, .depth_max = 40, .preemptions_max = preemptions, .faults_max = 1, .executions_max = 8_000 });
    return .{ .verdict = v, .ends = ends };
}

/// The program under all three settings: null if it is too large to run whole.
fn compare(preemptions: ?u16, latency: u64, errors: bool) !?struct { ends: usize, runs: [3]u64 } {
    var all = try search(.nothing, preemptions, latency, errors);
    defer all.ends.deinit(std.heap.page_allocator);
    if (all.verdict.verdict == .not_refuted) return null;
    var runs: [3]u64 = .{ all.verdict.search.executions, 0, 0 };
    for (runs[1..], [_]tardis.Skip{ .repeats, .equivalent }) |*n, skip| {
        var f = try search(skip, preemptions, latency, errors);
        defer f.ends.deinit(std.heap.page_allocator);
        n.* = f.verdict.search.executions;
        errdefer std.debug.print("skipping {t}: {t} and {d} ends, not {t} and {d}\n", .{ skip, f.verdict.verdict, f.ends.count(), all.verdict.verdict, all.ends.count() });
        try testing.expectEqual(all.verdict.verdict, f.verdict.verdict);
        try testing.expectEqual(all.ends.count(), f.ends.count());
        var it = f.ends.keyIterator();
        while (it.next()) |e| try testing.expect(all.ends.contains(e.*));
    }
    return .{ .ends = all.ends.count(), .runs = runs };
}

/// Mostly what two tasks can see of each other.
const usual = [_]Op{ .read, .read, .write, .write, .add, .load, .store, .locked };

test "verify: random programs end in the same ways whatever is skipped" {
    var prng: std.Random.DefaultPrng = .init(0x223);
    const r = prng.random();
    var runs: [3]u64 = @splat(0);
    var several: usize = 0;
    var compared: usize = 0;
    for (0..programs) |n| {
        program.tasks = 2 + @as(usize, @intFromBool(n % 4 == 0));
        program.steps = if (program.tasks == 2) 2 + r.uintLessThan(usize, 2) else 1;
        for (&program.code) |*t| for (t) |*s| {
            s.* = .{ .op = if (r.uintLessThan(u8, 3) == 0) r.enumValue(Op) else usual[r.uintLessThan(usize, usual.len)], .at = r.int(u8) };
        };
        const preemptions: u16 = if (n % 3 == 0) 1 else 2;
        errdefer for (program.code[0..program.tasks]) |*t| {
            std.debug.print("program {d}, {d} preemptions:", .{ n, preemptions });
            for (t[0..program.steps]) |x| std.debug.print(" {f}", .{x});
            std.debug.print("\n", .{});
        };
        const found = try compare(preemptions, if (n % 5 == 0) 700 else 0, n % 4 == 1) orelse continue;
        compared += 1;
        several += @intFromBool(found.ends > 1);
        for (&runs, found.runs) |*total, x| total.* += x;
        if (loud) std.debug.print("{d}: {d} tasks {d} steps {d} preemptions: {d} ends; {any}\n", .{ n, program.tasks, program.steps, preemptions, found.ends, found.runs });
    }
    if (loud) std.debug.print("{d} compared, {d} with several ends: {any}\n", .{ compared, several, runs });
    // Of the most use where it matters: the ends differ.
    try testing.expect(several * 3 > compared);
    try testing.expect(runs[1] < runs[0]);
    if (try secured()) try testing.expectEqual(runs[0], runs[2]) else try testing.expect(runs[2] * 3 < runs[0]);
}

test "verify: programs of two kinds of steps end in the same ways whatever is skipped" {
    // With more kinds, what one tells of the order covers for another.
    var compared: usize = 0;
    var several: usize = 0;
    program.tasks = 2;
    program.steps = 2;
    for (std.enums.values(Op), 0..) |a, i| for (std.enums.values(Op)[i..]) |b| {
        const x: Step = .{ .op = a, .at = 0 };
        const y: Step = .{ .op = b, .at = 0 };
        program.code[0][0..2].* = .{ x, y };
        program.code[1][0..2].* = .{ y, x };
        errdefer std.debug.print("{t} and {t}\n", .{ a, b });
        const found = try compare(1, 0, false) orelse continue;
        compared += 1;
        several += @intFromBool(found.ends > 1);
    };
    if (loud) std.debug.print("two kinds: {d} compared, {d} with several ends\n", .{ compared, several });
    try testing.expect(compared > 200 and several > 100);
}

// --- programs one knows ----------------------------------------------------

/// With `-Dsec` the security layer is in every check. What it holds is not
/// in the states, so `.equivalent` skips nothing.
fn secured() !bool {
    const S = struct {
        var is: bool = undefined;
        fn body(env: *Env) !void {
            is = env.sim.sec != null;
        }
    };
    var o = quiet;
    o.iterations = 1;
    try tardis.check(gpa, S.body, o);
    return S.is;
}

fn same(comptime body: fn (*Env) anyerror!void, want: Kind, x: tardis.VerifyOptions) ![3]u32 {
    var runs: [3]u32 = undefined;
    for (&runs, [_]tardis.Skip{ .nothing, .repeats, .equivalent }) |*n, skip| {
        var o = x;
        o.skip = skip;
        const v = try tardis.verify(gpa, body, quiet, o);
        try testing.expectEqual(want, v.verdict);
        // A proof speaks of the cases that came up, whichever was skipped.
        try testing.expectEqual(0, v.witnesses_missing);
        n.* = v.search.executions;
    }
    return runs;
}

/// Each of two tasks looks at a balance and takes from it: the look and
/// the taking under one lock, or each under its own.
fn Account(comptime one_lock: bool) type {
    return struct {
        mutex: tardis.sync.Mutex = .init,
        balance: i32 = 100,
        refused: tardis.atomic.Value(u32) = .init(0),

        fn take(a: *@This(), io: Io, audit: *[4]u32, me: u32) void {
            // What is its own and nobody's concern.
            for (0..2) |i| {
                audit[me * 2 + i] = me;
                tardis.sync.point(io);
            }
            a.mutex.lockUncancelable(io);
            const enough = a.balance >= 80;
            if (!one_lock) {
                a.mutex.unlock(io);
                a.mutex.lockUncancelable(io);
            }
            if (enough) a.balance -= 80 else _ = a.refused.fetchAdd(1, .seq_cst);
            a.mutex.unlock(io);
        }

        fn body(env: *Env) !void {
            const io = env.io;
            var a: @This() = .{};
            var audit: [4]u32 = @splat(0);
            var x = try io.concurrent(take, .{ &a, io, &audit, 0 });
            var y = try io.concurrent(take, .{ &a, io, &audit, 1 });
            x.await(io);
            y.await(io);
            env.sometimes("one is refused", a.refused.load(.seq_cst) == 1);
            try env.always("never overdrawn", a.balance >= 0);
        }
    };
}

test "verify: a check and its use under one lock are proved in fewer runs, and under two are disproved" {
    const proof = try same(Account(true).body, .proved_within_bounds, .{ .depth_max = 40 });
    if (loud) std.debug.print("account: {any}\n", .{proof});
    try testing.expect(proof[1] < proof[0]);
    if (try secured()) try testing.expectEqual(proof[0], proof[2]) else try testing.expect(proof[2] < proof[1]);
    for ([_]tardis.Skip{ .nothing, .repeats, .equivalent }) |skip| {
        const v = try tardis.verify(gpa, Account(false).body, quiet, .{ .depth_max = 40, .skip = skip });
        try testing.expectEqual(Kind.disproved, v.verdict);
    }
}

/// Two makers and a taker over a queue, and a record of what each made that
/// none shares.
fn overQueue(env: *Env) !void {
    const io = env.io;
    const S = struct {
        fn make(q: *Io.Queue(u8), i: Io, own: *[2]u8, me: u8) !void {
            for (own, 0..) |*x, n| {
                x.* = me * 2 + @as(u8, @intCast(n));
                tardis.sync.point(i);
            }
            try q.putOne(i, me);
        }
    };
    var buf: [1]u8 = undefined;
    var q: Io.Queue(u8) = .init(&buf);
    var own: [2][2]u8 = undefined;
    var a = try io.concurrent(S.make, .{ &q, io, &own[0], 0 });
    var b = try io.concurrent(S.make, .{ &q, io, &own[1], 1 });
    const first = try q.getOne(io);
    const second = try q.getOne(io);
    try a.await(io);
    try b.await(io);
    env.sometimes("the second maker was first", first == 1);
    env.sometimes("the first maker was first", first == 0);
    try env.always("each came once", first + second == 1);
}

test "verify: a queue between tasks is proved in fewer runs" {
    const runs = try same(overQueue, .proved_within_bounds, .{ .depth_max = 40 });
    if (loud) std.debug.print("queue: {any}\n", .{runs});
    try testing.expect(runs[1] < runs[0]);
    if (try secured()) try testing.expectEqual(runs[0], runs[2]) else try testing.expect(runs[2] < runs[1]);
}

/// Memory of the test's own allocator, which no simulated thing says is
/// shared.
var outside: ?*u32 = null;

fn sharesOutside(env: *Env) !void {
    const io = env.io;
    const p = outside.?;
    p.* = 0;
    const S = struct {
        fn add(i: Io, n: *u32) void {
            const was = n.*;
            tardis.sync.point(i);
            n.* = was + 1;
        }
    };
    var a = try io.concurrent(S.add, .{ io, p });
    var b = try io.concurrent(S.add, .{ io, p });
    a.await(io);
    b.await(io);
    try env.always("no update is lost", p.* == 2);
}

test "verify: what tasks share is seen wherever it is" {
    outside = try gpa.create(u32);
    defer gpa.destroy(outside.?);
    _ = try same(sharesOutside, .disproved, .{ .depth_max = 40 });
}

// --- one thing shared at a time ---------------------------------------------

/// `first` changes something and `second` looks at it, in either order. What
/// was seen counts only if, later, two other tasks lose an update as well: a
/// run that is wrongly taken for one of the other order still goes on to an
/// end, and only what would have been drawn after it is missed. (The first
/// two programs that did this were found by review.)
fn Later(comptime T: type, comptime first: anytype, comptime second: anytype, comptime second_first: bool, comptime bad: bool, comptime apart: bool) type {
    return struct {
        t: T = undefined,
        z: u32 = 0,
        saw: bool = false,
        const Self = @This();

        fn update(io: Io, z: *u32) void {
            const was = z.*;
            tardis.sync.point(io);
            z.* = was + 1;
        }
        fn a(env: *Env, s: *Self) anyerror!void {
            try first(env, &s.t);
            // Without it the order of the two ends can tell what no hook
            // told; with it the point can.
            if (apart) tardis.sync.point(env.io);
        }
        fn b(env: *Env, s: *Self) anyerror!void {
            s.saw = try second(env, &s.t);
            if (apart) tardis.sync.point(env.io);
        }
        fn body(env: *Env) anyerror!void {
            const io = env.io;
            var s: Self = .{};
            try T.init(&s.t, env);
            var x = try io.concurrent(if (second_first) b else a, .{ env, &s });
            var y = try io.concurrent(if (second_first) a else b, .{ env, &s });
            try io.sleep(.fromMilliseconds(1), .awake);
            try x.await(io);
            try y.await(io);
            var u = try io.concurrent(update, .{ io, &s.z });
            var v = try io.concurrent(update, .{ io, &s.z });
            u.await(io);
            v.await(io);
            try env.always("not both", s.saw != bad or s.z == 2);
        }
    };
}

fn seen(comptime name: []const u8, comptime T: type) !void {
    // The heap of the first run lies elsewhere, which hides a mistake.
    var o = quiet;
    o.prime = true;
    inline for (.{ false, true }) |second_first| inline for (.{ false, true }) |bad| inline for (.{ false, true }) |apart| {
        var verdicts: [3]Kind = undefined;
        for (&verdicts, [_]tardis.Skip{ .nothing, .repeats, .equivalent }) |*v, skip| {
            v.* = (try tardis.verify(gpa, Later(T, T.a, T.b, second_first, bad, apart).body, o, .{ .skip = skip, .depth_max = 60, .preemptions_max = 2 })).verdict;
        }
        errdefer std.debug.print("{s}, {s} first, {}, {}: {any}\n", .{ name, if (second_first) "the look" else "the change", bad, apart, verdicts });
        // Either order can be: some run has seen it, and some has not.
        try testing.expectEqual(Kind.disproved, verdicts[0]);
        try testing.expectEqual(Kind.disproved, verdicts[1]);
        try testing.expectEqual(Kind.disproved, verdicts[2]);
    };
}

/// Things two tasks can share, each with one that changes it and one that
/// can tell. What is added to TARDIS with state of its own goes here.
const Shared = struct {
    pub const plain = struct {
        x: u32,
        fn init(s: *@This(), _: *Env) !void {
            s.x = 0;
        }
        fn a(_: *Env, s: *@This()) !void {
            s.x = 1;
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.x == 1;
        }
    };
    pub const transactions = struct {
        h: tardis.elle.History,
        fn init(s: anytype, env: *Env) !void {
            s.h = .init(env.allocator);
        }
        fn a(_: *Env, s: *@This()) !void {
            try s.h.finish(s.h.begin(), .committed, &.{});
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.h.begin() > 1;
        }
    };
    pub const transactions_read = struct {
        h: tardis.elle.History,
        const init = transactions.init;
        fn a(_: *Env, s: *@This()) !void {
            try s.h.finish(s.h.begin(), .committed, &.{});
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.h.txns.items.len != 0;
        }
    };
    pub const operations_read = struct {
        h: tardis.lin.History(tardis.lin.Register),
        fn init(s: *@This(), env: *Env) !void {
            s.h = .init(env.allocator);
        }
        fn a(_: *Env, s: *@This()) !void {
            s.h.failed(try s.h.invoke(0, .{ .write = 1 }));
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.h.ops.items.len != 0;
        }
    };
    pub const histogram = struct {
        h: tardis.Histogram,
        fn init(s: *@This(), _: *Env) !void {
            s.h = .{};
        }
        fn a(_: *Env, s: *@This()) !void {
            s.h.record(100);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.h.quantile(990_000) >= 100;
        }
    };
    pub const heap_watch = struct {
        w: Env.HeapWatch,
        fn init(s: *@This(), env: *Env) !void {
            s.w = try env.heapWatch(0);
        }
        fn a(env: *Env, _: *@This()) !void {
            env.allocator.free(try env.allocator.alloc(u8, 1000));
        }
        fn b(env: *Env, s: *@This()) !bool {
            return s.w.growth(env) >= 1000;
        }
    };
    pub const heap_live = struct {
        p: []u8,
        fn init(s: *@This(), env: *Env) !void {
            s.p = try env.allocator.alloc(u8, 1000);
        }
        fn a(env: *Env, s: *@This()) !void {
            env.allocator.free(s.p);
        }
        fn b(env: *Env, _: *@This()) !bool {
            return env.heapLiveBytes(0) < 1000;
        }
    };
    pub const datagram_buffer = struct {
        sock: Io.net.Socket,
        buf: [8]u8,
        fn init(s: anytype, env: *Env) !void {
            s.* = .{ .sock = try home.bind(env.io, .{ .mode = .dgram }), .buf = @splat(0) };
            try s.sock.send(env.io, &home, &.{7});
            try env.io.sleep(.fromMilliseconds(1), .awake);
        }
        fn a(env: *Env, s: *@This()) !void {
            _ = try s.sock.receive(env.io, &s.buf);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.buf[0] != 0;
        }
    };
    pub const datagram_peeked = struct {
        sock: Io.net.Socket,
        buf: [8]u8,
        const init = datagram_buffer.init;
        fn a(env: *Env, s: *@This()) !void {
            var m: [1]Io.net.IncomingMessage = .{.init};
            const e, const n = s.sock.receiveManyTimeout(env.io, &m, &s.buf, .{ .peek = true }, .none);
            if (e != null or n != 1) return error.Nothing;
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.buf[0] != 0;
        }
    };
    pub const file_buffer = struct {
        f: Io.File,
        buf: [8]u8,
        fn init(s: *@This(), env: *Env) !void {
            s.* = .{ .f = try env.dir.createFile(env.io, "f", .{ .read = true }), .buf = @splat(0) };
            try s.f.writePositionalAll(env.io, "x", 0);
        }
        fn a(env: *Env, s: *@This()) !void {
            _ = try s.f.readPositional(env.io, &.{&s.buf}, 0);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.buf[0] != 0;
        }
    };
    pub const file_length = struct {
        f: Io.File,
        const init = file_only;
        fn file_only(s: *@This(), env: *Env) !void {
            s.f = try env.dir.createFile(env.io, "f", .{ .read = true });
        }
        fn a(env: *Env, s: *@This()) !void {
            try s.f.writePositionalAll(env.io, "x", 0);
        }
        fn b(env: *Env, s: *@This()) !bool {
            return try s.f.length(env.io) == 1;
        }
    };
    pub const names_read = struct {
        buf: [4096]u8 align(@alignOf(usize)),
        dir: Io.Dir,
        fn init(s: *@This(), env: *Env) !void {
            s.buf = @splat(0);
            s.dir = try env.dir.openDir(env.io, ".", .{ .iterate = true });
            try env.dir.writeFile(env.io, .{ .sub_path = "name", .data = "" });
        }
        fn a(env: *Env, s: *@This()) !void {
            var r: Io.Dir.Reader = .init(s.dir, &s.buf);
            var e: [2]Io.Dir.Entry = undefined;
            _ = try r.read(env.io, &e);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return std.mem.indexOf(u8, &s.buf, "name") != null;
        }
    };
    pub const link_read = struct {
        buf: [8]u8,
        fn init(s: *@This(), env: *Env) !void {
            s.buf = @splat(0);
            try env.dir.symLink(env.io, "to", "link", .{});
        }
        fn a(env: *Env, s: *@This()) !void {
            _ = try env.dir.readLink(env.io, "link", &s.buf);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.buf[0] == 't';
        }
    };
    pub const random_bytes = struct {
        buf: [8]u8,
        fn init(s: *@This(), _: *Env) !void {
            s.buf = @splat(1);
        }
        fn a(env: *Env, s: *@This()) !void {
            env.io.random(&s.buf);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return !std.mem.allEqual(u8, &s.buf, 1);
        }
    };
    pub const batch = struct {
        f: Io.File,
        store: [1]Io.Operation.Storage,
        batch: Io.Batch,
        bytes: [1]u8,
        vec: [1][]u8,
        fn init(s: *@This(), env: *Env) !void {
            try env.dir.writeFile(env.io, .{ .sub_path = "f", .data = "x" });
            s.f = try env.dir.openFile(env.io, "f", .{});
            s.batch = .init(&s.store);
            s.vec = .{&s.bytes};
            s.batch.addAt(0, .{ .file_read_streaming = .{ .file = s.f, .data = &s.vec } });
        }
        fn a(env: *Env, s: *@This()) !void {
            try s.batch.awaitAsync(env.io);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.batch.completed.head != .none;
        }
    };
    pub const locked = struct {
        m: tardis.sync.Mutex,
        fn init(s: *@This(), _: *Env) !void {
            s.m = .init;
        }
        fn a(env: *Env, s: *@This()) !void {
            try s.m.lock(env.io);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return !s.m.tryLock();
        }
    };
    pub const event = struct {
        e: tardis.sync.Event,
        fn init(s: *@This(), _: *Env) !void {
            s.e = .unset;
        }
        fn a(env: *Env, s: *@This()) !void {
            s.e.set(env.io);
        }
        fn b(_: *Env, s: *@This()) !bool {
            return s.e.isSet();
        }
    };
    pub const queue = struct {
        q: tardis.sync.Queue(u8),
        room: [1]u8,
        fn init(s: *@This(), _: *Env) !void {
            s.q = .init(&s.room);
        }
        fn a(env: *Env, s: *@This()) !void {
            try s.q.putOne(env.io, 1);
        }
        fn b(env: *Env, s: *@This()) !bool {
            var x: [1]u8 = undefined;
            return try s.q.get(env.io, &x, 0) == 1;
        }
    };
    pub const slow_disk = struct {
        fn init(_: *@This(), _: *Env) !void {}
        fn a(env: *Env, _: *@This()) !void {
            env.slowDisk(0, 700);
        }
        fn b(env: *Env, _: *@This()) !bool {
            const was = env.nowNs();
            try env.dir.writeFile(env.io, .{ .sub_path = "f", .data = "x" });
            return env.nowNs() != was;
        }
    };
    pub const written = struct {
        fn init(_: *@This(), _: *Env) !void {}
        fn a(env: *Env, _: *@This()) !void {
            try env.dir.writeFile(env.io, .{ .sub_path = "f", .data = "x" });
        }
        fn b(env: *Env, _: *@This()) !bool {
            return env.stats().disk_write_bytes == 1;
        }
    };
};

test "verify: whatever two tasks share, no order that can be told is skipped" {
    // Only what is `pub` is listed: none, once, and the test passed.
    comptime assert(@typeInfo(Shared).@"struct".decl_names.len == 20);
    inline for (@typeInfo(Shared).@"struct".decl_names) |name| {
        try seen(name, @field(Shared, name));
    }
}

/// One task goes on alone until it has to give way, at a place where another
/// run lets any task go on.
fn givesWay(env: *Env) !void {
    const io = env.io;
    const S = struct {
        x: u32 = 0,
        y: u32 = 0,

        fn a(s: *@This(), i: Io) void {
            for (0..4095) |_| tardis.sync.point(i);
            s.x = 1;
            tardis.sync.point(i);
            s.x = 0;
        }
        fn b(s: *@This()) void {
            s.y = 1;
        }
        fn c(s: *@This()) bool {
            return s.x == 1 and s.y == 0;
        }
    };
    var s: S = .{};
    var a = try io.concurrent(S.a, .{ &s, io });
    var b = try io.concurrent(S.b, .{&s});
    var c = try io.concurrent(S.c, .{&s});
    a.await(io);
    b.await(io);
    try env.always("never x alone", !c.await(io));
}

test "verify: a task made to give way is in no state another run is in" {
    _ = try same(givesWay, .disproved, .{ .depth_max = 30, .preemptions_max = 1, .draws_max = 20_000 });
}

var within: u64 = 0;

/// A bound in steps counts those after which the same task goes on as well.
fn bounded(env: *Env) !void {
    const S = struct {
        fn a(i: Io, e: *Env) void {
            i.sleep(.fromMicroseconds(1), .awake) catch {};
            e.expectProgress("work", .{ .within_steps = within });
            for (0..5) |_| tardis.sync.point(i);
            e.progressDone("work");
        }
        fn b(i: Io) void {
            i.sleep(.fromMicroseconds(1), .awake) catch {};
        }
    };
    var a = try env.io.concurrent(S.a, .{ env.io, env });
    var b = try env.io.concurrent(S.b, .{env.io});
    a.await(env.io);
    b.await(env.io);
}

test "verify: a bound in steps is refuted alike whatever is skipped" {
    var kinds: [2]usize = @splat(0);
    for (5..12) |n| {
        within = n;
        var first: ?Kind = null;
        for ([_]tardis.Skip{ .nothing, .repeats, .equivalent }) |skip| {
            const v = try tardis.verify(gpa, bounded, quiet, .{ .depth_max = 40, .preemptions_max = 5, .skip = skip });
            errdefer std.debug.print("within {d}, skipping {t}\n", .{ n, skip });
            try testing.expectEqual(first orelse v.verdict, v.verdict);
            first = v.verdict;
        }
        kinds[@intFromBool(first == .disproved)] += 1;
    }
    try testing.expect(kinds[0] > 0 and kinds[1] > 2);
}

/// What a task drew is known to nobody but that task, which goes on by it.
/// The second draw is there because an execution runs to its end: only what
/// would have branched off after a known state is skipped.
fn drew(env: *Env) !void {
    const io = env.io;
    var t = try io.concurrent(tardis.sync.point, .{io});
    const heads = try env.fuzz(bool);
    // The scheduler is asked, and the state noted, when it waits.
    try io.sleep(.fromNanoseconds(1), .awake);
    const again = try env.fuzz(bool);
    t.await(io);
    try env.always("never heads twice", !(heads and again));
}

test "verify: two runs that differ in what a task drew are not one" {
    var o = quiet;
    o.prime = true;
    for ([_]tardis.Skip{ .nothing, .repeats, .equivalent }) |skip| {
        const v = try tardis.verify(gpa, drew, o, .{ .skip = skip, .depth_max = 40, .preemptions_max = 2 });
        errdefer std.debug.print("skipping {t}\n", .{skip});
        try testing.expectEqual(Kind.disproved, v.verdict);
    }
}

/// How long an operation took shows only in what is due soon after.
fn dueSoon(env: *Env) !void {
    const io = env.io;
    const Late = struct {
        fn run(i: Io, x: *u32) void {
            i.sleep(.fromMilliseconds(1), .awake) catch {};
            x.* = 1;
        }
    };
    var x: u32 = 0;
    var f = try env.dir.createFile(io, "f", .{});
    defer f.close(io);
    var t = try io.concurrent(Late.run, .{ io, &x });
    try io.sleep(.fromNanoseconds(10), .awake);
    try f.writePositionalAll(io, "x", 0);
    // Somebody else could go on here.
    var other = try io.concurrent(tardis.sync.point, .{io});
    try io.sleep(.fromNanoseconds(1), .awake);
    try io.sleep(.fromMicroseconds(1), .awake);
    const seen_it = x == 1 and try env.fuzz(bool);
    t.await(io);
    other.await(io);
    try env.always("the write is quick", !seen_it);
}

test "verify: two runs that differ in the time are not one" {
    var o = quiet;
    o.latency_classes = true;
    o.faults.io_latency_min_ns = 1_000;
    o.faults.io_latency_max_ns = 999_995;
    for ([_]tardis.Skip{ .nothing, .repeats, .equivalent }) |skip| {
        const v = try tardis.verify(gpa, dueSoon, o, .{ .skip = skip, .depth_max = 40, .preemptions_max = 0 });
        errdefer std.debug.print("skipping {t}\n", .{skip});
        try testing.expectEqual(Kind.disproved, v.verdict);
    }
}
