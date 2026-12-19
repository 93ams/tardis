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
var saw_no_room_to_create: bool = false;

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
            error.NoSpaceLeft => saw_no_room_to_create = true,
            else => return err,
        }
    }
}

test "faults: no_space_ppm fails writes with NoSpaceLeft and fd_quota_ppm fails opens with ProcessFdQuotaExceeded, some runs and not others" {
    saw_no_space = false;
    saw_written = false;
    saw_quota = false;
    saw_opened = false;
    saw_no_room_to_create = false;
    try tardis.check(gpa, drawn, .{ .iterations = 60, .faults = .{ .io_error_ppm = 0, .no_space_ppm = 300_000, .fd_quota_ppm = 300_000 } });
    try testing.expect(saw_no_space and saw_written and saw_quota and saw_opened and saw_no_room_to_create);

    // Every time, with the class in every run.
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createFile(env.io, "f", .{}));
            try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openDir(env.io, ".", .{}));
            // The directories are made, and the open of the last refused.
            try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.createDirPathOpen(env.io, "made/here", .{}));
            try testing.expectEqual(Io.File.Kind.directory, (try env.dir.statFile(env.io, "made/here", .{})).kind);
        }
    }.body, .{ .iterations = 4, .swarm = false, .faults = .{ .fd_quota_ppm = 1_000_000 } });
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.seedFile("f", "");
            try env.seedFile("d/kept", "");
            var f = try env.dir.openFile(io, "f", .{ .mode = .read_write });
            defer f.close(io);
            try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "data", 0));
            // Nothing was written.
            try testing.expectEqual(@as(u64, 0), (try f.stat(io)).size);
            // Nor is a name made: a file, a directory, a link.
            try testing.expectError(error.NoSpaceLeft, env.dir.createFile(io, "g", .{}));
            try testing.expectError(error.NoSpaceLeft, env.dir.createFileAtomic(io, "h", .{}));
            try testing.expectError(error.NoSpaceLeft, env.dir.createDir(io, "e", .default_dir));
            try testing.expectError(error.NoSpaceLeft, env.dir.createDirPath(io, "e/e"));
            try testing.expectError(error.NoSpaceLeft, env.dir.createDirPathOpen(io, "e/e", .{}));
            try testing.expectError(error.NoSpaceLeft, env.dir.symLink(io, "f", "l", .{}));
            try testing.expectError(error.NoSpaceLeft, env.dir.hardLink("f", env.dir, "f2", io, .{}));
            // Nothing was made, an atomic create's temporary file
            // neither: the root holds what was seeded.
            {
                var root = try env.dir.openDir(io, ".", .{ .iterate = true });
                defer root.close(io);
                var it = root.iterate();
                var names: usize = 0;
                while (try it.next(io)) |entry| {
                    names += 1;
                    try testing.expect(std.mem.eql(u8, entry.name, "f") or std.mem.eql(u8, entry.name, "d"));
                }
                try testing.expectEqual(@as(usize, 2), names);
            }
            // A name that is there takes no room: the create that opens
            // it, the `mkdir -p` that finds it.
            var again = try env.dir.createFile(io, "f", .{ .truncate = false });
            again.close(io);
            try env.dir.createDirPath(io, "d");
            // A rename to a name that is not there needs room for the
            // name, and leaves the file where it was (revision 191); one
            // over a name that is there needs none, and a source that is
            // not there is that, not a full disk.
            try testing.expectError(error.NoSpaceLeft, env.dir.rename("f", env.dir, "d/f", io));
            try testing.expectError(error.NoSpaceLeft, env.dir.renamePreserve("f", env.dir, "d/f", io));
            try testing.expectError(error.FileNotFound, env.dir.statFile(io, "d/f", .{}));
            try testing.expectError(error.FileNotFound, env.dir.rename("none", env.dir, "d/none", io));
            try env.dir.rename("f", env.dir, "d/kept", io);
            // Nor does opening, reading or deleting.
            var buf: [4]u8 = undefined;
            try testing.expectEqual(@as(usize, 0), (try env.dir.readFile(io, "d/kept", &buf)).len);
            try env.dir.deleteFile(io, "d/kept");
            var d = try env.dir.openDir(io, "d", .{});
            d.close(io);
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

// ---------------------------------------------------------------------------
// Sockets and pipes are descriptors too (revision 190)

const IpAddress = Io.net.IpAddress;

fn at(bytes: [4]u8, port: u16) IpAddress {
    return .{ .ip4 = .{ .bytes = bytes, .port = port } };
}

fn socketsCount(env: *Env) !void {
    const io = env.io;
    const here = at(.{ 127, 0, 0, 1 }, 7000);
    try fill(env, "f", 1);
    env.setResourceLimits(.{ .open_files = 4 });
    var server = try at(.{ 0, 0, 0, 0 }, 7000).listen(io, .{});
    defer server.deinit(io);
    var f = try env.dir.openFile(io, "f", .{});
    const client = try here.connect(io, .{ .mode = .stream });
    const served = try server.accept(io);
    // A listener, a file and both ends of a connection: four. Nothing
    // more of any kind.
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "f", .{}));
    try testing.expectError(error.ProcessFdQuotaExceeded, here.connect(io, .{ .mode = .stream }));
    try testing.expectError(error.ProcessFdQuotaExceeded, at(.{ 0, 0, 0, 0 }, 7001).listen(io, .{}));
    try testing.expectError(error.ProcessFdQuotaExceeded, at(.{ 0, 0, 0, 0 }, 7002).bind(io, .{ .mode = .dgram }));
    try testing.expectError(error.ProcessFdQuotaExceeded, server.accept(io));
    // A refused listen took no port.
    served.close(io);
    const again = try at(.{ 0, 0, 0, 0 }, 7001).listen(io, .{});
    again.socket.close(io);
    // A connection that waits to be accepted is nobody's descriptor: the
    // second client's is the fourth, the accept is refused, and the
    // connection is still there once a file is closed.
    const second = try here.connect(io, .{ .mode = .stream });
    try testing.expectError(error.ProcessFdQuotaExceeded, server.accept(io));
    f.close(io);
    const served_second = try server.accept(io);
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "f", .{}));
    served_second.close(io);
    second.close(io);
    client.close(io);
    // A datagram socket counts as well.
    const udp = try at(.{ 0, 0, 0, 0 }, 7002).bind(io, .{ .mode = .dgram });
    f = try env.dir.openFile(io, "f", .{});
    var g = try env.dir.openFile(io, "f", .{});
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "f", .{}));
    udp.close(io);
    var h = try env.dir.openFile(io, "f", .{});
    h.close(io);
    g.close(io);
    f.close(io);
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
}

test "resources: sockets count against the limit of open files, and a refused accept leaves the connection queued" {
    try tardis.check(gpa, socketsCount, .{ .iterations = 12, .faults = no_faults });
}

fn acceptOne(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    stream.close(io);
}

fn acceptInto(io: Io, server: *Io.net.Server, out: *?anyerror) void {
    out.* = if (acceptOne(io, server)) |_| null else |err| err;
}

/// A task waits in `accept` below the limit; the node reaches the limit
/// while it waits. The connection that then arrives is not accepted
/// past the limit, and is still queued when there is room.
fn acceptWhileOthersOpen(env: *Env) !void {
    const io = env.io;
    const here = at(.{ 127, 0, 0, 1 }, 7000);
    try fill(env, "f", 1);
    env.setResourceLimits(.{ .open_files = 3 });
    var server = try at(.{ 0, 0, 0, 0 }, 7000).listen(io, .{});
    defer server.deinit(io);
    var got: ?anyerror = null;
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, acceptInto, .{ io, &server, &got });
    var f = try env.dir.openFile(io, "f", .{});
    const client = try here.connect(io, .{ .mode = .stream });
    // The listener, the file and the client's end: three.
    try group.await(io);
    try testing.expectEqual(@as(?anyerror, error.ProcessFdQuotaExceeded), got);
    f.close(io);
    try acceptOne(io, &server);
    client.close(io);
}

test "resources: an accept that waited is refused when the node reached its limit meanwhile, and the connection stays queued" {
    try tardis.check(gpa, acceptWhileOthersOpen, .{ .iterations = 40, .faults = no_faults });
}

/// Reads its input to the end.
fn drain(p: *tardis.Process) anyerror!u8 {
    var rbuf: [16]u8 = undefined;
    var r = p.stdin.readerStreaming(p.io, &rbuf);
    _ = try r.interface.discardRemaining();
    return 0;
}

fn pipesCount(env: *Env) !void {
    const io = env.io;
    try env.registerProgram("drain", drain);
    try fill(env, "f", 1);
    // Two pipes are four ends, the child's on this node too.
    env.setResourceLimits(.{ .open_files = 3 });
    try testing.expectError(error.ProcessFdQuotaExceeded, std.process.spawn(io, .{ .argv = &.{"drain"}, .stdin = .pipe, .stdout = .pipe }));
    env.setResourceLimits(.{ .open_files = 4 });
    var child = try std.process.spawn(io, .{ .argv = &.{"drain"}, .stdin = .pipe, .stdout = .pipe });
    defer child.kill(io);
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "f", .{}));
    // The child ends at the end of its input and takes its ends with it.
    child.stdin.?.close(io);
    child.stdin = null;
    _ = try child.wait(io);
    if (child.stdout) |out| {
        out.close(io);
        child.stdout = null;
    }
    // All four are gone: at a limit of one, one file opens.
    env.setResourceLimits(.{ .open_files = 1 });
    var f = try env.dir.openFile(io, "f", .{});
    try testing.expectError(error.ProcessFdQuotaExceeded, env.dir.openFile(io, "f", .{}));
    f.close(io);
}

test "resources: the ends of a child's pipes count against the limit of open files" {
    try tardis.check(gpa, pipesCount, .{ .iterations = 12, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// A device with a size of its own (revision 190)

fn deviceSize(env: *Env) !void {
    const io = env.io;
    try env.mountDevice("mnt/small", .{ .disk_pages = 2 });
    try env.mountDevice("mnt/plain", .{});
    env.setResourceLimits(.{ .disk_pages = 6 });
    // The small device fills by itself.
    try fill(env, "mnt/small/a", 2);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/small/b", 1));
    try testing.expectError(error.NoSpaceLeft, env.dir.symLink(io, "a", "mnt/small/l", .{}));
    // Its pages are not the node's: the root and a device with no size
    // share the node's six.
    try fill(env, "r", 4);
    try fill(env, "mnt/plain/p", 2);
    try testing.expectError(error.NoSpaceLeft, fill(env, "r2", 1));
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/plain/q", 1));
    // A delete makes room on the device it is on, and on no other.
    try env.dir.deleteFile(io, "mnt/small/a");
    try fill(env, "mnt/small/b", 2);
    try testing.expectError(error.NoSpaceLeft, fill(env, "r2", 1));
    try env.dir.deleteFile(io, "mnt/plain/p");
    try fill(env, "r2", 2);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/small/c", 1));
    // Writing over a file's own pages takes no room on a full device.
    {
        var f = try env.dir.openFile(io, "mnt/small/b", .{ .mode = .read_write });
        defer f.close(io);
        const block: [page]u8 = @splat('y');
        for (0..2) |i| try f.writePositionalAll(io, &block, i * page);
        try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, &block, 2 * page));
    }
    // With no limit on the node the device keeps its own, through a
    // power loss too.
    env.setResourceLimits(.{});
    try fill(env, "r3", 8);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/small/c", 1));
    try env.crashAndReboot(.power_loss);
    // Whatever of the device's files the power loss left, it holds two
    // pages and no more.
    fill(env, "mnt/small/z", 2) catch |err| try testing.expectEqual(error.NoSpaceLeft, err);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/small/y", 1));
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
}

test "resources: a mounted device with a size fills by itself, apart from the node's disk" {
    try tardis.check(gpa, deviceSize, .{ .iterations = 12, .faults = no_faults });
}

fn deviceFiles(env: *Env) !void {
    const io = env.io;
    try env.mountDevice("mnt/few", .{ .files = 2 });
    try env.mountDevice("mnt/plain", .{});
    // The root, `mnt` and the plain device's root are three of the
    // node's five; the root of a device that counts its own is counted
    // nowhere.
    env.setResourceLimits(.{ .files = 5 });
    // The device holds two, of any kind, its root not among them.
    try fill(env, "mnt/few/a", 1);
    try env.dir.createDir(io, "mnt/few/d", .default_dir);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/few/b", 1));
    try testing.expectError(error.NoSpaceLeft, env.dir.createDir(io, "mnt/few/d/e", .default_dir));
    try testing.expectError(error.NoSpaceLeft, env.dir.symLink(io, "a", "mnt/few/l", .{}));
    // A hard link is a name, not a file.
    try env.dir.hardLink("mnt/few/a", env.dir, "mnt/few/a2", io, .{});
    // They are not the node's: it has room for two, on the root or on a
    // device with no number of its own.
    try fill(env, "r", 1);
    try fill(env, "mnt/plain/p", 1);
    try testing.expectError(error.NoSpaceLeft, fill(env, "r2", 1));
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/plain/q", 1));
    // A delete makes room where the file was, and nowhere else.
    try env.dir.deleteDir(io, "mnt/few/d");
    try testing.expectError(error.NoSpaceLeft, fill(env, "r2", 1));
    try fill(env, "mnt/few/b", 1);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/few/c", 1));
    // With no limit on the node the device keeps its own.
    env.setResourceLimits(.{});
    try fill(env, "r2", 1);
    try testing.expectError(error.NoSpaceLeft, fill(env, "mnt/few/c", 1));
    try testing.expectEqual(@as(u32, 0), env.sim.limits_hit);
}

test "resources: a mounted device with a number of files of its own runs out by itself" {
    try tardis.check(gpa, deviceFiles, .{ .iterations = 12, .faults = no_faults });
}
