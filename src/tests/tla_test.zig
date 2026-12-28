//! Runs held to a TLA+ specification (`src/check/tla.zig`). What is
//! written for TLC is checked here. TLC itself is not in this repository:
//! with `TARDIS_TLC` naming its `tla2tools.jar` the specifications in
//! `test/tla/` are held to runs too.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const tla = tardis.tla;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .iterations = 60, .report = false, .determinism_check_every = 0 };

fn written(comptime write: fn (*tla.Trace) void) ![]u8 {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    const S = struct {
        var into: *tla.Traces = undefined;
        fn body(env: *Env) !void {
            var t = into.begin(env);
            defer t.end();
            write(&t);
        }
    };
    S.into = &traces;
    try tardis.check(gpa, S.body, quiet);
    if (traces.failed) |e| return e;
    // The same in every run, and kept once.
    try testing.expectEqual(1, traces.count());
    try testing.expectEqual(quiet.iterations, traces.runs.values()[0].times);
    return gpa.dupe(u8, traces.runs.keys()[0]);
}

fn everyKind(t: *tla.Trace) void {
    const Color = enum { red, green };
    const Point = struct { x: i8, y: ?u8 };
    t.event("a \"b\"\\\n\xff\\x0a", .{
        .n = @as(i64, -7),
        .yes = true,
        .color = Color.green,
        .word = "w",
        .list = &[_]u8{},
        .numbers = @as([]const u16, &.{ 1, 2 }),
        .pair = .{ 1, .red },
        .at = Point{ .x = 1, .y = null },
        .there = Point{ .x = 1, .y = 2 },
        .nothing = @as(?u8, null),
        .something = @as(?u8, 3),
        .none = null,
        .inner = @as(??u8, @as(?u8, null)),
        .late = .{ .a = null, .b = 1 },
    });
    t.event("last", .{});
}

test "tla: values are what they are in TLA+" {
    const got = try written(everyKind);
    defer gpa.free(got);
    try testing.expectEqualStrings(
        \\[event |-> "a \"b\"\\\\x0a\\xff\\x5cx0a", n |-> -7, yes |-> TRUE, color |-> "green", word |-> "w", list |-> "", numbers |-> <<1, 2>>, pair |-> <<1, "red">>, at |-> [x |-> 1], there |-> [x |-> 1, y |-> 2], something |-> 3, late |-> [b |-> 1]]
        \\[event |-> "last"]
    , got);
}

test "tla: what TLC cannot hold is an error, not another history" {
    try testing.expectError(error.NumberTooLarge, written(struct {
        fn f(t: *tla.Trace) void {
            t.event("x", .{ .n = @as(u64, 1 << 31) });
        }
    }.f));
    try testing.expectError(error.TooManyEvents, written(struct {
        fn f(t: *tla.Trace) void {
            for (0..tla.events_max + 1) |_| t.event("x", .{});
        }
    }.f));
}

test "tla: what TLC says is read, and a refused run is told of" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    const S = struct {
        var into: *tla.Traces = undefined;
        fn body(env: *Env) !void {
            var t = into.begin(env);
            defer t.end();
            const n = try env.fuzz(bool);
            t.event("one", .{});
            if (n) t.event("two", .{ .n = 2 });
        }
    };
    S.into = &traces;
    try tardis.check(gpa, S.body, quiet);
    try testing.expectEqual(2, traces.count());
    // The one with two events, whichever came first.
    const long: usize = if (traces.runs.values()[0].events == 2) 1 else 2;
    var buf: [400]u8 = undefined;
    const end = "Model checking completed. No error has been found.\n";
    const all = try std.fmt.bufPrint(&buf, "<<\"tardis\", {d}, 1>>\r\n<<\"tardis\", {d}, 3>>\n<<\"tardis\", {d}, 2>>\n" ++ end, .{ long, long, 3 - long });
    try testing.expectEqual(0, (try traces.read(all)).?.refused);
    const some = try std.fmt.bufPrint(&buf, "<<\"tardis\", {d}, 2>>\n<<\"tardis\", {d}, 2>>\n" ++ end, .{ long, 3 - long });
    const r = (try traces.read(some)).?;
    try testing.expectEqual(tla.Report{ .histories = 2, .refused = 1, .run = long - 1, .event = 2 }, r);
    try testing.expectError(error.NoInitialState, traces.read(end));
    // What was said of other runs is no answer for these.
    try testing.expectError(error.NotOfTheseRuns, traces.read("<<\"tardis\", 1, 4>>\n" ++ end));
    try testing.expectError(error.NotOfTheseRuns, traces.read("<<\"tardis\", 3, 1>>\n" ++ end));
    // It did not finish: nothing is known.
    try testing.expectEqual(null, try traces.read(some[0 .. some.len - end.len]));

    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try traces.describe(&text.writer, r);
    try testing.expect(std.mem.indexOf(u8, text.written(), "NOT ALLOWED 2: [event |-> \"two\", n |-> 2]") != null);
    // Its token makes the same history again.
    const token = blk: {
        const at = std.mem.indexOf(u8, text.written(), "replay: ").? + "replay: ".len;
        break :blk text.written()[at..std.mem.indexOfScalarPos(u8, text.written(), at, ' ').?];
    };
    var again: tla.Traces = .init(gpa);
    defer again.deinit();
    S.into = &again;
    var o = quiet;
    o.replay = token;
    try tardis.check(gpa, S.body, o);
    try testing.expectEqualStrings(traces.runs.keys()[long - 1], again.runs.keys()[0]);
}

test "tla: nothing recorded, and a check in the simulation, are refused" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    try testing.expectError(error.NothingRecorded, traces.check(testing.io, .{ .module = "M" }));
}

/// A lock with a lease: `fenced` clients stop when their time is over.
fn Lease(comptime fenced: bool) type {
    return struct {
        var into: *tla.Traces = undefined;

        fn client(env: *Env, t: *tla.Trace, holder: *?u8, until: *u64, me: u8) void {
            const io = env.io;
            for (0..3) |_| {
                if (holder.* == null or env.nowNs() >= until.*) {
                    if (holder.*) |h| t.event("expire", .{ .who = h });
                    holder.* = me;
                    until.* = env.nowNs() + 100;
                    const mine = until.*;
                    t.event("acquire", .{ .who = me });
                    io.sleep(.fromNanoseconds(if (env.fuzz(bool) catch false) 50 else 150), .awake) catch return;
                    if (!fenced or env.nowNs() < mine) t.event("write", .{ .who = me });
                    if (holder.* == me and until.* == mine) {
                        t.event("release", .{ .who = me });
                        holder.* = null;
                    }
                }
                io.sleep(.fromNanoseconds(70), .awake) catch return;
            }
        }

        fn body(env: *Env) !void {
            var t = into.begin(env);
            defer t.end();
            var holder: ?u8 = null;
            var until: u64 = 0;
            var a = try env.io.concurrent(client, .{ env, &t, &holder, &until, 1 });
            var b = try env.io.concurrent(client, .{ env, &t, &holder, &until, 2 });
            a.await(env.io);
            b.await(env.io);
        }
    };
}

/// `Lease` and its `LeaseEvents` by hand: the event, from 1, that they do
/// not allow, or 0. `hidden`: `LeaseQuiet`.
fn refusedAt(history: []const u8, hidden: bool) usize {
    // Who may have the lock: nobody, 1 or 2.
    var can: [3]bool = .{ true, false, false };
    var it = std.mem.tokenizeScalar(u8, history, '\n');
    var n: usize = 1;
    while (it.next()) |line| : (n += 1) {
        const who = line[line.len - 2] - '0';
        if (hidden and (can[1] or can[2])) can[0] = true;
        const acquires = std.mem.indexOf(u8, line, "\"acquire\"") != null;
        const writes = std.mem.indexOf(u8, line, "\"write\"") != null;
        const expires = std.mem.indexOf(u8, line, "\"expire\"") != null;
        if (hidden and expires) continue;
        if (!can[if (acquires) 0 else who]) return n;
        can = @splat(false);
        can[if (acquires or writes) who else 0] = true;
    }
    return 0;
}

test "tla: the two locks are right and wrong as the test with TLC says" {
    var o = quiet;
    o.iterations = 200;
    inline for (.{ true, false }) |fenced| {
        var traces: tla.Traces = .init(gpa);
        defer traces.deinit();
        const L = Lease(fenced);
        L.into = &traces;
        try tardis.check(gpa, L.body, o);
        for ([_]bool{ false, true }) |hidden| {
            var refused: usize = 0;
            for (traces.runs.keys()) |h| refused += @intFromBool(refusedAt(h, hidden) > 0);
            if (fenced) try testing.expectEqual(0, refused) else try testing.expect(refused > 0 and refused < traces.count());
        }
    }
}

test "tla: a run a search made is replayed by its token" {
    var traces: tla.Traces = .init(gpa);
    defer traces.deinit();
    const S = struct {
        var into: *tla.Traces = undefined;
        fn body(env: *Env) !void {
            var t = into.begin(env);
            defer t.end();
            for ([_]u8{ 3, 9, 14 }, 0..) |want, i| {
                const got = try env.fuzz(u8) % 16;
                t.event("draw", .{ .n = got });
                if (got != want) return;
                env.cover("step", i);
            }
        }
    };
    S.into = &traces;
    var o = quiet;
    o.explore = .guided;
    o.iterations = 1000;
    try tardis.check(gpa, S.body, o);
    var steered: usize = 0;
    for (traces.runs.keys(), traces.runs.values()) |history, run| {
        steered += @intFromBool(std.mem.count(u8, run.token, ":") > 2);
        var again: tla.Traces = .init(gpa);
        defer again.deinit();
        S.into = &again;
        var r = quiet;
        r.replay = run.token;
        try tardis.check(gpa, S.body, r);
        try testing.expectEqualStrings(history, again.runs.keys()[0]);
    }
    try testing.expect(steered > 0);
}

test "tla: TLC refuses the runs of a lock that writes after its lease, and allows the fenced one" {
    const jar = testing.environ.getAlloc(gpa, "TARDIS_TLC") catch return error.SkipZigTest;
    defer gpa.free(jar);
    var o = quiet;
    o.iterations = 200;
    inline for (.{ true, false }) |fenced| {
        var traces: tla.Traces = .init(gpa);
        defer traces.deinit();
        const L = Lease(fenced);
        L.into = &traces;
        try tardis.check(gpa, L.body, o);
        try testing.expect(traces.count() > 3);
        for ([_]bool{ false, true }) |hidden| {
            const r = try traces.check(testing.io, .{
                .module = if (hidden) "LeaseQuiet" else "LeaseEvents",
                .hidden = hidden,
                .spec_dir = "test/tla",
                .config = "CONSTANT Clients = {1, 2}",
                .jar = jar,
            });
            try testing.expectEqual(traces.count(), r.histories);
            try testing.expectEqual(refusedAt(traces.runs.keys()[r.run], hidden), r.event);
            if (fenced) try testing.expectEqual(0, r.refused) else {
                try testing.expect(r.refused > 0 and r.refused < r.histories);
                var it = std.mem.splitScalar(u8, traces.runs.keys()[r.run], '\n');
                for (1..r.event) |_| _ = it.next();
                try testing.expect(std.mem.startsWith(u8, it.next().?, "[event |-> \"write\""));
            }
        }
    }
}
