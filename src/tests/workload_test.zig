//! `tardis.workload` (revision 207): sequences drawn, checked and shrunk.

const std = @import("std");
const tardis = @import("../root.zig");
const lin = tardis.lin;
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;

/// A counter kept in memory: `bug` gives a wrong answer after three adds
/// in a row with nothing between them.
const Model = struct {
    pub const State = u32;
    pub const Input = union(enum) { add: u4, reset, get };
    pub const Output = union(enum) { done, value: u32 };
    pub fn init() State {
        return 0;
    }
    pub fn hash(s: State) u64 {
        return s;
    }
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        return switch (input) {
            .add => |n| s + n,
            .reset => 0,
            .get => if (output == null or output.?.value == s) s else null,
        };
    }
};

/// The operations made in the last run, for a look at a shrunk one.
var made: [64]Model.Input = undefined;
var made_len: usize = 0;

const Counter = struct {
    n: u32 = 0,
    row: u32 = 0,
    bug: enum { none, three_adds, lost_update } = .none,

    pub fn apply(c: *Counter, io: Io, input: Model.Input) !Model.Output {
        if (made_len < made.len) {
            made[made_len] = input;
            made_len += 1;
        }
        c.row = if (input == .add) c.row + 1 else 0;
        switch (input) {
            .add => |k| {
                const n = c.n;
                if (c.bug == .lost_update) try io.sleep(.fromNanoseconds(10), .awake);
                c.n = n + k + @intFromBool(c.bug == .three_adds and c.row == 3);
            },
            .reset => c.n = 0,
            .get => return .{ .value = c.n },
        }
        return .done;
    }
};

fn threeAdds(env: *Env) !void {
    made_len = 0;
    var c: Counter = .{ .bug = .three_adds };
    try tardis.workload.run(env, Model, &c, .{});
}

test "a planted bug is shrunk to its shortest sequence" {
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.NotLinearizable, tardis.check(testing.allocator, threeAdds, .{ .iterations = 200, .report = false, .shrink_report = &report }));
    try testing.expect(report.shrunk);
    // The shrunk run again, from its token.
    try testing.expectError(error.NotLinearizable, tardis.check(testing.allocator, threeAdds, .{ .report = false, .shrink = false, .replay = report.token() }));
    try testing.expectEqual(4, made_len);
    for (made[0..3]) |op| try testing.expectEqual(Model.Input{ .add = 0 }, op);
    try testing.expectEqual(Model.Input.get, made[3]);
}

test "several tasks: an update lost between them is found, and none without the bug" {
    const body = struct {
        fn run(comptime bug: bool) fn (*Env) anyerror!void {
            return struct {
                fn f(env: *Env) !void {
                    made_len = 0;
                    var c: Counter = .{ .bug = if (bug) .lost_update else .none };
                    try tardis.workload.run(env, Model, &c, .{ .tasks = 3, .ops_max = 5 });
                }
            }.f;
        }
    }.run;
    const o: tardis.Options = .{ .iterations = 200, .report = false };
    try testing.expectError(error.NotLinearizable, tardis.check(testing.allocator, body(true), o));
    try tardis.check(testing.allocator, body(false), o);
}

test "an error of an operation fails the check, or leaves its outcome unknown" {
    const Failing = struct {
        n: u32 = 0,
        calls: u32 = 0,
        const generated: Model.Input = .{ .add = 3 };

        pub fn generate(g: *tardis.Generator) error{OutOfMemory}!Model.Input {
            return if (g.boolean()) .get else generated;
        }
        // Every third add fails, every other one of them after its effect.
        pub fn apply(c: *@This(), _: Io, input: Model.Input) !Model.Output {
            switch (input) {
                .add => |k| {
                    try testing.expectEqual(3, k);
                    c.calls += 1;
                    if (c.calls % 6 != 3) c.n += k;
                    if (c.calls % 3 == 0) return error.Broken;
                    return .done;
                },
                .reset => return error.NotGenerated,
                .get => return .{ .value = c.n },
            }
        }
        fn body(comptime errors: anytype) fn (*Env) anyerror!void {
            return struct {
                fn f(env: *Env) !void {
                    var c: Self = .{};
                    try tardis.workload.run(env, Model, &c, .{ .errors = errors });
                }
            }.f;
        }
        const Self = @This();
    };
    const o: tardis.Options = .{ .iterations = 100, .report = false };
    try testing.expectError(error.Broken, tardis.check(testing.allocator, Failing.body(.fail), o));
    try tardis.check(testing.allocator, Failing.body(.unknown), o);
}

/// `lin.Log` kept in a file: an append is not synced, a sync is.
const LogFile = struct {
    file: Io.File = undefined,
    values: [lin.Log.capacity]u64 = undefined,
    len: usize = 0,
    crashes: u32 = 0,
    /// The bug: a sync says it is done and is not.
    lies: bool,

    fn open(l: *LogFile, io: Io) !void {
        l.file = try Io.Dir.cwd().createFile(io, "log", .{ .read = true, .truncate = false });
        const root = try Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true });
        defer root.close(io);
        try root.sync(io);
        l.len = 0;
        // 0 is never appended: a hole a crash left ends the log.
        while (l.len < l.values.len) : (l.len += 1) {
            const v = &l.values[l.len];
            if (try l.file.readPositionalAll(io, std.mem.asBytes(v), l.len * 8) != 8 or v.* == 0) break;
        }
        try l.file.setLength(io, l.len * 8);
        try l.file.sync(io);
    }
    pub fn generate(g: *tardis.Generator) error{OutOfMemory}!lin.Log.Input {
        return switch (g.uniform(3)) {
            0 => .{ .append = 1 + g.uniform(9) },
            1 => .sync,
            else => .read,
        };
    }
    pub fn apply(l: *LogFile, io: Io, input: lin.Log.Input) !lin.Log.Output {
        switch (input) {
            .append => |v| {
                try l.file.writePositionalAll(io, std.mem.asBytes(&v), l.len * 8);
                l.values[l.len] = v;
                l.len += 1;
            },
            .sync => if (!l.lies) try l.file.sync(io),
            .read => return .{ .contents = .{ .len = l.len, .digest = lin.Log.digest(l.values[0..l.len]) } },
        }
        return .ok;
    }
    pub fn restart(l: *LogFile, env: *Env) !void {
        l.crashes += 1;
        try l.open(env.io);
    }
};

var crashes_seen: [3]bool = @splat(false);

fn logBody(comptime lies: bool) fn (*Env) anyerror!void {
    return struct {
        fn f(env: *Env) !void {
            var l: LogFile = .{ .lies = lies };
            try l.open(env.io);
            defer l.file.close(env.io);
            try tardis.workload.run(env, lin.Log, &l, .{ .ops_max = 8, .crashes_max = 2 });
            try testing.expectEqual(env.crashCount(), l.crashes);
            crashes_seen[l.crashes] = true;
        }
    }.f;
}

test "crashes: a sync that lies is found, an honest one never; no, one and two crashes come" {
    crashes_seen = @splat(false);
    // Aligned 8-byte writes in a sector tear between sectors only.
    const o: tardis.Options = .{ .iterations = 300, .report = false };
    try tardis.check(testing.allocator, logBody(false), o);
    try testing.expectEqual([3]bool{ true, true, true }, crashes_seen);
    try testing.expectError(error.NotLinearizable, tardis.check(testing.allocator, logBody(true), o));
}

test "leaving out one operation changes no other" {
    // Two sequences that differ in how much one operation draws.
    const Drawn = struct {
        var greedy = false;
        var last: [2]u64 = @splat(0);
        var which: usize = 0;
        fn body(env: *Env) !void {
            for (0..3) |i| {
                var scope = env.sim.keyScope(0x8000_0000 + @as(u32, @intCast(i)));
                defer scope.end();
                if (i == 1 and greedy) for (0..9) |_| {
                    _ = try env.fuzz(u64);
                };
                last[which] = try env.fuzz(u64);
            }
        }
    };
    for (0..2) |i| {
        Drawn.which = i;
        Drawn.greedy = i == 1;
        try tardis.check(testing.allocator, Drawn.body, .{ .seed = 7 });
    }
    // What follows the scopes is as if there had been none.
    const After = struct {
        var values: [2]u64 = @splat(0);
        var scoped = false;
        fn body(env: *Env) !void {
            if (scoped) {
                var scope = env.sim.keyScope(0x8000_0000);
                defer scope.end();
                _ = try env.fuzz(u64);
            }
            values[@intFromBool(scoped)] = try env.fuzz(u64);
        }
    };
    for (0..2) |i| {
        After.scoped = i == 1;
        try tardis.check(testing.allocator, After.body, .{ .seed = 7 });
    }
    try testing.expectEqual(After.values[0], After.values[1]);
    try testing.expect(Drawn.last[0] != 0);
    try testing.expectEqual(Drawn.last[0], Drawn.last[1]);
}

/// Counts what `apply` was asked, and gives right answers.
const Asked = struct {
    n: u32 = 0,
    log: [64]Model.Input = undefined,
    len: usize = 0,

    // Cannot fail: its error set is empty.
    pub fn apply(c: *Asked, _: Io, input: Model.Input) !Model.Output {
        if (c.len < c.log.len) {
            c.log[c.len] = input;
            c.len += 1;
        }
        switch (input) {
            .add => |k| c.n += k,
            .reset => c.n = 0,
            .get => return .{ .value = c.n },
        }
        return .done;
    }
};

test "two workloads of one body draw apart" {
    const T = struct {
        var same: u32 = 0;
        fn run(env: *Env) !void {
            var a: Asked = .{};
            var b: Asked = .{};
            const t = &env.sim.tasks[env.sim.current];
            const children = t.children;
            try tardis.workload.run(env, Model, &a, .{});
            try tardis.workload.run(env, Model, &b, .{});
            var c: Asked = .{};
            try tardis.workload.run(env, Model, &c, .{ .tasks = 5 });
            // Each counts as one child, whatever it spawned itself.
            try testing.expectEqual(children + 3, t.children);
            if (a.len == b.len and a.len > 3 and for (a.log[0..a.len], b.log[0..b.len]) |x, y| {
                if (!std.meta.eql(x, y)) break false;
            } else true) same += 1;
        }
    };
    T.same = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 100, .swarm = false });
    try testing.expectEqual(0, T.same);
}

test "a kind of operation is left out of some runs, and not under swarm = false" {
    const T = struct {
        var without: u32 = 0;
        fn run(env: *Env) !void {
            var a: Asked = .{};
            try tardis.workload.run(env, Model, &a, .{ .ops_max = 60 });
            if (a.len < 30) return;
            var kinds: std.EnumSet(std.meta.Tag(Model.Input)) = .empty;
            for (a.log[0..a.len]) |x| kinds.insert(x);
            if (kinds.count() < 3) without += 1;
        }
    };
    for ([_]bool{ true, false }) |swarm| {
        T.without = 0;
        try tardis.check(testing.allocator, T.run, .{ .iterations = 100, .swarm = swarm });
        try testing.expectEqual(swarm, T.without > 10);
    }
}

test "tasks take turns between operations that never wait" {
    const T = struct {
        var mixed: u32 = 0;
        const Who = struct {
            last: usize = 0,
            turns: u32 = 0,
            pub fn apply(c: *@This(), _: Io, input: Model.Input) !Model.Output {
                const me = @returnAddress() ^ @frameAddress(); // each task has its stack
                if (me != c.last) c.turns += 1;
                c.last = me;
                return if (input == .get) .{ .value = 0 } else .done;
            }
            pub fn generate(_: *tardis.Generator) error{OutOfMemory}!Model.Input {
                return .get;
            }
        };
        fn run(env: *Env) !void {
            var w: Who = .{};
            try tardis.workload.run(env, Model, &w, .{ .tasks = 2 });
            if (w.turns > 2) mixed += 1;
        }
    };
    T.mixed = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 50 });
    try testing.expect(T.mixed > 10);
}

test "an operation that waits for ever, or is canceled by nobody, fails the check; nothing leaks" {
    const Waits = struct {
        pub fn apply(_: *@This(), io: Io, _: Model.Input) !Model.Output {
            var never: Io.Event = .unset;
            try never.wait(io);
            return .done;
        }
    };
    const Canceled = struct {
        pub fn apply(_: *@This(), _: Io, _: Model.Input) !Model.Output {
            return error.Canceled;
        }
    };
    inline for (.{ Waits, Canceled }, .{ error.Deadlock, error.Canceled }) |S, want| {
        try testing.expectError(want, tardis.check(testing.allocator, struct {
            fn run(env: *Env) !void {
                var c: S = .{};
                try tardis.workload.run(env, Model, &c, .{});
            }
        }.run, .{ .iterations = 20, .report = false }));
    }
}

/// Fails if it is restarted with no crash before.
const Honest = struct {
    env: *Env,
    crashes: u32 = 0,
    n: u32 = 0,

    const M = struct {
        pub const State = u32;
        pub const Input = union(enum) { get };
        pub const Output = u32;
        pub fn init() State {
            return 0;
        }
        pub fn hash(_: State) u64 {
            return 0;
        }
        pub fn step(s: State, _: Input, _: ?Output) ?State {
            return s;
        }
        pub fn crash(s: State, _: u32, alt: u32) ?State {
            return if (alt == 0) s else null;
        }
    };
    pub fn apply(h: *Honest, io: Io, _: M.Input) !u32 {
        if (Io.Dir.cwd().createFile(io, "busy", .{})) |f| f.close(io) else |_| {}
        try io.sleep(.fromMilliseconds(5), .awake);
        return h.n;
    }
    pub fn restart(h: *Honest, env: *Env) !void {
        if (env.nodeCrashCount(0) == h.crashes) return error.NoCrash;
        h.crashes = env.nodeCrashCount(0);
    }
};

test "under a nemesis: no crash is made up, chaos outlives the workload's own, and it heals" {
    const T = struct {
        var after: u32 = 0;
        var ticks: u32 = 0;
        var ticks_after: u32 = 0;
        fn tick(_: *Env) anyerror!void {
            ticks += 1;
        }
        fn restart(_: *Env, _: tardis.NodeId) anyerror!void {}
        fn run(env: *Env) !void {
            var h: Honest = .{ .env = env };
            try tardis.workload.run(env, Honest.M, &h, .{ .crashes_max = 2 });
            // None is missed either, the nemesis's own of node 0 among them.
            try testing.expectEqual(env.nodeCrashCount(0), h.crashes);
            const from = env.nowNs();
            const was = ticks;
            try env.awaitHeal();
            if (h.crashes > 0 and env.nowNs() > from) after += 1;
            if (h.crashes > 0) ticks_after += ticks - was;
            try testing.expect(env.nowNs() < 2 * std.time.ns_per_s);
        }
    };
    T.after = 0;
    T.ticks_after = 0;
    try tardis.check(testing.allocator, T.run, .{ .iterations = 200, .nodes = 2, .chaos = .{ .duration_max_ns = std.time.ns_per_s, .nemesis = .{
        .crashes = true,
        .node_0 = true,
        .recovery_crashes = true,
        .restart = T.restart,
        .actions = &.{T.tick},
    } } });
    try testing.expect(T.after > 20);
    // The nemesis went on.
    try testing.expect(T.ticks_after > 20);
}
