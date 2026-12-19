//! Devices, clones and the errors only hard links have (revision 187):
//! `EXDEV` between two mounted devices, `EOPNOTSUPP` where a filesystem
//! has no reflinks or no hard links, and both as injected faults.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0 };
const every_persona = std.enums.values(tardis.Persona);

fn put(env: *Env, path: []const u8, data: []const u8, sync: bool) !void {
    var f = try env.dir.createFile(env.io, path, .{});
    defer f.close(env.io);
    try f.writePositionalAll(env.io, data, 0);
    if (sync) try f.sync(env.io);
}

/// `text`, `times` over.
fn repeated(comptime text: []const u8, comptime times: usize) [text.len * times]u8 {
    @setEvalBranchQuota(100_000);
    var out: [text.len * times]u8 = undefined;
    for (0..times) |i| @memcpy(out[i * text.len ..][0..text.len], text);
    return out;
}

fn expectFile(env: *Env, path: []const u8, want: []const u8) !void {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(want, try env.dir.readFile(env.io, path, &buf));
}

// ---------------------------------------------------------------------------
// Two devices

fn boundary(env: *Env) !void {
    const io = env.io;
    try env.mountDevice("mnt/usb", .{});
    try put(env, "local.txt", "local", false);
    try put(env, "mnt/usb/remote.txt", "remote", false);
    try env.dir.createDir(io, "work", .default_dir);
    try env.dir.createDir(io, "mnt/usb/inbox", .default_dir);

    // Within a device everything works as before, on either side.
    try env.dir.rename("local.txt", env.dir, "work/local.txt", io);
    try env.dir.rename("mnt/usb/remote.txt", env.dir, "mnt/usb/inbox/remote.txt", io);
    try env.dir.hardLink("mnt/usb/inbox/remote.txt", env.dir, "mnt/usb/again.txt", io, .{});

    // Across the boundary, in both directions: rename, a directory's
    // rename, a hard link by path and one by handle.
    try testing.expectError(error.CrossDevice, env.dir.rename("work/local.txt", env.dir, "mnt/usb/local.txt", io));
    try testing.expectError(error.CrossDevice, env.dir.rename("mnt/usb/inbox/remote.txt", env.dir, "remote.txt", io));
    try testing.expectError(error.CrossDevice, env.dir.rename("work", env.dir, "mnt/usb/work", io));
    try testing.expectError(error.CrossDevice, env.dir.hardLink("work/local.txt", env.dir, "mnt/usb/link.txt", io, .{}));
    {
        var f = try env.dir.openFile(io, "mnt/usb/again.txt", .{});
        defer f.close(io);
        try testing.expectError(error.CrossDevice, f.hardLink(io, env.dir, "work/link.txt", .{}));
    }
    // Linux compares the mounts before it looks the source up, and after
    // it finds a link's new name taken.
    try testing.expectError(error.CrossDevice, env.dir.rename("work/nothing", env.dir, "mnt/usb/nothing", io));
    try testing.expectError(error.PathAlreadyExists, env.dir.hardLink("work/local.txt", env.dir, "mnt/usb/again.txt", io, .{}));
    // Nothing moved.
    try expectFile(env, "work/local.txt", "local");
    try expectFile(env, "mnt/usb/inbox/remote.txt", "remote");
    try testing.expectError(error.FileNotFound, env.dir.access(io, "mnt/usb/local.txt", .{}));

    // The mount point is busy: not renamed, not replaced, not deleted.
    // Onto itself is nothing to do, and the kinds are compared first.
    try env.dir.createDir(io, "mnt/other", .default_dir);
    try testing.expectError(error.FileBusy, env.dir.rename("mnt/usb", env.dir, "mnt/stick", io));
    try testing.expectError(error.FileBusy, env.dir.rename("mnt/other", env.dir, "mnt/usb", io));
    try testing.expectError(error.FileBusy, env.dir.rename("mnt/usb", env.dir, "mnt/other", io));
    try env.dir.rename("mnt/usb", env.dir, "mnt/usb", io);
    try put(env, "mnt/plain", "p", false);
    try testing.expectError(error.IsDir, env.dir.rename("mnt/plain", env.dir, "mnt/usb", io));
    if (env.persona != .windows_ntfs) try testing.expectError(error.NotDir, env.dir.rename("mnt/usb", env.dir, "mnt/plain", io));
    try env.dir.deleteFile(io, "mnt/plain");
    try env.dir.deleteFile(io, "mnt/usb/inbox/remote.txt");
    try env.dir.deleteDir(io, "mnt/usb/inbox");
    try env.dir.deleteFile(io, "mnt/usb/again.txt");
    try testing.expectError(error.FileBusy, env.dir.deleteDir(io, "mnt/usb"));

    // A copy is what crosses, and what a program falls back to.
    try env.dir.copyFile("work/local.txt", env.dir, "mnt/usb/local.txt", io, .{});
    try expectFile(env, "mnt/usb/local.txt", "local");

    // A symbolic link crosses too: it is a name, not the file.
    env.dir.symLink(io, "../../work/local.txt", "mnt/usb/pointer", .{}) catch |err| switch (err) {
        error.AccessDenied => return, // a persona without the privilege
        else => |e| return e,
    };
    try expectFile(env, "mnt/usb/pointer", "local");
}

test "devices: rename and hard link across a mount are CrossDevice, on every persona" {
    try tardis.check(gpa, boundary, .{ .iterations = 12, .personas = every_persona, .faults = no_faults });
}

fn survives(env: *Env) !void {
    const io = env.io;
    // Mounted first, then a power loss with nothing else synced.
    try env.mountDevice("data/scratch", .{});
    try put(env, "data/scratch/tmp", "x", false);
    try env.crashAndReboot(.power_loss);
    // The mount point and the boundary are still there.
    try put(env, "data/scratch/tmp", "y", false);
    try put(env, "final", "", false);
    try testing.expectError(error.CrossDevice, env.dir.rename("data/scratch/tmp", env.dir, "final", io));
    try env.crashAndReboot(.process_crash);
    try testing.expectError(error.CrossDevice, env.dir.rename("data/scratch/tmp", env.dir, "final", io));
}

test "devices: a mount survives a power loss and a process crash" {
    try tardis.check(gpa, survives, .{ .iterations = 40, .personas = every_persona, .faults = no_faults });
}

fn mountRules(env: *Env) !void {
    try env.dir.createDir(env.io, "full", .default_dir);
    try put(env, "full/file", "x", false);
    try testing.expectError(error.DirNotEmpty, env.mountDevice("full", .{}));
    try testing.expectError(error.NotDir, env.mountDevice("full/file", .{}));
    try env.mountDevice("a", .{});
    try testing.expectError(error.FileBusy, env.mountDevice("a", .{}));
    // A device mounted inside another is a third device.
    try env.mountDevice("a/b", .{});
    try put(env, "a/one", "1", false);
    try put(env, "a/b/two", "2", false);
    try testing.expectError(error.CrossDevice, env.dir.rename("a/one", env.dir, "a/b/one", env.io));
    try testing.expectError(error.CrossDevice, env.dir.rename("a/b/two", env.dir, "two", env.io));
    try env.mountDevice("c", .{});
    try testing.expectError(error.SystemResources, env.mountDevice("d", .{}));
}

test "devices: what can be mounted, and how many" {
    try tardis.check(gpa, mountRules, .{ .iterations = 4, .faults = no_faults });
}

/// Moves a file into place the way programs do: rename, and where that
/// is refused because the two are on different devices, copy and delete.
/// The bug (`careless`): any rename error is taken for "already there".
fn moveInto(io: Io, dir: Io.Dir, from: []const u8, to: []const u8, careless: bool) !void {
    dir.rename(from, dir, to, io) catch |err| switch (err) {
        error.CrossDevice => {
            if (careless) return;
            try dir.copyFile(from, dir, to, io, .{});
            try dir.deleteFile(io, from);
        },
        else => |e| return e,
    };
}

fn publish(env: *Env, careless: bool) !void {
    try env.mountDevice("tmp", .{});
    try put(env, "tmp/upload.part", "payload", true);
    try moveInto(env.io, env.dir, "tmp/upload.part", "upload", careless);
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "upload", &buf) catch "";
    try env.always("the upload is in place", std.mem.eql(u8, got, "payload"));
}

test "devices: a move that ignores EXDEV loses the file, and one that copies does not" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return publish(env, false);
        }
    }.run, .{ .iterations = 8, .faults = no_faults });
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return publish(env, true);
        }
    }.run, .{ .iterations = 8, .faults = no_faults, .report = false }));
}

// ---------------------------------------------------------------------------
// Clones

fn openPair(env: *Env, src: []const u8, dst: []const u8) ![2]Io.File {
    const a = try env.dir.openFile(env.io, src, .{});
    errdefer a.close(env.io);
    const b = try env.dir.createFile(env.io, dst, .{ .read = true });
    return .{ a, b };
}

fn clones(env: *Env) !void {
    const io = env.io;
    const big: []const u8 = &repeated("0123456789abcdef", 600); // more than two pages
    try put(env, "src", big, true);
    const pair = try openPair(env, "src", "dst");
    defer for (pair) |f| f.close(io);

    if (!env.persona.reflinks()) {
        try testing.expectError(error.OperationUnsupported, tardis.cloneFile(io, pair[0], pair[1]));
        try testing.expectEqual(@as(u64, 0), try pair[1].length(io));
        return;
    }
    try tardis.cloneFile(io, pair[0], pair[1]);
    try testing.expectEqual(@as(u64, big.len), try pair[1].length(io));
    const got = try env.allocator.alloc(u8, big.len);
    defer env.allocator.free(got);
    try testing.expectEqual(big.len, try pair[1].readPositionalAll(io, got, 0));
    try testing.expectEqualStrings(big, got);

    // The two share blocks until one is written: a write to the clone
    // does not reach the source, nor one to the source the clone.
    try pair[1].writePositionalAll(io, "CLONE", 4096);
    {
        var w = try env.dir.openFile(io, "src", .{ .mode = .write_only });
        defer w.close(io);
        try w.writePositionalAll(io, "SOURCE", 0);
    }
    var head: [6]u8 = undefined;
    _ = try pair[1].readPositionalAll(io, &head, 0);
    try testing.expectEqualStrings("012345", &head);
    _ = try pair[0].readPositionalAll(io, head[0..5], 4096);
    try testing.expectEqualStrings(big[4096..][0..5], head[0..5]);
    _ = try pair[0].readPositionalAll(io, &head, 0);
    try testing.expectEqualStrings("SOURCE", &head);

    // A clone never makes the destination shorter, as FICLONE does not:
    // the source's blocks replace the destination's first ones, and what
    // it held past them stays. (Truncate first for an exact copy.)
    try put(env, "short", "tiny", false);
    var s = try env.dir.openFile(io, "short", .{});
    defer s.close(io);
    try tardis.cloneFile(io, s, pair[1]);
    try testing.expectEqual(@as(u64, big.len), try pair[1].length(io));
    var first: [4096]u8 = undefined;
    _ = try pair[1].readPositionalAll(io, &first, 0);
    try testing.expectEqualStrings("tiny", first[0..4]);
    for (first[4..]) |byte| try testing.expectEqual(@as(u8, 0), byte);
    _ = try pair[1].readPositionalAll(io, head[0..5], 4096);
    try testing.expectEqualStrings("CLONE", head[0..5]);
    try pair[1].setLength(io, 0);
    try tardis.cloneFile(io, s, pair[1]);
    try expectFile(env, "dst", "tiny");

    // An empty source changes nothing.
    try put(env, "empty", "", false);
    var e = try env.dir.openFile(io, "empty", .{});
    defer e.close(io);
    try tardis.cloneFile(io, e, pair[1]);
    try expectFile(env, "dst", "tiny");

    // A file is not cloned onto itself.
    var both = try env.dir.openFile(io, "short", .{ .mode = .read_write });
    defer both.close(io);
    try testing.expectError(error.OperationUnsupported, tardis.cloneFile(io, both, both));
    try expectFile(env, "short", "tiny");
}

test "clone: contents and length are the source's, and the two then diverge; refused where there are no reflinks" {
    try tardis.check(gpa, clones, .{ .iterations = 6, .personas = every_persona, .faults = no_faults });
}

fn cloneModes(env: *Env) !void {
    const io = env.io;
    try env.mountDevice("other", .{});
    try put(env, "src", "contents", false);
    try put(env, "other/far", "far", false);
    var r = try env.dir.openFile(io, "src", .{});
    defer r.close(io);
    var w = try env.dir.createFile(io, "dst", .{});
    defer w.close(io);
    var far = try env.dir.openFile(io, "other/far", .{ .mode = .read_write });
    defer far.close(io);

    // Linux: the two mounts first, then the access modes, then whether
    // the filesystem can clone at all (`vfs_clone_file_range`).
    try testing.expectError(error.NotOpenForWriting, tardis.cloneFile(io, r, r));
    try testing.expectError(error.NotOpenForReading, tardis.cloneFile(io, w, w));
    try testing.expectError(error.CrossDevice, tardis.cloneFile(io, w, far));
    try testing.expectError(error.CrossDevice, tardis.cloneFile(io, r, far));
    try testing.expectError(error.CrossDevice, tardis.cloneFile(io, far, w));
    try expectFile(env, "other/far", "far");
}

test "clone: access modes, then CrossDevice, on every persona" {
    try tardis.check(gpa, cloneModes, .{ .iterations = 4, .personas = every_persona, .faults = no_faults });
}

fn deviceSaysOtherwise(env: *Env) !void {
    const io = env.io;
    // A device with reflinks where the persona has none, and one without
    // where it has; and a device with no hard links.
    try env.mountDevice("cow", .{ .reflinks = true });
    try env.mountDevice("plain", .{ .reflinks = false, .hard_links = false });
    for ([_][]const u8{ "cow", "plain" }) |dev| {
        var buf: [2][32]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf[0], "{s}/src", .{dev});
        const dst = try std.fmt.bufPrint(&buf[1], "{s}/dst", .{dev});
        try put(env, src, dev, false);
        const pair = try openPair(env, src, dst);
        defer for (pair) |f| f.close(io);
        if (std.mem.eql(u8, dev, "cow")) {
            try tardis.cloneFile(io, pair[0], pair[1]);
            try expectFile(env, dst, dev);
        } else {
            try testing.expectError(error.OperationUnsupported, tardis.cloneFile(io, pair[0], pair[1]));
        }
    }
    try env.dir.hardLink("cow/src", env.dir, "cow/link", io, .{});
    // A filesystem with no hard links answers `EPERM`, as FAT and exFAT
    // do on Linux (`error.OperationUnsupported` is a rule's to inject).
    try testing.expectError(error.PermissionDenied, env.dir.hardLink("plain/src", env.dir, "plain/link", io, .{}));
    // What a link is refused for comes in Linux's order: the name taken,
    // then a directory, then the device's lack of links.
    try testing.expectError(error.PathAlreadyExists, env.dir.hardLink("plain/src", env.dir, "plain/dst", io, .{}));
    try env.dir.createDir(io, "plain/dir", .default_dir);
    if (env.persona != .macos_apfs) try testing.expectError(error.PermissionDenied, env.dir.hardLink("plain/dir", env.dir, "plain/dir2", io, .{}));
}

test "devices: a device has its own answer on reflinks and hard links" {
    try tardis.check(gpa, deviceSaysOtherwise, .{ .iterations = 4, .personas = every_persona, .faults = no_faults });
}

/// A clone is as durable as a write: all of it once the destination is
/// synced, and before that whatever a power loss leaves.
fn cloneDurability(env: *Env, comptime synced: bool) !void {
    const io = env.io;
    const data: []const u8 = &repeated("A", 5000);
    try put(env, "src", data, true);
    try put(env, "dst", "old contents, synced", true);
    {
        var d = try env.dir.openFile(io, ".", .{});
        defer d.close(io);
        try d.sync(io);
    }
    {
        const a = try env.dir.openFile(io, "src", .{});
        defer a.close(io);
        const b = try env.dir.openFile(io, "dst", .{ .mode = .write_only });
        defer b.close(io);
        try tardis.cloneFile(io, a, b);
        if (synced) try b.sync(io);
    }
    try env.crashAndReboot(.power_loss);
    const got = try env.dir.readFileAlloc(io, "dst", env.allocator, .limited(8192));
    defer env.allocator.free(got);
    const whole = std.mem.eql(u8, got, data);
    if (synced) {
        try env.always("a synced clone is whole after a power loss", whole);
    } else {
        env.sometimes("an unsynced clone was lost", std.mem.eql(u8, got, "old contents, synced"));
        env.sometimes("an unsynced clone survived", whole);
    }
    // The source is untouched either way.
    const src = try env.dir.readFileAlloc(io, "src", env.allocator, .limited(8192));
    defer env.allocator.free(src);
    try env.always("the source is as it was", std.mem.eql(u8, src, data));
}

test "clone: durable once synced; before that a power loss may undo it" {
    const o: tardis.Options = .{ .iterations = 300, .personas = &.{ .linux_xfs, .macos_apfs }, .faults = no_faults };
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return cloneDurability(env, true);
        }
    }.run, o);
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return cloneDurability(env, false);
        }
    }.run, o);
}

fn sharedSpace(env: *Env) !void {
    const io = env.io;
    const whole: []const u8 = &repeated("p", 4096 * 8);
    try put(env, "src", whole, true);
    const before = env.sim.vfs.livePageCount();
    var i: u32 = 0;
    while (i < 6) : (i += 1) {
        var name: [8]u8 = undefined;
        const pair = try openPair(env, "src", try std.fmt.bufPrint(&name, "c{d}", .{i}));
        defer for (pair) |f| f.close(io);
        try tardis.cloneFile(io, pair[0], pair[1]);
    }
    try env.always("six clones took no page", env.sim.vfs.livePageCount() == before);
    try env.sim.vfs.checkPageConservation();
    // Writing one page of one clone takes one page.
    {
        var f = try env.dir.openFile(io, "c3", .{ .mode = .write_only });
        defer f.close(io);
        try f.writePositionalAll(io, "x", 4096 * 2);
    }
    try env.always("a write to a clone copies the one page", env.sim.vfs.livePageCount() == before + 1);
    try env.dir.deleteFile(io, "src");
    const got = try env.dir.readFileAlloc(io, "c0", env.allocator, .limited(1 << 16));
    defer env.allocator.free(got);
    try testing.expectEqualStrings(whole, got);
    try env.sim.vfs.checkPageConservation();
}

test "clone: clones share their pages, and the page pool stays consistent" {
    try tardis.check(gpa, sharedSpace, .{ .iterations = 4, .personas = &.{.linux_xfs}, .faults = no_faults });
}

// ---------------------------------------------------------------------------
// Injected faults: rules on hard links and clones

/// Deduplicates `b` against `a`: a hard link where the filesystem takes
/// one, then a clone, then a copy. The bug (`careless`): a refused link
/// leaves `b` deleted.
fn dedupe(io: Io, dir: Io.Dir, a: []const u8, b: []const u8, careless: bool) !enum { linked, cloned, copied } {
    try dir.deleteFile(io, b);
    if (dir.hardLink(a, dir, b, io, .{})) |_| {
        return .linked;
    } else |err| switch (err) {
        error.CrossDevice, error.OperationUnsupported, error.LinkQuotaExceeded => if (careless) return .linked,
        else => |e| return e,
    }
    const src = try dir.openFile(io, a, .{});
    defer src.close(io);
    {
        const dst = try dir.createFile(io, b, .{});
        defer dst.close(io);
        if (tardis.cloneFile(io, src, dst)) |_| {
            return .cloned;
        } else |err| switch (err) {
            error.CrossDevice, error.OperationUnsupported => {},
            else => |e| return e,
        }
    }
    try dir.copyFile(a, dir, b, io, .{});
    return .copied;
}

fn dedupeBody(env: *Env, comptime fail_link: ?anyerror, comptime fail_clone: bool, careless: bool) !void {
    try put(env, "a", "same bytes", false);
    try put(env, "b", "same bytes", false);
    if (fail_link) |e| env.calls().fail(.hard_link, .{ .path = "b" }, e, .{});
    if (fail_clone) env.calls().fail(.clone, .{ .path = "b" }, error.OperationUnsupported, .{});
    const how = try dedupe(env.io, env.dir, "a", "b", careless);
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "b", &buf) catch "";
    try env.always("b still has its contents", std.mem.eql(u8, got, "same bytes"));
    const want: @TypeOf(how) = if (fail_link == null) .linked else if (fail_clone or !env.persona.reflinks()) .copied else .cloned;
    try env.always("the fallback taken is the first that works", how == want);
}

test "rules: a hard link fails with CrossDevice or OperationUnsupported, a clone with either, and the fallbacks run" {
    const o: tardis.Options = .{ .iterations = 6, .personas = &.{ .linux_ext4, .linux_xfs }, .faults = no_faults };
    const cases = .{
        .{ null, false },
        .{ error.CrossDevice, false },
        .{ error.OperationUnsupported, false },
        .{ error.LinkQuotaExceeded, true },
        .{ error.CrossDevice, true },
    };
    inline for (cases) |c| {
        try tardis.check(gpa, struct {
            fn run(env: *Env) !void {
                return dedupeBody(env, c[0], c[1], false);
            }
        }.run, o);
    }
    var quiet = o;
    quiet.report = false;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return dedupeBody(env, error.CrossDevice, false, true);
        }
    }.run, quiet));
}

test "rules: .hard_link leaves symbolic links alone, and .link still reaches hard links" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            try put(env, "a", "x", false);
            env.calls().fail(.hard_link, .{}, error.CrossDevice, .{});
            try env.dir.symLink(io, "a", "sym", .{});
            try testing.expectError(error.CrossDevice, env.dir.hardLink("a", env.dir, "hard", io, .{}));
            var f = try env.dir.openFile(io, "a", .{});
            defer f.close(io);
            try testing.expectError(error.CrossDevice, f.hardLink(io, env.dir, "hard2", .{}));
        }
    }.run, .{ .iterations = 2, .faults = no_faults });
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            try put(env, "a", "x", false);
            env.calls().fail(.link, .{ .path = "hard" }, error.NoSpaceLeft, .{ .times = 1 });
            try testing.expectError(error.NoSpaceLeft, env.dir.hardLink("a", env.dir, "hard", env.io, .{}));
            try env.dir.hardLink("a", env.dir, "hard", env.io, .{});
            // An expectation counts clones as it counts any operation.
            env.calls().expect(.hard_link, .{ .path = "hard3" }, .{ .at_least = 1, .at_most = 1 });
            try env.dir.hardLink("a", env.dir, "hard3", env.io, .{});
        }
    }.run, .{ .iterations = 2, .faults = no_faults });
}
