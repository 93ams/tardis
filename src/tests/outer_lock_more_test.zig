//! More of a lock another program holds (`Env.lockedByAnother`).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const s = std.time.ns_per_s;
const linux_only: tardis.Options = .{ .iterations = 5, .report = false, .personas = &.{.linux_ext4} };

fn open(env: *Env, path: []const u8) !std.Io.File {
    return env.dir.openFile(env.io, path, .{ .mode = .read_write });
}

test "outer lock: one that ended leaves its place to another" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            for (0..8) |_| try env.lockedByAnother("a", .shared, s);
            try env.io.sleep(.fromSeconds(2), .awake);
            try env.lockedByAnother("a", .shared, s);
        }
    }.body, linux_only);
}

test "outer lock: it ends with a file that is gone for good" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.lockedByAnother("b", .exclusive, std.math.maxInt(u64));
            try env.dir.deleteFile(io, "b");
            // Synced, so that the file's number is free again.
            const d = try env.dir.openDir(io, ".", .{ .iterate = true });
            defer d.close(io);
            try (std.Io.File{ .handle = d.handle, .flags = .{ .nonblocking = false } }).sync(io);
            try env.dir.writeFile(io, .{ .sub_path = "c", .data = "" });
            const f = try open(env, "c");
            defer f.close(io);
            try testing.expect(try f.tryLock(io, .exclusive));
        }
    }.body, linux_only);
}

test "outer lock: none that excludes is taken while the test holds a shared one" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.dir.writeFile(io, .{ .sub_path = "f", .data = "" });
            const f = try open(env, "f");
            defer f.close(io);
            try testing.expect(try f.tryLock(io, .shared));
            try testing.expectError(error.LockedInTest, env.lockedByAnother("f", .exclusive, s));
        }
    }.body, linux_only);
}

test "outer lock: a shared one lets others read on Windows' filesystem" {
    var o = linux_only;
    o.personas = &.{.windows_ntfs};
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
            try env.lockedByAnother("f", .shared, s);
            const f = try open(env, "f");
            defer f.close(io);
            var buf: [1]u8 = undefined;
            try testing.expectEqual(1, try f.readPositionalAll(io, &buf, 0));
        }
    }.body, o);
}

test "outer lock: a directory cannot be locked" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "d", .default_dir);
            try testing.expectError(error.IsDir, env.lockedByAnother("d", .exclusive, s));
        }
    }.body, linux_only);
}

test "outer lock: the other program is not held back by the permissions of the test's user" {
    var o = linux_only;
    o.permissions = true;
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.dir.createDir(io, "d", .default_dir);
            try env.dir.writeFile(io, .{ .sub_path = "d/f", .data = "" });
            try env.setFileAttrs("d", .{ .mode = 0 });
            try env.lockedByAnother("d/f", .exclusive, s);
        }
    }.body, o);
}
