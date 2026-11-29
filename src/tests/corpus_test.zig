//! E4 (plan3.md): what a campaign keeps for the next one.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

/// The lock of `explore_test.zig`: five consecutive 1-in-16 choices.
fn combinationLock(env: *Env) !void {
    const code = [_]u8{ 7, 2, 13, 5, 11 };
    var depth: u64 = 0;
    for (code) |digit| {
        const d = (try env.fuzz(u8)) % 16;
        if (d != digit) break;
        depth += 1;
        env.cover("depth", depth);
    }
    try env.always("the lock stays shut", depth < code.len);
}

fn tmpPath(tmp: *const testing.TmpDir, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path}) catch unreachable;
}

/// Writes a file for each of a few drawn numbers, then fails: the run
/// as found writes some, the shrunk run none.
fn alwaysFails(env: *Env) !void {
    for (0..6) |_| {
        if ((try env.fuzz(u8)) % 4 != 0) try env.dir.writeFile(env.io, .{ .sub_path = "f", .data = "x" });
    }
    try env.always("this never holds", false);
}

test "trace_dir: a failure leaves the trace of the run as found and of the shrunk run" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, alwaysFails, .{ .iterations = 3, .report = false, .trace_dir = dir }));
    // The same check again: the same seed, and a name of its own.
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, alwaysFails, .{ .iterations = 3, .report = false, .trace_dir = dir }));
    // A token replayed leaves its trace too.
    var report: tardis.ShrinkReport = .{};
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, alwaysFails, .{ .iterations = 3, .report = false, .shrink_report = &report }));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, alwaysFails, .{ .replay = report.token(), .report = false, .trace_dir = dir }));
    var found: usize = 0;
    var shrunk: usize = 0;
    var numbered: usize = 0;
    var found_events: usize = 0;
    var shrunk_events: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |e| {
        try testing.expect(std.mem.endsWith(u8, e.name, ".trace.json"));
        // Named for the persona and the seed of the replay line.
        try testing.expect(std.mem.indexOf(u8, e.name, "-linux_ext4-") != null);
        const is_shrunk = std.mem.endsWith(u8, e.name, ".shrunk.trace.json");
        if (is_shrunk) shrunk += 1 else found += 1;
        if (std.mem.indexOf(u8, e.name, "-1.") != null or std.mem.indexOf(u8, e.name, "-2.") != null) numbered += 1;
        var file_buf: [64 * 1024]u8 = undefined;
        const text = try tmp.dir.readFile(testing.io, e.name, &file_buf);
        // A JSON array that holds the failing assertion.
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
        defer parsed.deinit();
        const events = parsed.value.array.items.len;
        try testing.expect(events > 0);
        try testing.expect(std.mem.indexOf(u8, text, "this never holds") != null);
        if (is_shrunk) shrunk_events = @max(shrunk_events, events) else found_events = @max(found_events, events);
    }
    // Two campaigns, each with the run as found and the shrunk run, and
    // the replayed token (the shrunk run again, found as it is).
    try testing.expectEqual(@as(usize, 3), found);
    try testing.expectEqual(@as(usize, 2), shrunk);
    try testing.expectEqual(@as(usize, 3), numbered);
    // The shrunk file is the shrunk run: it wrote no file.
    try testing.expect(shrunk_events < found_events);
}

test "trace_dir: a passing campaign leaves nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    try tardis.check(gpa, combinationLock, .{ .iterations = 3, .trace_dir = dir });
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(testing.io) == null);
}

fn corpusFiles(tmp: *testing.TmpDir) !usize {
    var n: usize = 0;
    var it = tmp.dir.iterate();
    while (try it.next(testing.io)) |e| {
        if (std.mem.endsWith(u8, e.name, ".corpus")) n += 1;
        // A save leaves no temporary file behind.
        try testing.expect(!std.mem.endsWith(u8, e.name, ".tmp"));
    }
    return n;
}

/// Opens the lock across campaigns of `iterations` each, every one with a
/// new campaign seed (as the nightly salt gives); returns the campaign that
/// opened it, or null after `campaigns`.
fn campaignsToOpen(dir: ?[]const u8, iterations: u32, campaigns: u32) !?u32 {
    for (0..campaigns) |c| {
        tardis.check(gpa, combinationLock, .{
            .iterations = iterations,
            .campaign_seed = 0xC0FFEE + c,
            .explore = .guided,
            .determinism_check_every = 0,
            .report = false,
            .shrink = false,
            .corpus_dir = dir,
            .corpus_name = "lock.corpus",
        }) catch |err| {
            try testing.expectEqual(error.AssertionFailed, err);
            return @intCast(c);
        };
    }
    return null;
}

test "corpus: guided campaigns that keep their corpus open a lock that the same campaigns without it do not" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    // A campaign of 300 iterations starting empty never gets past the
    // first digits. Keeping the corpus, the campaigns reach the fourth
    // digit by the third, and then go on mutating from it (measured: the
    // 24th campaign opens the lock, about 7000 runs in all; one campaign
    // needs about as many, `explore_test.zig`).
    try testing.expectEqual(@as(?u32, null), try campaignsToOpen(null, 300, 30));
    const opened = try campaignsToOpen(dir, 300, 30);
    try testing.expect(opened != null);
    try testing.expect(opened.? > 2);
    try testing.expectEqual(@as(usize, 1), try corpusFiles(&tmp));
}

var fixed = false;

/// Fails for one input in 64 until `fixed`.
fn rareBug(env: *Env) !void {
    const x = try env.fuzz(u8);
    if (!fixed) try env.always("x is not a multiple of 64", x % 64 != 0);
}

fn runRare(dir: []const u8, iterations: u32, seed: u64) !void {
    return tardis.check(gpa, rareBug, .{
        .iterations = iterations,
        .campaign_seed = seed,
        .personas = &.{ .linux_ext4, .windows_ntfs },
        .report = false,
        .shrink = false,
        .corpus_dir = dir,
    });
}

test "corpus: a failed run is run first by the next campaign until it passes" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    fixed = false;
    defer fixed = false;

    try testing.expectError(error.AssertionFailed, runRare(dir, 2000, 1));
    try testing.expectEqual(@as(usize, 1), try corpusFiles(&tmp));
    // No iterations of its own: only the kept run, which fails again.
    try testing.expectError(error.AssertionFailed, runRare(dir, 0, 2));
    try testing.expectError(error.AssertionFailed, runRare(dir, 0, 3));
    // Fixed: the kept run passes and is dropped.
    fixed = true;
    try runRare(dir, 0, 4);
    fixed = false;
    try runRare(dir, 0, 5);
    try testing.expectEqual(@as(usize, 1), try corpusFiles(&tmp));
}

test "corpus: a damaged file is replaced, and a seed replay does not touch the file" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lock.corpus", .data = "not a corpus" });
    try testing.expectEqual(@as(?u32, null), try campaignsToOpen(dir, 50, 1));
    const bytes = try tmp.dir.readFileAlloc(testing.io, "lock.corpus", gpa, .limited(1 << 20));
    defer gpa.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, "TARDISK1"));

    // Replaying a seed keeps nothing.
    fixed = true;
    defer fixed = false;
    try tardis.check(gpa, rareBug, .{ .seed = 0, .report = false, .corpus_dir = dir });
    try testing.expectEqual(@as(usize, 1), try corpusFiles(&tmp));
}

test "corpus: the default file name follows the test, and two checks in one test keep two files" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    fixed = true;
    defer fixed = false;
    try tardis.check(gpa, rareBug, .{ .iterations = 5, .report = false, .corpus_dir = dir });
    try tardis.check(gpa, rareBug, .{ .iterations = 5, .report = false, .corpus_dir = dir });
    try testing.expectEqual(@as(usize, 1), try corpusFiles(&tmp));
    {
        // The test's name from the debug info, or the body's without it.
        var it = tmp.dir.iterate();
        const e = (try it.next(testing.io)).?;
        try testing.expect(std.mem.indexOf(u8, e.name, "default_file_name") != null or std.mem.startsWith(u8, e.name, "rareBug-"));
    }
    try tardis.check(gpa, rareBug, .{ .iterations = 5, .report = false, .corpus_dir = dir, .personas = &.{.windows_ntfs} });
    try testing.expectEqual(@as(usize, 2), try corpusFiles(&tmp));
}

var resume_seen: [64]u64 = undefined;
var resume_len: usize = 0;
/// The seed whose run fails, if any.
var resume_fails: ?u64 = null;

/// Notes each run's seed; fails for `resume_fails`.
fn resumable(env: *Env) !void {
    if (resume_len < resume_seen.len) {
        resume_seen[resume_len] = env.sim.seed;
        resume_len += 1;
    }
    if (resume_fails) |seed| if (env.sim.seed == seed) return error.Stopped;
}

fn iterationSeed(i: u32) u64 {
    return tardis.runSeed(tardis.default_campaign_seed, i, 0);
}

fn resumeCampaign(dir: []const u8, iterations: u32, on: bool, fails_at: ?u32) !void {
    resume_len = 0;
    resume_fails = if (fails_at) |i| iterationSeed(i) else null;
    defer resume_fails = null;
    try tardis.check(gpa, resumable, .{
        .iterations = iterations,
        .report = false,
        .shrink = false,
        .corpus_dir = dir,
        .corpus_name = "resume",
        .resume_campaign = on,
        .resume_save_ns = 0,
        .determinism_check_every = 0,
    });
}

test "resume_campaign: a campaign stopped before its end goes on where it stopped, with the seeds it would have had" {
    // Not under the security layer, where a campaign is never resumed.
    if (tardis.security_by_default) return error.SkipZigTest;
    // Not when the environment chooses the runs.
    for ([_][]const u8{ "TARDIS_EXPLORE", "TARDIS_PRESET", "TARDIS_SEED", "TARDIS_REPLAY", "TARDIS_CAMPAIGN_SALT", "TARDIS_ITERATIONS_SCALE", "TARDIS_RESUME" }) |name| {
        if (testing.environ.getAlloc(gpa, name)) |value| {
            gpa.free(value);
            return error.SkipZigTest;
        } else |_| {}
    }
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);

    // Stopped at iteration 7, by a failure.
    try testing.expectError(error.Stopped, resumeCampaign(dir, 20, true, 7));
    // Iterations 0 to 7 ran.
    for (resume_seen[0..8], 0..) |seed, i| try testing.expectEqual(iterationSeed(@intCast(i)), seed);
    // The next goes on at 7 (after the failed run, kept and run first):
    // iterations 7 to 19, with the seeds an unbroken campaign gives them.
    try resumeCampaign(dir, 20, true, null);
    try testing.expectEqual(@as(usize, 1 + 13), resume_len);
    try testing.expectEqual(iterationSeed(7), resume_seen[0]);
    for (resume_seen[1..resume_len], 7..) |seed, i| try testing.expectEqual(iterationSeed(@intCast(i)), seed);
    // That one ran to its end: nothing is left of it.
    try resumeCampaign(dir, 20, true, null);
    try testing.expectEqual(@as(usize, 0), resume_len);

    // Another campaign (other iterations) is its own: it starts at 0, and
    // goes on where it stopped.
    try testing.expectError(error.Stopped, resumeCampaign(dir, 30, true, 5));
    for (resume_seen[0..6], 0..) |seed, i| try testing.expectEqual(iterationSeed(@intCast(i)), seed);
    try resumeCampaign(dir, 30, true, null);
    try testing.expectEqual(@as(usize, 1 + 25), resume_len);
    try testing.expectEqual(iterationSeed(5), resume_seen[1]);

    // Off: nothing is kept to resume...
    try testing.expectError(error.Stopped, resumeCampaign(dir, 40, false, 4));
    try resumeCampaign(dir, 40, true, null);
    try testing.expectEqual(@as(usize, 1 + 40), resume_len);
    try testing.expectEqual(iterationSeed(0), resume_seen[1]);
    // ... and nothing kept is resumed.
    try testing.expectError(error.Stopped, resumeCampaign(dir, 50, true, 9));
    try resumeCampaign(dir, 50, false, null);
    try testing.expectEqual(@as(usize, 1 + 50), resume_len);
}

var sometimes_fails: ?u64 = null;

/// True only in the run of iteration 0; fails at `sometimes_fails`.
fn sometimesEarly(env: *Env) !void {
    env.sometimes("only the first iteration", env.sim.seed == iterationSeed(0));
    if (sometimes_fails) |seed| if (env.sim.seed == seed) return error.Stopped;
}

test "resume_campaign: a resumed campaign does not fail a sometimes that only its earlier part saw" {
    for ([_][]const u8{ "TARDIS_EXPLORE", "TARDIS_PRESET", "TARDIS_SEED", "TARDIS_REPLAY", "TARDIS_CAMPAIGN_SALT", "TARDIS_ITERATIONS_SCALE", "TARDIS_RESUME" }) |name| {
        if (testing.environ.getAlloc(gpa, name)) |value| {
            gpa.free(value);
            return error.SkipZigTest;
        } else |_| {}
    }
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const dir = tmpPath(&tmp, &buf);
    const options: tardis.Options = .{ .iterations = 10, .report = false, .shrink = false, .corpus_dir = dir, .corpus_name = "sometimes", .resume_campaign = true, .determinism_check_every = 0 };
    sometimes_fails = iterationSeed(4);
    try testing.expectError(error.Stopped, tardis.check(gpa, sometimesEarly, options));
    sometimes_fails = null;
    try tardis.check(gpa, sometimesEarly, options);
    // Nothing left: no iteration, and no failure for it.
    try tardis.check(gpa, sometimesEarly, options);
    // Found by review: a sometimes never true is not hidden by the next
    // campaign taking the first for one that ran to its end.
    var never = options;
    never.corpus_name = "never";
    try testing.expectError(error.SometimesNeverTrue, tardis.check(gpa, sometimesNever, never));
    try testing.expectError(error.SometimesNeverTrue, tardis.check(gpa, sometimesNever, never));
}

fn sometimesNever(env: *Env) !void {
    env.sometimes("never", false);
}
