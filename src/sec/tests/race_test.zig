//! Data races in a test's own module (revision 216): this file is built
//! by `addRaceTest`, like any test of a user's, with the loads and stores
//! of its own code and of what it imports looked at.

const std = @import("std");
const tardis = @import("tardis");
const sec = @import("tardis_sec");
const Env = tardis.Env;
const Io = std.Io;
const testing = std.testing;
const gpa = testing.allocator;

comptime {
    sec.exportSanitizer();
    _ = @import("orders_test.zig");
}

fn expectRace(comptime body: fn (*Env) anyerror!void) !void {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, body, sec.withSecurity(.{
        .data_races = true,
        .report = &report,
        .base = .{ .iterations = 50, .report = false },
    })));
    try testing.expectEqual(362, report.findings[0].cwe);
}

fn expectNone(comptime body: fn (*Env) anyerror!void) !void {
    try tardis.check(gpa, body, sec.withSecurity(.{ .data_races = true, .base = .{ .iterations = 50, .nodes = 2 } }));
}

/// A counter with a lock, for those who use it.
const Counter = struct {
    lock: Io.Mutex = .init,
    n: u64 = 0,

    fn plain(c: *Counter, io: Io) void {
        _ = io;
        c.n += 1;
    }
    fn locked(c: *Counter, io: Io) void {
        c.lock.lockUncancelable(io);
        defer c.lock.unlock(io);
        c.n += 1;
    }
    fn atomic(c: *Counter, io: Io) void {
        _ = io;
        _ = @atomicRmw(u64, &c.n, .Add, 1, .acq_rel);
    }
};

const Where = enum { heap, stack, global };
var global: Counter = .{};

fn twice(comptime add: fn (*Counter, Io) void, comptime where: Where) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var local: Counter = .{};
            const c = switch (where) {
                .heap => try env.allocator.create(Counter),
                .stack => &local,
                .global => &global,
            };
            defer if (where == .heap) env.allocator.destroy(c);
            c.* = .{};
            var a = try env.io.concurrent(add, .{ c, env.io });
            var b = try env.io.concurrent(add, .{ c, env.io });
            a.await(env.io);
            b.await(env.io);
            // After both: no race with either.
            try testing.expectEqual(2, c.n);
        }
    }.run;
}

test "race: a counter without its lock, in this module" {
    inline for (.{ .heap, .stack, .global }) |where| {
        try expectRace(twice(Counter.plain, where));
        try expectNone(twice(Counter.locked, where));
        try expectNone(twice(Counter.atomic, where));
    }
}

/// Published by a queue: whoever takes it comes after whoever put it.
fn queued(env: *Env) !void {
    const T = struct {
        fn make(q: *Io.Queue(*u64), io: Io, gpa_: std.mem.Allocator) !void {
            const p = try gpa_.create(u64);
            p.* = 7;
            try q.putOne(io, p);
        }
    };
    var buffer: [1]*u64 = undefined;
    var q: Io.Queue(*u64) = .init(&buffer);
    var made = try env.io.concurrent(T.make, .{ &q, env.io, env.allocator });
    defer made.cancel(env.io) catch {};
    const p = try q.getOne(env.io);
    defer env.allocator.destroy(p);
    try testing.expectEqual(7, p.*);
    p.* = 8;
}

/// One task after the other, by the clock alone: on a slow day the order is
/// another, and nothing the simulator does in between orders them.
fn timed(env: *Env) !void {
    const T = struct {
        fn add(io: Io, ms: i64, n: *u64) !void {
            try io.sleep(.fromMilliseconds(ms), .awake);
            n.* += 1;
        }
    };
    const n = try env.allocator.create(u64);
    defer env.allocator.destroy(n);
    n.* = 0;
    try env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" });
    var a = try env.io.concurrent(T.add, .{ env.io, 1, n });
    var b = try env.io.concurrent(T.add, .{ env.io, 20, n });
    try a.await(env.io);
    try b.await(env.io);
}

test "race: time orders nothing" {
    try expectRace(timed);
}

/// Two tasks put things in one list.
fn listed(comptime with_lock: bool) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            lock: Io.Mutex = .init,
            items: [8]u32 = @splat(0),
            len: usize = 0,

            fn add(s: *@This(), io: Io, v: u32) void {
                if (with_lock) s.lock.lockUncancelable(io);
                defer if (with_lock) s.lock.unlock(io);
                s.items[s.len] = v;
                s.len += 1;
            }
        };
        fn run(env: *Env) !void {
            var s: Shared = .{};
            var group: Io.Group = .init;
            for (0..4) |i| try group.concurrent(env.io, Shared.add, .{ &s, env.io, @as(u32, @intCast(i)) });
            try group.await(env.io);
            try testing.expectEqual(4, s.len);
        }
    }.run;
}

/// Two tasks append to one list of the standard library.
fn appended(comptime with_lock: bool) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            lock: Io.Mutex = .init,
            list: std.ArrayList(u32) = .empty,

            fn add(s: *@This(), env: *Env, v: u32) !void {
                if (with_lock) s.lock.lockUncancelable(env.io);
                defer if (with_lock) s.lock.unlock(env.io);
                try s.list.append(env.allocator, v);
            }
        };
        fn run(env: *Env) !void {
            var s: Shared = .{};
            defer s.list.deinit(env.allocator);
            var a = try env.io.concurrent(Shared.add, .{ &s, env, 1 });
            var b = try env.io.concurrent(Shared.add, .{ &s, env, 2 });
            try a.await(env.io);
            try b.await(env.io);
            try testing.expectEqual(2, s.list.items.len);
        }
    }.run;
}

test "race: a list of the standard library appended to without a lock" {
    try expectRace(appended(false));
    try expectNone(appended(true));
}

test "race: what a queue, a group or a lock orders is none" {
    try expectNone(queued);
    try expectNone(listed(true));
    try expectRace(listed(false));
}

test "race: files, sockets and time in between change nothing" {
    try expectNone(struct {
        fn serve(env: *Env) !void {
            var server = try env.address(1, 80).listen(env.io, .{});
            defer server.deinit(env.io);
            const s = try server.accept(env.io);
            defer s.close(env.io);
            var w = s.writer(env.io, &.{});
            try w.interface.writeAll("hello");
        }
        fn run(env: *Env) !void {
            try env.spawnOn(1, serve, .{env});
            try env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" });
            try env.io.sleep(.fromMilliseconds(5), .awake);
            const s = env.address(1, 80).connect(env.io, .{ .mode = .stream }) catch return;
            defer s.close(env.io);
            var buf: [5]u8 = undefined;
            var r = s.reader(env.io, &.{});
            r.interface.readSliceAll(&buf) catch return;
            try testing.expectEqualStrings("hello", &buf);
        }
    }.run);
}

test "race: the runner gives a test its environment and its fuzz inputs" {
    // Whatever runs this has a search path.
    const path = try testing.environ.getAlloc(gpa, "PATH");
    defer gpa.free(path);
    try testing.expect(path.len > 0);
    var inputs: usize = 0;
    try testing.fuzz(&inputs, struct {
        fn one(n: *usize, _: *testing.Smith) !void {
            n.* += 1;
        }
    }.one, .{ .corpus = &.{ "a", "b" } });
    try testing.expectEqual(3, inputs);
}

/// What `std.Io` has to order tasks by, each guarding a plain counter.
fn everyKind(env: *Env) !void {
    const Shared = struct {
        lock: Io.Mutex = .init,
        changed: Io.Condition = .init,
        shared_lock: Io.RwLock = .init,
        slots: Io.Semaphore = .{ .permits = 1 },
        ready: Io.Event = .unset,
        by_lock: std.ArrayList(u32) = .empty,
        by_shared_lock: u64 = 0,
        by_slot: u64 = 0,
        by_event: u64 = 0,

        fn worker(s: *@This(), e: *Env, i: u32) !void {
            const io = e.io;
            try s.ready.wait(io);
            const seen = s.by_event;
            {
                try s.lock.lock(io);
                defer s.lock.unlock(io);
                try s.by_lock.append(e.allocator, i);
                s.changed.signal(io);
            }
            {
                try s.shared_lock.lock(io);
                defer s.shared_lock.unlock(io);
                s.by_shared_lock += seen;
            }
            {
                try s.shared_lock.lockShared(io);
                defer s.shared_lock.unlockShared(io);
                std.mem.doNotOptimizeAway(s.by_shared_lock);
            }
            try s.slots.wait(io);
            defer s.slots.post(io);
            s.by_slot += 1;
        }
    };
    const io = env.io;
    const s = try env.allocator.create(Shared);
    defer env.allocator.destroy(s);
    s.* = .{};
    defer s.by_lock.deinit(env.allocator);
    var group: Io.Group = .init;
    for (0..3) |i| try group.concurrent(io, struct {
        fn f(x: *Shared, e: *Env, n: u32) void {
            x.worker(e, n) catch unreachable;
        }
    }.f, .{ s, env, @as(u32, @intCast(i)) });
    s.by_event = 5;
    s.ready.set(io);
    {
        try s.lock.lock(io);
        defer s.lock.unlock(io);
        while (s.by_lock.items.len < 3) try s.changed.wait(io, &s.lock);
    }
    try group.await(io);
    try testing.expectEqual(15, s.by_shared_lock);
    try testing.expectEqual(3, s.by_slot);
}

test "race: what the locks, conditions, semaphores and events of std.Io order" {
    try expectNone(everyKind);
}

/// Tasks add to one history of the test's, with no lock: that is how it is
/// meant.
fn recorded(env: *Env) !void {
    const History = tardis.lin.History(tardis.lin.Register);
    const T = struct {
        fn f(h: *History, io: Io, client: u32) void {
            const id = h.invoke(client, .{ .write = client }) catch unreachable;
            io.sleep(.fromMilliseconds(client), .awake) catch {};
            h.ok(id, .ok);
        }
    };
    var h: History = .init(gpa);
    defer h.deinit();
    var a = try env.io.concurrent(T.f, .{ &h, env.io, 1 });
    var b = try env.io.concurrent(T.f, .{ &h, env.io, 2 });
    a.await(env.io);
    b.await(env.io);
    try tardis.lin.expectLinearizable(gpa, tardis.lin.Register, &h, true);
}

test "race: a history of the test's is no shared data of the program's" {
    try expectNone(recorded);
}

/// Counted by two tasks after both have written to the history.
fn recordedThenRaced(env: *Env) !void {
    const History = tardis.lin.History(tardis.lin.Register);
    const T = struct {
        fn f(h: *History, io: Io, client: u32, n: *u64) void {
            const id = h.invoke(client, .{ .write = client }) catch unreachable;
            io.sleep(.fromMilliseconds(1), .awake) catch {};
            h.ok(id, .ok);
            n.* += 1;
        }
    };
    var h: History = .init(gpa);
    defer h.deinit();
    var n: u64 = 0;
    var a = try env.io.concurrent(T.f, .{ &h, env.io, 1, &n });
    var b = try env.io.concurrent(T.f, .{ &h, env.io, 2, &n });
    a.await(env.io);
    b.await(env.io);
}

test "race: one next to a history is still found" {
    try expectRace(recordedThenRaced);
}

/// A value handed over by a flag, the flag stored and loaded as given.
fn handedOver(comptime raise: std.builtin.AtomicOrder, comptime look: std.builtin.AtomicOrder) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            value: u64 = 0,
            ready: std.atomic.Value(bool) = .init(false),

            fn give(s: *@This()) void {
                s.value = 7;
                s.ready.store(true, raise);
            }
        };
        fn run(env: *Env) !void {
            const s = try env.allocator.create(Shared);
            defer env.allocator.destroy(s);
            s.* = .{};
            var f = try env.io.concurrent(Shared.give, .{s});
            defer f.await(env.io);
            while (!s.ready.load(look)) tardis.yield();
            try testing.expectEqual(7, s.value);
        }
    }.run;
}

test "race: a flag orders what it was stored and loaded to order" {
    try expectRace(handedOver(.monotonic, .acquire));
    try expectRace(handedOver(.release, .monotonic));
    try expectNone(handedOver(.release, .acquire));
    try expectNone(handedOver(.seq_cst, .seq_cst));
}

/// A lock made of one of the simulator's own atomics.
fn spun(comptime take: std.builtin.AtomicOrder, comptime give: std.builtin.AtomicOrder) fn (*Env) anyerror!void {
    return struct {
        const Shared = struct {
            busy: tardis.atomic.Value(u32) = .init(0),
            n: u64 = 0,

            fn add(s: *@This()) void {
                while (s.busy.cmpxchgStrong(0, 1, take, .monotonic) != null) {}
                s.n += 1;
                s.busy.store(0, give);
            }
        };
        fn run(env: *Env) !void {
            var s: Shared = .{};
            var a = try env.io.concurrent(Shared.add, .{&s});
            var b = try env.io.concurrent(Shared.add, .{&s});
            a.await(env.io);
            b.await(env.io);
            try testing.expectEqual(2, s.n);
        }
    }.run;
}

test "race: tardis.atomic orders as its orderings say, in both models" {
    inline for (.{ .tso, .c11 }) |model| {
        const o = sec.withSecurity(.{ .data_races = true, .base = .{ .iterations = 50, .atomics = model, .report = false } });
        try tardis.check(gpa, spun(.acquire, .release), o);
        try testing.expectError(error.SecurityViolation, tardis.check(gpa, spun(.monotonic, .release), o));
        try testing.expectError(error.SecurityViolation, tardis.check(gpa, spun(.acquire, .monotonic), o));
    }
}

/// More atomics than the detector keeps.
fn crowded(env: *Env) !void {
    const T = struct {
        fn f(all: []std.atomic.Value(u32)) void {
            for (all) |*v| _ = v.fetchAdd(1, .acq_rel);
        }
    };
    const all = try env.allocator.alloc(std.atomic.Value(u32), 5000);
    defer env.allocator.free(all);
    @memset(all, .init(0));
    var a = try env.io.concurrent(T.f, .{all});
    a.await(env.io);
    T.f(all);
    try testing.expectEqual(2, all[4999].load(.monotonic));
}

test "race: a run that outgrows the detector says so and goes on" {
    try tardis.check(gpa, crowded, sec.withSecurity(.{ .data_races = true, .base = .{ .iterations = 2 } }));
}

/// Servers: each connection a task of a group, with a buffer on its stack
/// that a helper fills. The stacks are used again and again.
fn handlers(env: *Env) !void {
    const T = struct {
        fn fill(buf: *[256]u8, with: u8) void {
            @memset(buf, with);
        }
        fn handle(e: *Env, i: u8) !void {
            var buf: [256]u8 = @splat(0);
            var f = try e.io.concurrent(fill, .{ &buf, i });
            f.await(e.io);
            if (buf[100] != i) return error.Mixed;
        }
        fn on(e: *Env, i: u8) void {
            handle(e, i) catch |err| std.debug.panic("{t}", .{err});
        }
    };
    for (0..3) |round| {
        var group: Io.Group = .init;
        for (0..3) |i| try group.concurrent(env.io, T.on, .{ env, @as(u8, @intCast(round * 3 + i)) });
        try group.await(env.io);
    }
}

test "race: a stack that is another task's now has no history" {
    try expectNone(handlers);
}

const Service = struct {
    n: u64 = 0,
    starts: u64 = 0,

    fn run(s: *@This(), io: Io) void {
        s.starts += 1;
        s.n = 0;
        while (true) {
            s.n += 1;
            io.sleep(.fromMilliseconds(1), .awake) catch return;
        }
    }
};

/// The service ends by a crash or a kill, is looked at, starts again.
fn ended(comptime how: enum { crash, process }) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            var s: Service = .{};
            for (0..3) |i| {
                switch (how) {
                    .crash => try env.spawnOn(0, Service.run, .{ &s, env.io }),
                    .process => {
                        const p = try env.spawnProcess(0, Service.run, .{ &s, env.io });
                        try env.io.sleep(.fromMilliseconds(5), .awake);
                        env.killProcess(p);
                        while (env.processAlive(p)) try env.io.sleep(.fromMilliseconds(1), .awake);
                    },
                }
                try env.io.sleep(.fromMilliseconds(5), .awake);
                if (how == .crash) env.crashNode(0, .power_loss);
                try testing.expectEqual(i + 1, s.starts);
                s.n = 100;
            }
        }
    }.run;
}

/// The process ends by itself, and is seen gone.
fn endsAlone(env: *Env) !void {
    var n: u32 = 0;
    const p = try env.spawnProcess(0, struct {
        fn run(at: *u32) void {
            at.* += 1;
        }
    }.run, .{&n});
    while (env.processAlive(p)) try env.io.sleep(.fromMilliseconds(1), .awake);
    try testing.expectEqual(1, n);
    n = 2;
}

test "race: what a crash or a kill ended comes before what follows it" {
    try expectNone(ended(.crash));
    try expectNone(ended(.process));
    try expectNone(endsAlone);
}

var restarts: u64 = 0;

fn counts(env: *Env, node: tardis.NodeId) anyerror!void {
    _ = env;
    _ = node;
    restarts += 1;
}

/// The body sets up what the nemesis's `restart` uses, and uses what that
/// leaves.
fn restarted(env: *Env) !void {
    restarts = 100;
    try env.awaitHeal();
    try testing.expect(restarts >= 100);
    restarts = 0;
}

test "race: a nemesis's restart comes after the body so far, and the body after it" {
    try tardis.check(gpa, restarted, sec.withSecurity(.{ .data_races = true, .base = .{
        .iterations = 100,
        .nodes = 3,
        .chaos = .{ .nemesis = .{ .crashes = true, .restart = counts } },
    } }));
}

fn freed(comptime late: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            const p = try env.allocator.create(u64);
            p.* = 1;
            var list: std.ArrayList(u8) = .empty;
            for (0..100) |i| try list.append(env.allocator, @intCast(i));
            list.deinit(env.allocator);
            env.allocator.destroy(p);
            if (late) std.mem.doNotOptimizeAway(@as(*volatile u64, p).*);
        }
    }.run;
}

test "race: the heap's shadow beside the detector sees the program's accesses, not the heap's" {
    var o: sec.SecurityConfig = .{ .data_races = true, .shadow_memory = true, .base = .{ .iterations = 5, .report = false } };
    try tardis.check(gpa, freed(false), sec.withSecurity(o));
    var report: sec.engine.Report = .{};
    o.report = &report;
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, freed(true), sec.withSecurity(o)));
    try testing.expectEqual(416, report.findings[0].cwe);
}

/// A copy of a whole against a load of a part.
fn torn(env: *Env) !void {
    const Pair = struct {
        a: [3]u32 = @splat(0),
        b: u32 = 0,

        fn set(p: *@This()) void {
            p.* = .{ .a = @splat(1), .b = 1 };
        }
    };
    var p: Pair = .{};
    var f = try env.io.concurrent(Pair.set, .{&p});
    std.mem.doNotOptimizeAway(@as(*volatile u32, &p.b).*);
    f.await(env.io);
}

test "race: a store of a whole and a load of a part" {
    try expectRace(torn);
}

extern fn race_source(n: *c_int) c_int;
extern fn race_library(n: *c_int) c_int;
extern fn race_object(n: *c_int) c_int;

test "race: a test's C, library and object are linked" {
    var n: c_int = 0;
    try testing.expectEqual(1, race_source(&n));
    try testing.expectEqual(2, race_library(&n));
    try testing.expectEqual(3, race_object(&n));
}

/// Two tasks copy into one buffer.
fn copied(env: *Env) !void {
    const T = struct {
        fn f(to: []u8, from: []const u8) void {
            @memcpy(to, from);
        }
    };
    const to = try env.allocator.alloc(u8, 100);
    defer env.allocator.free(to);
    var one: [100]u8 = @splat(1);
    var two: [100]u8 = @splat(2);
    var a = try env.io.concurrent(T.f, .{ to, &one });
    var b = try env.io.concurrent(T.f, .{ to, &two });
    a.await(env.io);
    b.await(env.io);
}

test "race: copies into one buffer" {
    try expectRace(copied);
}

/// Tasks use what the simulator keeps for them in memory of its own.
fn told(env: *Env) !void {
    const T = struct {
        fn f(e: *Env, key: u64) void {
            for (0..20) |i| {
                e.promise("answered", key * 100 + i, .{ .within_ns = std.time.ns_per_s });
                e.fulfil("answered", key * 100 + i);
            }
        }
    };
    var a = try env.io.concurrent(T.f, .{ env, 1 });
    var b = try env.io.concurrent(T.f, .{ env, 2 });
    a.await(env.io);
    b.await(env.io);
}

test "race: what the simulator keeps is none of the program's" {
    try expectNone(told);
}
