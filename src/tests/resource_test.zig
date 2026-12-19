//! Resource limits of the system under test (revision 189): a disk that
//! is full (`ENOSPC`), a process at its limit of open files (`EMFILE`), a
//! path through too many links (`ELOOP`); set by the test
//! (`Env.setResourceLimits`), drawn as faults (`faults.no_space_ppm`,
//! `faults.fd_quota_ppm`), or injected by a rule.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0 };
const every_persona = std.enums.values(tardis.Persona);
const page = 4096;

fn fill(env: *Env, path: []const u8, pages: usize) !void {
    var f = try env.dir.createFile(env.io, path, .{});
    defer f.close(env.io);
    const block: [page]u8 = @splat('x');
    for (0..pages) |i| try f.writePositionalAll(env.io, &block, i * page);
}

// ---------------------------------------------------------------------------
// The disk

fn diskFills(env: *Env) !void {
    const io = env.io;
    env.setResourceLimits(.{ .disk_pages = 8 });
    try fill(env, "a", 4);
    // Four pages are left: a file of six does not fit, and what it wrote
    // before the disk was full stays written.
    try testing.expectError(error.NoSpaceLeft, fill(env, "b", 6));
    try testing.expectEqual(@as(u64, 4 * page), (try env.dir.statFile(io, "b", .{})).size);
    // Nothing more fits, not even one byte in a new page.
    {
        var f = try env.dir.createFile(io, "c", .{});
        defer f.close(io);
        try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "x", 0));
    }
    // A full disk is the system's, not the simulation's: no limit of
    // `Options.limits` was reached.
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
    // Deleting gives the space back.
    try env.dir.deleteFile(io, "b");
    try fill(env, "c", 4);
    try testing.expectError(error.NoSpaceLeft, fill(env, "d", 1));
    // A larger disk, then none at all.
    env.setResourceLimits(.{ .disk_pages = 9 });
    try fill(env, "d", 1);
    try testing.expectError(error.NoSpaceLeft, fill(env, "e", 1));
    env.setResourceLimits(.{});
    try fill(env, "e", 16);
}

test "resources: a disk at its limit refuses writes with NoSpaceLeft, and has room again after a delete" {
    try tardis.check(gpa, diskFills, .{ .iterations = 12, .personas = every_persona, .faults = no_faults });
}

fn diskCountsWhatFilesHold(env: *Env) !void {
    const io = env.io;
    env.setResourceLimits(.{ .disk_pages = 4 });
    try fill(env, "a", 4);
    // Writing over what a file has takes no room, synced or not: the old
    // contents are not the file's any more.
    try fill(env, "a", 4);
    {
        var f = try env.dir.openFile(io, "a", .{ .mode = .read_write });
        defer f.close(io);
        try f.sync(io);
        try f.writePositionalAll(io, "over", 0);
        try f.writePositionalAll(io, "over", 3 * page);
        // A hole takes none either; the page after it does.
        try f.setLength(io, 2 * page);
        try f.setLength(io, 64 * page);
        try f.writePositionalAll(io, "x", 40 * page);
        try f.writePositionalAll(io, "x", 41 * page);
        try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "x", 42 * page));
    }
    // Over the limit (it was lowered): the file's own pages can still be
    // written, synced or not, and it can be cut; nothing new fits.
    env.setResourceLimits(.{ .disk_pages = 1 });
    {
        var f = try env.dir.openFile(io, "a", .{ .mode = .read_write });
        defer f.close(io);
        try f.sync(io);
        try f.writePositionalAll(io, "still", 0);
        try f.setLength(io, 41 * page + 100);
        try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "x", 2 * page));
    }
    try testing.expectError(error.NoSpaceLeft, fill(env, "n", 1));
    try env.dir.deleteFile(io, "n");
    env.setResourceLimits(.{ .disk_pages = 4 });
    // A file deleted while open keeps its pages until it is closed.
    var held = try env.dir.openFile(io, "a", .{});
    try env.dir.deleteFile(io, "a");
    try testing.expectError(error.NoSpaceLeft, fill(env, "b", 1));
    held.close(io);
    try fill(env, "b", 4);
    // A symbolic link's target takes a page.
    try testing.expectError(error.NoSpaceLeft, env.dir.symLink(io, "b", "link", .{}));
    var target: [8]u8 = undefined;
    try testing.expectError(error.FileNotFound, env.dir.readLink(io, "link", &target));
}

test "resources: the disk counts what the files hold now: an overwrite takes no room, a hole none, a deleted file its pages until closed" {
    try tardis.check(gpa, diskCountsWhatFilesHold, .{ .iterations = 12, .personas = &.{ .linux_ext4, .linux_xfs, .macos_apfs }, .faults = no_faults });
}

fn clonesShare(env: *Env) !void {
    const io = env.io;
    env.setResourceLimits(.{ .disk_pages = 5 });
    try fill(env, "a", 4);
    var src = try env.dir.openFile(io, "a", .{});
    defer src.close(io);
    var dst = try env.dir.createFile(io, "b", .{ .read = true });
    defer dst.close(io);
    // The clone takes no room: its pages are the source's.
    try tardis.cloneFile(io, src, dst);
    // Changing one page of it takes one, and there is room for one only.
    try dst.writePositionalAll(io, "1", 0);
    try testing.expectError(error.NoSpaceLeft, dst.writePositionalAll(io, "2", page));
    var buf: [1]u8 = undefined;
    _ = try src.readPositionalAll(io, &buf, 0);
    try testing.expectEqualStrings("x", &buf);
}

test "resources: a clone takes no room until its pages are changed" {
    try tardis.check(gpa, clonesShare, .{ .iterations = 6, .personas = &.{ .linux_xfs, .macos_apfs }, .faults = no_faults });
}

fn diskStaysFullAcrossACrash(env: *Env) !void {
    env.setResourceLimits(.{ .disk_pages = 2 });
    try fill(env, "kept", 2);
    {
        var f = try env.dir.openFile(env.io, "kept", .{ .mode = .read_write });
        defer f.close(env.io);
        try f.sync(env.io);
    }
    try env.crashAndReboot(.power_loss);
    // The same disk after the reboot, as full as it was.
    try testing.expectError(error.NoSpaceLeft, fill(env, "more", 1));
}

test "resources: the limits stay through a power loss" {
    try tardis.check(gpa, diskStaysFullAcrossACrash, .{ .iterations = 20, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// Files

fn filesRunOut(env: *Env) !void {
    const io = env.io;
    // The root is one; three more fit.
    env.setResourceLimits(.{ .files = 4 });
    try fill(env, "one", 0);
    try env.dir.createDir(io, "two", .default_dir);
    try env.dir.symLink(io, "one", "three", .{});
    try testing.expectError(error.NoSpaceLeft, env.dir.createFile(io, "four", .{}));
    try testing.expectError(error.NoSpaceLeft, env.dir.createDir(io, "four", .default_dir));
    try testing.expectError(error.NoSpaceLeft, env.dir.symLink(io, "one", "four", .{}));
    // What is there can still be opened, written and renamed.
    try fill(env, "one", 2);
    try env.dir.rename("one", env.dir, "uno", io);
    // A hard link is a name, not a file.
    env.dir.hardLink("uno", env.dir, "eins", io, .{}) catch |err| switch (err) {
        error.PermissionDenied, error.OperationUnsupported => {},
        else => return err,
    };
    try env.dir.deleteDir(io, "two");
    try fill(env, "four", 0);
}

test "resources: a filesystem out of inodes refuses new files, directories and links with NoSpaceLeft" {
    try tardis.check(gpa, filesRunOut, .{ .iterations = 8, .personas = every_persona, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// Open files

fn openFilesRunOut(env: *Env) !void {
    const io = env.io;
    try fill(env, "a", 1);
    try env.dir.createDir(io, "d", .default_dir);
    env.setResourceLimits(.{ .open_files = 3 });
    var one = try env.dir.openFile(io, "a", .{});
    var two = try env.dir.openDir(io, "d", .{});
    var three = try env.dir.createFile(io, "b", .{});
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "a", .{}));
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openDir(io, "d", .{}));
    // A create that is refused makes no file.
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFile(io, "c", .{}));
    try testing.expectError(error.FileNotFound, env.dir.statFile(io, "c", .{}));
    // Nor does it truncate one that is there, or leave an atomic
    // create's temporary file.
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFile(io, "a", .{}));
    try testing.expectEqual(@as(u64, page), (try env.dir.statFile(io, "a", .{})).size);
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFileAtomic(io, "d/atomic", .{}));
    {
        var it = two.iterate();
        try testing.expect(try it.next(io) == null);
    }
    // With one handle free, an atomic create in a directory it must make
    // needs two (the directory's and the file's): it makes neither.
    three.close(io);
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFileAtomic(io, "made/atomic", .{ .make_path = true }));
    try testing.expectError(error.FileNotFound, env.dir.statFile(io, "made", .{}));
    three = try env.dir.openFile(io, "b", .{});
    // Paths need no descriptor.
    _ = try env.dir.statFile(io, "a", .{});
    try env.dir.rename("a", env.dir, "a2", io);
    two.close(io);
    var four = try env.dir.openFile(io, "a2", .{});
    four.close(io);
    one.close(io);
    three.close(io);
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
}

test "resources: a process at its limit of open files gets ProcessFdQuotaExceeded until it closes one" {
    try tardis.check(gpa, openFilesRunOut, .{ .iterations = 8, .personas = every_persona, .faults = no_faults });
}

/// A cache that keeps the files it reads open. `evict` says what it does
/// when the process is at its limit: close the one used longest ago and
/// try again, or give up.
fn Cache(comptime evict: bool) type {
    return struct {
        files: [16]?Io.File = @splat(null),
        next: usize = 0,

        fn get(c: *@This(), env: *Env, name: []const u8) !Io.File {
            while (true) {
                const f = env.dir.openFile(env.io, name, .{}) catch |err| switch (err) {
                    error.ProcessFdQuotaExceeded => {
                        if (!evict) return err;
                        try c.closeOldest(env);
                        continue;
                    },
                    else => return err,
                };
                c.files[c.next % c.files.len] = f;
                c.next += 1;
                return f;
            }
        }

        fn closeOldest(c: *@This(), env: *Env) !void {
            for (0..c.files.len) |k| {
                const slot = &c.files[(c.next + k) % c.files.len];
                if (slot.*) |f| {
                    f.close(env.io);
                    slot.* = null;
                    return;
                }
            }
            return error.ProcessFdQuotaExceeded;
        }

        fn deinit(c: *@This(), env: *Env) void {
            for (&c.files) |*slot| if (slot.*) |f| f.close(env.io);
        }
    };
}

fn cacheBody(comptime evict: bool) fn (*Env) anyerror!void {
    return struct {
        fn body(env: *Env) !void {
            var name_buf: [8]u8 = undefined;
            for (0..12) |i| try fill(env, try std.fmt.bufPrint(&name_buf, "f{d}", .{i}), 0);
            // The limit is somewhere below what the cache would hold.
            env.setResourceLimits(.{ .open_files = 2 + (try env.fuzz(u8)) % 8 });
            var cache: Cache(evict) = .{};
            defer cache.deinit(env);
            for (0..12) |i| {
                const got = cache.get(env, try std.fmt.bufPrint(&name_buf, "f{d}", .{i}));
                try env.always("every file can be read, however few may be open", if (got) |_| true else |_| false);
            }
        }
    }.body;
}

test "resources: a cache that gives up at EMFILE is found, and one that closes its oldest file passes" {
    try tardis.check(gpa, cacheBody(true), .{ .iterations = 60, .faults = no_faults });
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, cacheBody(false), .{ .iterations = 60, .faults = no_faults, .report = false }));
}

// ---------------------------------------------------------------------------
// Links on the way

fn tooManyLinks(env: *Env) !void {
    const io = env.io;
    var buf: [8]u8 = undefined;
    try fill(env, "target", 1);
    // l1 -> l2 -> l3 -> target: three links on the way.
    try env.dir.symLink(io, "target", "l3", .{});
    try env.dir.symLink(io, "l3", "l2", .{});
    try env.dir.symLink(io, "l2", "l1", .{});
    _ = try env.dir.readFile(io, "l1", &buf);

    env.setResourceLimits(.{ .symlink_hops = 2 });
    try testing.expectError(error.SymLinkLoop, env.dir.readFile(io, "l1", &buf));
    try testing.expectError(error.SymLinkLoop, env.dir.statFile(io, "l1", .{}));
    _ = try env.dir.readFile(io, "l2", &buf);
    // The link itself is not followed to be read or deleted.
    var link_buf: [16]u8 = undefined;
    _ = try env.dir.readLink(io, "l1", &link_buf);

    env.setResourceLimits(.{ .symlink_hops = 3 });
    _ = try env.dir.readFile(io, "l1", &buf);

    // None at all: only paths without a link.
    env.setResourceLimits(.{ .symlink_hops = 0 });
    try testing.expectError(error.SymLinkLoop, env.dir.readFile(io, "l3", &buf));
    _ = try env.dir.readFile(io, "target", &buf);
    try env.dir.deleteFile(io, "l1");

    env.setResourceLimits(.{});
    _ = try env.dir.readFile(io, "l2", &buf);
}

test "resources: a path through more links than the limit is SymLinkLoop" {
    try tardis.check(gpa, tooManyLinks, .{ .iterations = 8, .personas = &.{ .linux_ext4, .linux_xfs, .macos_apfs }, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// Each node has its own

fn perNode(env: *Env) !void {
    env.setResourceLimits(.{ .disk_pages = 1 });
    try env.spawnOn(1, struct {
        fn there(e: *Env) !void {
            // Node 1 has no limit, and its own leaves node 0's alone.
            try fill(e, "big", 8);
            e.setResourceLimits(.{ .open_files = 0 });
            try testing.expectError(error.ProcessFdQuotaExceeded, e.dir.openFile(e.io, "big", .{}));
        }
    }.there, .{env});
    try env.advanceTimeNs(std.time.ns_per_s);
    try testing.expectError(error.NoSpaceLeft, fill(env, "big", 2));
    var f = try env.dir.openFile(env.io, "big", .{});
    f.close(env.io);
}

test "resources: limits are a node's own" {
    try tardis.check(gpa, perNode, .{ .iterations = 8, .nodes = 2, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// Drawn as faults

var saw_no_space: bool = false;
var saw_written: bool = false;
var saw_quota: bool = false;
var saw_opened: bool = false;

fn drawn(env: *Env) !void {
    const io = env.io;
    for (0..8) |_| {
        if (env.dir.createFile(io, "f", .{})) |f| {
            defer f.close(io);
            saw_opened = true;
            if (f.writePositionalAll(io, "data", 0)) |_| {
                saw_written = true;
            } else |err| switch (err) {
                error.NoSpaceLeft => saw_no_space = true,
                else => return err,
            }
        } else |err| switch (err) {
            error.ProcessFdQuotaExceeded => saw_quota = true,
            else => return err,
        }
    }
}

test "faults: no_space_ppm fails writes with NoSpaceLeft and fd_quota_ppm fails opens with ProcessFdQuotaExceeded, some runs and not others" {
    saw_no_space = false;
    saw_written = false;
    saw_quota = false;
    saw_opened = false;
    try tardis.check(gpa, drawn, .{ .iterations = 60, .faults = .{ .io_error_ppm = 0, .no_space_ppm = 300_000, .fd_quota_ppm = 300_000 } });
    try testing.expect(saw_no_space and saw_written and saw_quota and saw_opened);

    // Every time, with the class in every run.
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFile(env.io, "f", .{}));
            try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openDir(env.io, ".", .{}));
        }
    }.body, .{ .iterations = 4, .swarm = false, .faults = .{ .fd_quota_ppm = 1_000_000 } });
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            var f = try env.dir.createFile(env.io, "f", .{});
            defer f.close(env.io);
            try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(env.io, "data", 0));
            // Nothing was written.
            try testing.expectEqual(@as(u64, 0), (try f.stat(env.io)).size);
        }
    }.body, .{ .iterations = 4, .swarm = false, .faults = .{ .io_error_ppm = 0, .no_space_ppm = 1_000_000 } });
}

// ---------------------------------------------------------------------------
// By rule

fn byRule(env: *Env) !void {
    const io = env.io;
    try fill(env, "a", 1);
    try env.dir.symLink(io, "a", "link", .{});
    var buf: [8]u8 = undefined;

    env.calls().fail(.open, .{ .path = "a" }, error.ProcessFdQuotaExceeded, .{ .times = 1 });
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "a", .{}));
    env.calls().fail(.open, .{ .path = "link" }, error.SymLinkLoop, .{ .times = 1 });
    try testing.expectError(error.SymLinkLoop, env.dir.openFile(io, "link", .{}));
    env.calls().fail(.open_dir, .{}, error.SystemFdQuotaExceeded, .{ .times = 1 });
    try testing.expectError(error.SystemFdQuotaExceeded, env.dir.openDir(io, ".", .{}));
    env.calls().fail(.mkdir, .{ .path = "d" }, error.NoSpaceLeft, .{ .times = 1 });
    try testing.expectError(error.NoSpaceLeft, env.dir.createDir(io, "d", .default_dir));
    env.calls().fail(.create, .{ .path = "new" }, error.NoSpaceLeft, .{ .times = 1 });
    try testing.expectError(error.NoSpaceLeft, env.dir.createFile(io, "new", .{}));
    env.calls().fail(.write, .{ .path = "a" }, error.NoSpaceLeft, .{ .skip = 1, .times = 1 });
    var f = try env.dir.openFile(io, "a", .{ .mode = .read_write });
    defer f.close(io);
    try f.writePositionalAll(io, "1", 0);
    try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "2", 0));
    try f.writePositionalAll(io, "3", 0);
    // Each failed once: all go through now.
    _ = try env.dir.readFile(io, "link", &buf);
    try env.dir.createDir(io, "d", .default_dir);
}

test "rules: ENOSPC, EMFILE, ENFILE and ELOOP injected at one operation of one path" {
    try tardis.check(gpa, byRule, .{ .iterations = 6, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}
