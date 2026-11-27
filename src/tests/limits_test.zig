//! A limit of the simulation that an operation fails on is named, once per
//! run (`Sim.limitHit`): the failure does not look like the code's own.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const tardis = @import("../root.zig");
const Env = tardis.Env;
const Limit = tardis.Sim.Limit;

fn hit(env: *Env, l: Limit) bool {
    return env.sim.limits_hit & (@as(u32, 1) << @backingInt(l)) != 0;
}

fn growsAFile(env: *Env) !void {
    var f = try env.dir.createFile(env.io, "big", .{});
    defer f.close(env.io);
    try env.always("nothing reached yet", env.sim.limits_hit == 0);
    var page: [4096]u8 = @splat('x');
    // One page fits; the second is past `file_pages_max = 1`.
    try f.writePositionalAll(env.io, &page, 0);
    const err = f.writePositionalAll(env.io, &page, 4096);
    try env.always("the write fails as a disk would", err == error.FileTooBig);
    try env.always("and the limit is named", hit(env, .vfs_file_pages_max));
    try env.always("only that one", env.sim.limits_hit == @as(u32, 1) << @backingInt(Limit.vfs_file_pages_max));
}

test "limits: a file past file_pages_max fails with FileTooBig, and the limit is named" {
    var limits: tardis.Limits = .{};
    limits.vfs.file_pages_max = 1;
    try tardis.check(testing.allocator, growsAFile, .{
        .iterations = 3,
        .limits = limits,
        .faults = .{ .short_io_ppm = 0 },
        // The line it prints would be noise in the test's output.
        .report = false,
    });
}

fn opensTooMany(env: *Env) !void {
    var files: [4]Io.File = undefined;
    var opened: usize = 0;
    defer for (files[0..opened]) |f| f.close(env.io);
    while (opened < files.len) : (opened += 1) {
        files[opened] = env.dir.createFile(env.io, "f", .{ .truncate = false }) catch |err| {
            try env.always("ProcessFdQuotaExceeded", err == error.ProcessFdQuotaExceeded);
            break;
        };
    }
    try env.always("handles_max is named", hit(env, .vfs_handles_max));
}

test "limits: one file too many open names handles_max" {
    var limits: tardis.Limits = .{};
    limits.vfs.handles_max = 2;
    try tardis.check(testing.allocator, opensTooMany, .{ .iterations = 2, .limits = limits, .report = false });
}

fn allocatesTooMuch(env: *Env) !void {
    const a = env.allocator.alloc(u8, 4096);
    try env.always("OutOfMemory", a == error.OutOfMemory);
    try env.always("heap_bytes_max is named", hit(env, .heap_bytes_max));
}

test "limits: an allocation past heap_bytes_max names it; an injected OOM does not" {
    var limits: tardis.Limits = .{};
    limits.heap_bytes_max = 1024;
    try tardis.check(testing.allocator, allocatesTooMuch, .{ .iterations = 2, .limits = limits, .report = false });
    try tardis.check(testing.allocator, injectedOom, .{ .iterations = 2, .swarm = false, .faults = .{ .oom_ppm = 1_000_000 } });
}

fn injectedOom(env: *Env) !void {
    const a = env.allocator.alloc(u8, 16);
    try env.always("the injected OOM came", a == error.OutOfMemory);
    try env.always("and names no limit", env.sim.limits_hit == 0);
}

fn idle(io: Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

fn startsTooMany(env: *Env) !void {
    var group: Io.Group = .init;
    var refused = false;
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        group.concurrent(env.io, idle, .{env.io}) catch {
            refused = true;
            break;
        };
    }
    try group.await(env.io);
    try env.always("a task was refused", refused);
    try env.always("tasks_max is named", hit(env, .tasks_max));
}

test "limits: a task past tasks_max names it" {
    var limits: tardis.Limits = .{};
    limits.tasks_max = 4;
    try tardis.check(testing.allocator, startsTooMany, .{ .iterations = 2, .limits = limits, .report = false });
}

fn noLimitReached(env: *Env) !void {
    var f = try env.dir.createFile(env.io, "small", .{});
    try f.writePositionalAll(env.io, "ok", 0);
    f.close(env.io);
    try env.always("nothing named", env.sim.limits_hit == 0);
}

test "limits: a run that reaches none names none" {
    try tardis.check(testing.allocator, noLimitReached, .{ .iterations = 3 });
}

fn setupFillsAFile(env: *Env) !void {
    var f = try env.dir.createFile(env.io, "big", .{});
    defer f.close(env.io);
    var page: [4096]u8 = @splat('x');
    try f.writePositionalAll(env.io, &page, 0);
    _ = f.writePositionalAll(env.io, &page, 4096) catch {};
}

fn bodyFillsItAgain(env: *Env) !void {
    var f = try env.dir.openFile(env.io, "big", .{ .mode = .read_write });
    defer f.close(env.io);
    var page: [4096]u8 = @splat('y');
    _ = f.writePositionalAll(env.io, &page, 4096) catch {};
    try env.always("named", hit(env, .vfs_file_pages_max));
}

test "limits: a limit setup reached keeps a run and its repeat alike (no warm snapshot holds it)" {
    var limits: tardis.Limits = .{};
    limits.vfs.file_pages_max = 1;
    try tardis.check(testing.allocator, bodyFillsItAgain, .{
        .iterations = 20,
        .limits = limits,
        .setup = setupFillsAFile,
        .determinism_check_every = 1,
        .faults = .{ .short_io_ppm = 0 },
        .report = false,
    });
}
