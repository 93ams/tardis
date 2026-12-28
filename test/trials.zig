//! Public crates under system-call mode (`plan5.md` item 23,
//! docs/trials.md): `tempfile`, `redis` and `hickory-resolver` as they were
//! published, each held to what its documentation says. `test/trials` is
//! the crate that drives them.
//!
//! Build the library with `cargo build --target x86_64-unknown-linux-musl`
//! in `test/trials`, then `zig build test-trials -Dtarget=x86_64-linux-musl
//! -Dtrials=<path to the .a>` on Linux x86_64.

const std = @import("std");
const tardis = @import("tardis");
const Env = tardis.Env;
const testing = std.testing;

extern fn trial_replace(seed: u64, sync: bool) c_int;
extern fn trial_config() c_int;
extern fn trial_noclobber(seed: u64) c_int;
extern fn trial_leftovers() c_int;
extern fn trial_kv(seed: u64, steps: u32, slow: u64, writes: usize, careful: bool) c_int;
extern fn trial_kv_half() c_int;
extern fn trial_dns(seed: u64, steps: u32) c_int;

const options: tardis.Options = .{
    .iterations = 400,
    .mode = .syscalls,
    .limits = .{ .fiber_stack_bytes = 1024 * 1024, .trace_ring_len = 4096 },
};

fn skip() bool {
    return !tardis.syscall_mode_supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable();
}

/// What went wrong is named by the number: see the function in `test/trials`.
fn zero(got: c_int) !void {
    return switch (got) {
        0 => {},
        1 => error.Wrong1,
        2 => error.Wrong2,
        3 => error.Wrong3,
        4 => error.Wrong4,
        5 => error.Wrong5,
        else => error.WrongOther,
    };
}

// Which case the body runs: each test sets it before its campaign.
var synced = true;
var slow: u64 = 0;
var writes: usize = 0;
var careful = false;

fn replace(env: *Env) !void {
    env.dir.createDir(env.io, "d", .default_dir) catch return;
    try zero(trial_replace(env.seed, synced));
    // The faults are for the program, not for the check.
    env.heal();
    try zero(trial_leftovers());
    const before = trial_config();
    try env.crashAndReboot(.power_loss);
    const after = trial_config();
    // None, or one that was there, whole. Not synced, it may be anything.
    if (synced) if (after == -2 or after > before) return error.NotWhole;
}

test "tempfile: a file put in place of another is whole, for a reader and after a power cut" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.personas = &.{ .linux_ext4, .linux_xfs, .posix_strict };
    synced = true;
    try tardis.check(testing.allocator, replace, o);
    synced = false;
    try tardis.check(testing.allocator, replace, o);
}

test "tempfile: no temporary file is left by an operation that fails" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.faults = .{ .no_space_ppm = 50_000, .fd_quota_ppm = 50_000 };
    synced = true;
    try tardis.check(testing.allocator, replace, o);
}

fn noclobber(env: *Env) !void {
    try env.dir.createDir(env.io, "d", .default_dir);
    try zero(trial_noclobber(env.seed));
    try zero(trial_leftovers());
}

test "tempfile: of four that want one name, one gets it" {
    if (skip()) return error.SkipZigTest;
    try tardis.check(testing.allocator, noclobber, options);
}

fn kv(env: *Env) !void {
    try zero(trial_kv(env.seed, 12, slow, writes, careful));
}

test "redis: an answer is the one to its command, from a server that is slow" {
    if (skip()) return error.SkipZigTest;
    slow = 0;
    writes = 0;
    try tardis.check(testing.allocator, kv, options);
    slow = 4;
    try tardis.check(testing.allocator, kv, options);
}

test "redis: the server gets whole commands from a client whose writes time out, if it opens a new connection then" {
    if (skip()) return error.SkipZigTest;
    slow = 4;
    writes = 300_000;
    careful = true;
    try tardis.check(testing.allocator, kv, options);
    // `is_open` alone does not say that it must.
    careful = false;
    var o = options;
    o.report = false;
    try testing.expectError(error.Wrong3, tardis.check(testing.allocator, kv, o));
}

fn kvHalf(env: *Env) !void {
    _ = env;
    try zero(trial_kv_half());
}

// As `redis` 1.7.1 is. If a later one closes the connection, this fails and
// can go, with the note in docs/trials.md.
test "redis: after a write that timed out, the next command is inside the one before" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.report = false;
    try testing.expectError(error.Wrong1, tardis.check(testing.allocator, kvHalf, o));
}

fn dns(env: *Env) !void {
    try zero(trial_dns(env.seed, 6));
}

test "hickory-resolver: the address of the name, no older than its TTL, in the time given" {
    if (skip()) return error.SkipZigTest;
    var o = options;
    o.faults = .{ .datagram_loss_ppm = 100_000, .datagram_duplicate_ppm = 50_000 };
    // Not the same twice: see docs/trials.md, "What it showed of TARDIS".
    o.determinism_check_every = 0;
    try tardis.check(testing.allocator, dns, o);
}
