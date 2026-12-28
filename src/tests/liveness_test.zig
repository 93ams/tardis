//! F5 (plan3.md): a run that stays busy without making progress is a
//! finding (`Env.expectProgress`), not a hang.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const Io = std.Io;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .iterations = 10, .report = false, .shrink = false };

fn retriesForEver(env: *Env) !void {
    env.expectProgress("a request is answered", .{ .within_ns = 50 * std.time.ns_per_ms });
    // A client that retries a request nobody answers, with a pause between
    // attempts: virtual time passes, nothing is blocked for ever.
    // Bounded, as every loop here: without the watch the test fails, it
    // does not hang.
    for (0..spin_max) |_| try env.io.sleep(.fromMilliseconds(1), .awake);
}

/// Far more rounds than any bound in this file allows.
const spin_max = 200_000;

test "liveness: retries that sleep for ever are a livelock, by virtual time" {
    try testing.expectError(error.Livelock, tardis.check(gpa, retriesForEver, quiet));
}

fn spins(env: *Env, turn: *u32, mine: u32) void {
    // Each waits for its turn, and no one ever gives it: both stay
    // runnable, and virtual time stands still.
    for (0..spin_max) |_| {
        if (@atomicLoad(u32, turn, .acquire) == mine) break;
        env.dir.access(env.io, "turn", .{}) catch {};
    }
}

fn spinsForEver(env: *Env) !void {
    var turn: u32 = 0;
    env.expectProgress("a turn is taken", .{ .within_steps = 5_000 });
    var a = try env.io.concurrent(spins, .{ env, &turn, 1 });
    var b = try env.io.concurrent(spins, .{ env, &turn, 2 });
    a.await(env.io);
    b.await(env.io);
}

test "liveness: tasks that spin without sleeping are a livelock, by steps" {
    try testing.expectError(error.Livelock, tardis.check(gpa, spinsForEver, quiet));
}

test "liveness: a spinning task is found when no preemption is drawn, and while shrinking" {
    // Found by review (revision 85): steps were counted only where the
    // simulator switched tasks, so a task that span while another was
    // runnable and no preemption came was never stopped. Shrinking a
    // livelock runs exactly that (a dropped decision is no preemption).
    try testing.expectError(error.Livelock, tardis.check(gpa, spinsForEver, .{ .iterations = 3, .report = false, .shrink = false, .preempt_ppm = 0 }));
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.Livelock, tardis.check(gpa, spinsForEver, .{ .iterations = 3, .report = false, .shrink_runs_max = 50, .shrink_report = &report }));
}

/// Two tasks wait by looking for what a third does.
fn waitsByLooking(env: *Env) !void {
    const Shared = struct {
        ready: tardis.atomic.Value(u32) = .init(0),
        fn look(s: *@This()) void {
            while (s.ready.load(.seq_cst) == 0) std.atomic.spinLoopHint();
        }
        fn raise(s: *@This()) void {
            s.ready.store(1, .seq_cst);
        }
    };
    var s: Shared = .{};
    var a = try env.io.concurrent(Shared.look, .{&s});
    defer a.await(env.io);
    var b = try env.io.concurrent(Shared.look, .{&s});
    defer b.await(env.io);
    var c = try env.io.concurrent(Shared.raise, .{&s});
    defer c.await(env.io);
    s.look();
    return error.Raised;
}

test "liveness: tasks that wait by looking give way when no decision stops them" {
    // Revision 217: shrinking such a run, or one without preemptions,
    // never came to an end.
    try testing.expectError(error.Raised, tardis.check(gpa, waitsByLooking, .{ .iterations = 3, .report = false }));
    try testing.expectError(error.Raised, tardis.check(gpa, waitsByLooking, .{ .iterations = 3, .report = false, .preempt_ppm = 0 }));
}

fn setupArms(env: *Env) !void {
    env.expectProgress("a request is answered", .{ .within_ns = 20 * std.time.ns_per_ms });
}

fn stopsAfterSetup(env: *Env) !void {
    for (0..spin_max) |_| try env.io.sleep(.fromMilliseconds(1), .awake);
}

test "liveness: a watch armed in setup is in force in every iteration" {
    // Found by review (revision 85): warm-started iterations began
    // without it.
    var log: tardis.FailureLog = .{};
    try testing.expectError(error.Livelock, tardis.check(gpa, stopsAfterSetup, .{ .iterations = 6, .report = false, .shrink = false, .setup = setupArms, .keep_going = &log }));
    try testing.expectEqual(@as(u32, 6), log.failures());
}

fn spinsAlone(env: *Env) !void {
    env.expectProgress("the loop ends", .{ .within_steps = 5_000 });
    // The only runnable task: it never reaches a scheduling point, and its
    // operations count as steps all the same.
    for (0..spin_max) |_| env.dir.access(env.io, "done", .{}) catch {};
}

test "liveness: a task that spins alone is a livelock" {
    try testing.expectError(error.Livelock, tardis.check(gpa, spinsAlone, quiet));
}

fn makesProgress(env: *Env) !void {
    // Unwatched: nothing to feed, nothing happens.
    env.progress("a request is answered");
    env.expectProgress("a request is answered", .{ .within_ns = 50 * std.time.ns_per_ms, .within_steps = 100_000 });
    for (0..100) |_| {
        try env.io.sleep(.fromMilliseconds(40), .awake);
        env.progress("a request is answered");
    }
    // A second watch does not disturb the first, and new bounds count as
    // progress.
    env.expectProgress("a batch is written", .{ .within_ns = std.time.ns_per_s });
    try env.io.sleep(.fromMilliseconds(45), .awake);
    env.expectProgress("a request is answered", .{ .within_ns = std.time.ns_per_s });
    try env.io.sleep(.fromMilliseconds(900), .awake);
    env.progressDone("a request is answered");
    env.progressDone("a batch is written");
    // Done: a long quiet time is no longer a finding.
    try env.io.sleep(.fromSeconds(3600), .awake);
}

test "liveness: a run that reports progress within its bounds passes, and a finished watch is not checked" {
    try tardis.check(gpa, makesProgress, .{ .iterations = 10 });
}

fn onlyOneStops(env: *Env) !void {
    env.expectProgress("reads", .{ .within_ns = 10 * std.time.ns_per_ms });
    env.expectProgress("writes", .{ .within_ns = 10 * std.time.ns_per_ms });
    // Reads go on; writes stop. Being busy elsewhere does not hide it.
    for (0..1000) |_| {
        try env.io.sleep(.fromMilliseconds(1), .awake);
        env.progress("reads");
    }
}

test "liveness: each watch is its own: progress on one does not feed another" {
    try testing.expectError(error.Livelock, tardis.check(gpa, onlyOneStops, quiet));
}

/// Livelocks only when the first byte drawn is a multiple of 8.
fn rareLivelock(env: *Env) !void {
    const x = try env.fuzz(u8);
    env.expectProgress("work is done", .{ .within_ns = 20 * std.time.ns_per_ms });
    if (x % 8 == 0) {
        for (0..spin_max) |_| try env.io.sleep(.fromMilliseconds(1), .awake);
    }
    env.progressDone("work is done");
}

test "liveness: a livelock is found by a campaign, shrinks, and its token replays to the same error" {
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.Livelock, tardis.check(gpa, rareLivelock, .{ .iterations = 200, .report = false, .shrink_report = &report }));
    try testing.expect(report.token().len > 0);
    for (0..3) |_| {
        try testing.expectError(error.Livelock, tardis.check(gpa, rareLivelock, .{ .replay = report.token(), .report = false }));
    }
}

fn countsRuns(env: *Env) !void {
    _ = env;
    runs += 1;
}

var runs: u32 = 0;

test "presets: each is the defaults with a campaign of its size, and a preset fills in only what a check left alone" {
    const defaults: tardis.Options = .{};
    const quick: tardis.Options = .quick;
    const nightly: tardis.Options = .nightly;
    try testing.expectEqual(@as(u32, 20), quick.iterations);
    try testing.expectEqual(tardis.Explore.guided, nightly.explore);
    try testing.expectEqual(defaults.preempt_ppm, nightly.preempt_ppm);

    var o: tardis.Options = .{};
    tardis.Preset.nightly.apply(&o);
    try testing.expectEqual(@as(u32, 10_000), o.iterations);
    try testing.expectEqual(tardis.Explore.guided, o.explore);
    // A check that chose its own size keeps it.
    o = .{ .iterations = 5 };
    tardis.Preset.thorough.apply(&o);
    try testing.expectEqual(@as(u32, 5), o.iterations);
    try testing.expectEqual(tardis.Explore.random, o.explore);
    // Guided exploration would change what `keep_going` promises.
    var log: tardis.FailureLog = .{};
    o = .{ .keep_going = &log };
    tardis.Preset.nightly.apply(&o);
    try testing.expectEqual(tardis.Explore.random, o.explore);

    // A preset as the whole argument.
    runs = 0;
    try tardis.check(gpa, countsRuns, .quick);
    try testing.expect(runs >= 20);
}

fn noSetup(env: *Env) !void {
    _ = env;
}

test "liveness: a livelock or a deadlock in a forked iteration is a failed run, not a second test process" {
    // Found by review (revision 85): the child returned through the
    // driver it had inherited from the parent.
    try testing.expectError(error.Livelock, tardis.check(gpa, retriesForEver, .{ .iterations = 3, .report = false, .shrink = false, .fork = true, .setup = noSetup }));
    try testing.expectError(error.Deadlock, tardis.check(gpa, waitsForEver, .{ .iterations = 3, .report = false, .shrink = false, .fork = true, .setup = noSetup }));
}

fn neverSet(io: Io, flag: *u32) void {
    while (@atomicLoad(u32, flag, .acquire) == 0) io.futexWaitUncancelable(u32, flag, 0);
}

fn waitsForEver(env: *Env) !void {
    var flag: u32 = 0;
    var f = try env.io.concurrent(neverSet, .{ env.io, &flag });
    f.await(env.io);
}

// ---------------------------------------------------------------------------
// Leads-to: `Env.promise` and `Env.fulfil`

const Variant = enum { answers_all, drops_some };

/// A server that answers each request by its id after a while, and, as a
/// variant, forgets the ones whose id ends in 3 when it is busy: the
/// server stays busy and answers others, so no progress watch would see
/// it; only the promise of that one request does.
fn server(env: *Env, inbox: *Io.Queue(u32), variant: Variant) !void {
    var busy: u32 = 0;
    while (true) {
        const id = try inbox.getOne(env.io);
        busy += 1;
        try env.io.sleep(.fromMilliseconds(1 + (try env.fuzz(u8)) % 4), .awake);
        if (variant == .drops_some and id % 10 == 3 and busy % 2 == 0) continue;
        env.fulfil("each request is answered", id);
    }
}

fn serverTask(env: *Env, inbox: *Io.Queue(u32), variant: Variant) Io.Cancelable!void {
    server(env, inbox, variant) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

fn requests(env: *Env, variant: Variant) !void {
    var buf: [64]u32 = undefined;
    var inbox: Io.Queue(u32) = .init(&buf);
    var group: Io.Group = .init;
    defer group.cancel(env.io);
    try group.concurrent(env.io, serverTask, .{ env, &inbox, variant });
    for (0..40) |i| {
        const id: u32 = @intCast(i);
        env.promise("each request is answered", id, .{ .within_ns = 50 * std.time.ns_per_ms });
        try inbox.putOne(env.io, id);
        // Slower than the server's 1 to 4 ms per request: a queue that
        // grew would break promises in either variant.
        try env.io.sleep(.fromMilliseconds(5), .awake);
    }
    // Long enough for every promise to be kept or broken.
    try env.io.sleep(.fromMilliseconds(100), .awake);
    try env.always("no request is still waiting", env.promisesOutstanding("each request is answered") == 0);
}

fn answersAll(env: *Env) !void {
    return requests(env, .answers_all);
}

fn dropsSome(env: *Env) !void {
    return requests(env, .drops_some);
}

test "leads-to: a request never answered breaks its promise, though the server keeps answering others" {
    var o = quiet;
    o.iterations = 40;
    try testing.expectError(error.Livelock, tardis.check(gpa, dropsSome, o));
}

test "leads-to: a server that answers every request keeps every promise" {
    try tardis.check(gpa, answersAll, .{ .iterations = 40 });
}

fn promiseBookkeeping(env: *Env) !void {
    const b: tardis.ProgressBound = .{ .within_ns = std.time.ns_per_s };
    env.fulfil("p", 1); // none outstanding: nothing
    env.promise("p", 1, b);
    env.promise("p", 2, b);
    env.promise("p", 1, b); // again: still one promise for key 1
    env.promise("q", 1, b); // another name, the same key
    try env.always("three of p and q", env.promisesOutstanding("p") == 2 and env.promisesOutstanding("q") == 1);
    env.fulfil("p", 1);
    env.fulfil("p", 1); // twice: nothing more
    try env.always("one of p left", env.promisesOutstanding("p") == 1 and env.promisesOutstanding("q") == 1);
    env.fulfil("p", 2);
    env.fulfil("q", 1);
    try env.always("none left", env.promisesOutstanding("p") == 0 and env.promisesOutstanding("q") == 0);
    // A promise left outstanding at the end, its bound not run out, is
    // not a failure.
    env.promise("p", 9, b);
}

test "leads-to: promises are counted per name and key, and fulfilling one twice is harmless" {
    try tardis.check(gpa, promiseBookkeeping, .{ .iterations = 3 });
}

fn renewed(env: *Env) !void {
    // Promised again before its bound runs out, a key's bound starts again.
    for (0..10) |_| {
        env.promise("renewed", 7, .{ .within_ns = 20 * std.time.ns_per_ms });
        try env.io.sleep(.fromMilliseconds(15), .awake);
    }
    env.fulfil("renewed", 7);
}

test "leads-to: promising a key again starts its bound again" {
    try tardis.check(gpa, renewed, .{ .iterations = 3 });
}

fn manyPromises(env: *Env) !void {
    const b: tardis.ProgressBound = .{ .within_ns = std.time.ns_per_s };
    // Far more than any fixed table would hold, outstanding at once.
    for (0..500) |i| env.promise("many", i, b);
    try env.always("500 outstanding", env.promisesOutstanding("many") == 500);
    for (0..500) |i| env.fulfil("many", i);
    try env.always("none outstanding", env.promisesOutstanding("many") == 0);
    // And again, one at a time, past any small counter's range.
    for (0..1000) |i| {
        env.promise("one at a time", i, b);
        env.fulfil("one at a time", i);
    }
    try env.always("none left", env.promisesOutstanding("one at a time") == 0);
    // With nothing outstanding the run is as if none were ever made: time
    // passes and nothing is checked.
    try env.io.sleep(.fromSeconds(5), .awake);
}

test "leads-to: hundreds of promises outstanding at once, and a thousand made and kept one by one" {
    try tardis.check(gpa, manyPromises, .{ .iterations = 3 });
}

fn manyBroken(env: *Env) !void {
    // Hundreds outstanding and none fulfilled: a failed run, not a crash.
    for (0..300) |i| env.promise("never kept", i, .{ .within_ns = std.time.ns_per_ms });
    try env.io.sleep(.fromMilliseconds(10), .awake);
}

test "leads-to: hundreds of broken promises fail the run cleanly" {
    try testing.expectError(error.Livelock, tardis.check(gpa, manyBroken, quiet));
}
