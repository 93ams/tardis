//! Files seeded before the code under test starts (`Env.seedFile`,
//! plan4.md R1's `seedOnce`, revision 188).

const std = @import("std");
const tardis = @import("../root.zig");
const testing = std.testing;
const linux = std.os.linux;

fn readAll(env: *tardis.Env, path: []const u8, buf: []u8) ![]const u8 {
    return env.dir.readFile(env.io, path, buf);
}

/// A read that tries again while faults make it fail, as a program would.
fn readRetrying(env: *tardis.Env, path: []const u8, buf: []u8) ![]const u8 {
    var tries: u32 = 0;
    while (true) : (tries += 1) {
        if (env.dir.readFile(env.io, path, buf)) |text| return text else |err| if (tries == 1000) return err;
    }
}

fn seedsUnderFaults(env: *tardis.Env) !void {
    // Rules and expectations on the seeded paths: none of them sees it.
    env.calls().fail(.create, .{ .path = "etc/**" }, error.AccessDenied, .{});
    env.calls().fail(.write, .{ .path = "etc/**" }, error.NoSpaceLeft, .{});
    env.calls().expectNone(.create, .{ .path = "etc/**" });
    env.calls().expectNone(.mkdir, .{ .path = "etc" });
    try env.seedFile("etc/app/app.conf", "port=8080\n");
    try env.seedFile("/top", "");
    // A power loss, with torn writes and lost metadata drawn, keeps them.
    try env.crashAndReboot(.power_loss);
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("port=8080\n", try readRetrying(env, "etc/app/app.conf", &buf));
    try testing.expectEqualStrings("", try readRetrying(env, "top", &buf));
}

test "seed: a seeded file is there, durable, and no fault, rule or expectation sees it being made" {
    try tardis.check(testing.allocator, seedsUnderFaults, .{ .iterations = 60, .faults = .{ .io_error_ppm = 300_000, .short_io_ppm = 300_000 }, .personas = &.{ .linux_ext4, .linux_xfs, .windows_ntfs, .posix_strict, .macos_apfs, .freebsd_zfs } });
}

fn seedsBesideOthers(env: *tardis.Env) !void {
    const io = env.io;
    try env.dir.writeFile(io, .{ .sub_path = "kept", .data = "mine" });
    try env.dir.createDirPath(io, "adir");
    try env.dir.symLink(io, "nowhere", "link", .{});
    // What is there is left as it is: a file, a directory, a link that
    // leads nowhere, and on a case-insensitive persona a name that
    // differs only in case.
    try env.seedFile("kept", "seeded");
    try env.seedFile("adir", "seeded");
    try env.seedFile("link", "seeded");
    try env.seedFile("KEPT", "seeded");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("mine", try readAll(env, "kept", &buf));
    try testing.expectError(error.FileNotFound, env.dir.openFile(io, "nowhere", .{}));
    const insensitive = env.sim.vfs.persona.caseInsensitive();
    try testing.expectEqualStrings(if (insensitive) "mine" else "seeded", try readAll(env, "KEPT", &buf));
    // Seeding again does nothing: once.
    try env.io.sleep(.fromSeconds(5), .awake);
    try env.seedFile("new", "first");
    try env.seedFile("new", "second");
    try testing.expectEqualStrings("first", try readAll(env, "new", &buf));
    // Dated as if there before the run: before "kept", written at its start
    // too, on personas whose clock ticks coarsely; never after it.
    const seeded = (try env.dir.statFile(io, "new", .{})).mtime.nanoseconds;
    const written = (try env.dir.statFile(io, "kept", .{})).mtime.nanoseconds;
    try testing.expect(seeded <= written);
    try env.dir.writeFile(io, .{ .sub_path = "later", .data = "x" });
    try testing.expect(seeded + 5 * std.time.ns_per_s <= (try env.dir.statFile(io, "later", .{})).mtime.nanoseconds);
    // A file in the way of its directory is an error.
    try testing.expectError(error.NotDir, env.seedFile("kept/inner", "x"));
    // The names made before the seed were committed with it, as the
    // documentation says: a power loss keeps the unsynced "kept".
    try env.crashAndReboot(.power_loss);
    try env.dir.access(io, "kept", .{});
    try env.dir.access(io, "adir", .{});
    try testing.expectEqualStrings("first", try readAll(env, "new", &buf));
}

test "seed: what is already there is left as it is, a second seed does nothing, and names made before it are made durable" {
    try tardis.check(testing.allocator, seedsBesideOthers, .{ .iterations = 20, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .personas = &.{ .linux_ext4, .macos_apfs, .windows_ntfs } });
}

fn seedRefusals(env: *tardis.Env) !void {
    const io = env.io;
    // Paths a program could not create a file at.
    for ([_][]const u8{ "", "/", ".", "etc/..", "x/../y", "a/.", "etc/app.conf/" }) |path| {
        try testing.expectError(error.BadPathName, env.seedFile(path, "x"));
    }
    try testing.expectError(error.FileNotFound, env.dir.access(io, "x", .{}));
    try testing.expectError(error.FileNotFound, env.dir.access(io, "a", .{}));
    try testing.expectError(error.FileNotFound, env.dir.access(io, "etc", .{}));
    // Past file_pages_max (6 pages), and past the pool (4 pages): no file
    // is left, and a seed that fits is made after them.
    const page = 4096;
    var big: [7 * page]u8 = undefined;
    @memset(&big, 'a');
    try testing.expectError(error.FileTooBig, env.seedFile("big", &big));
    try testing.expectError(error.NoSpaceLeft, env.seedFile("big", big[0 .. 6 * page]));
    try testing.expectError(error.FileNotFound, env.dir.access(io, "big", .{}));
    // Nor does a power loss that loses names bring it back.
    try env.crashAndReboot(.power_loss);
    try testing.expectError(error.FileNotFound, env.dir.access(io, "big", .{}));
    // A size past the limit where something is: left as it is.
    try env.seedFile("kept", "mine");
    try env.seedFile("kept", &big);
    try env.seedFile("big", big[0 .. 2 * page]);
    try env.crashAndReboot(.power_loss);
    const st = try env.dir.statFile(io, "big", .{});
    try testing.expectEqual(@as(u64, 2 * page), st.size);
}

test "seed: a path a file cannot be made at is refused, and a seed that fails leaves no file" {
    var limits: tardis.Limits = .{};
    limits.vfs.file_pages_max = 6;
    limits.vfs.pages_max = 4;
    try tardis.check(testing.allocator, seedRefusals, .{ .iterations = 40, .limits = limits, .report = false, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

fn seedInSetup(env: *tardis.Env) !void {
    try env.seedFile("etc/app.conf", "port=8080\n");
}

fn readsSeed(env: *tardis.Env) !void {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("port=8080\n", try readRetrying(env, "etc/app.conf", &buf));
    try env.crashAndReboot(.power_loss);
    try testing.expectEqualStrings("port=8080\n", try readRetrying(env, "etc/app.conf", &buf));
}

test "seed: a file seeded in setup is there in every iteration, warm start or not" {
    var warm: tardis.WarmReport = .{};
    try tardis.check(testing.allocator, readsSeed, .{ .iterations = 30, .setup = seedInSetup, .warm_report = &warm });
    // A security layer (`-Dsec`) runs setup every time.
    if (!tardis.security_by_default) try testing.expect(warm.restores > 0);
    try tardis.check(testing.allocator, readsSeed, .{ .iterations = 10, .setup = seedInSetup, .warm_restore = false });
}

fn recordsNothing(env: *tardis.Env) !void {
    try env.seedFile("etc/app.conf", "port=8080\n");
    var buf: [32]u8 = undefined;
    _ = try readAll(env, "etc/app.conf", &buf);
}

test "seed: a recording lists the program's open of a seeded file, and not its making" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    try tardis.check(testing.allocator, recordsNothing, .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .record_calls = path });
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "expect(.open, .{ .path = \"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "app.conf\" }, .{ .at_least = 1, .at_most = 1 })") != null);
    try testing.expect(std.mem.indexOf(u8, text, "expect(.create") == null);
    try testing.expect(std.mem.indexOf(u8, text, "expect(.write") == null);
    try testing.expect(std.mem.indexOf(u8, text, "expect(.mkdir") == null);
}

fn rawReadsSeed(env: *tardis.Env) !void {
    try env.seedFile("etc/app.conf", "port=8080\n");
    const fd = linux.openat(-100, "/etc/app.conf", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd));
    defer _ = linux.close(@intCast(fd));
    var buf: [32]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    try testing.expectEqualStrings("port=8080\n", buf[0..n]);
}

test "seed: in system-call mode the program reads a seeded file" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawReadsSeed, .{ .iterations = 2, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}
