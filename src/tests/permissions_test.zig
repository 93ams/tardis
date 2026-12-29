//! Owners and permission bits (`Options.permissions`, revision 212). What
//! an ordinary user is refused is compared with the host's kernel in
//! `diff_permissions_test.zig`; here are the parts that need a second
//! user, a power loss or a host without permission bits.

const std = @import("std");
const builtin = @import("builtin");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;

const quiet: tardis.Options = .{
    .iterations = 50,
    .permissions = true,
    .report = false,
};

fn check(comptime body: anytype, options: tardis.Options) !void {
    try tardis.check(testing.allocator, body, options);
}

fn write(env: *Env, path: []const u8, data: []const u8) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = path, .data = data });
}

test "permissions: a file nobody may read is refused, and one nobody may write" {
    try check(struct {
        fn body(env: *Env) !void {
            try write(env, "secret", "x");
            try testing.expectEqual(tardis.FileAttrs{ .mode = 0o644 }, try env.fileAttrs("secret"));
            var buf: [8]u8 = undefined;

            try env.setFileAttrs("secret", .{ .mode = 0o200 });
            try testing.expectError(error.AccessDenied, env.dir.readFile(env.io, "secret", &buf));
            try write(env, "secret", "y");

            try env.setFileAttrs("secret", .{ .mode = 0o444 });
            try testing.expectError(error.AccessDenied, write(env, "secret", "z"));
            try testing.expectEqualStrings("y", try env.dir.readFile(env.io, "secret", &buf));
            try testing.expectError(error.AccessDenied, env.dir.access(env.io, "secret", .{ .execute = true }));
            try env.dir.access(env.io, "secret", .{ .read = true });
        }
    }.body, quiet);
}

test "permissions: off, nothing is refused and nothing changes" {
    var off = quiet;
    off.permissions = false;
    try check(struct {
        fn body(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "a", .{});
            try f.setPermissions(env.io, .default_file);
            f.close(env.io);
            try write(env, "a", "x");
            const st = try env.dir.statFile(env.io, "a", .{});
            try testing.expectEqual(Io.File.Permissions.default_file, st.permissions);
        }
    }.body, off);
}

test "permissions: another user's files" {
    try check(struct {
        fn body(env: *Env) !void {
            try write(env, "mine", "x");
            try env.dir.createDir(env.io, "tmp", .default_dir);
            try write(env, "tmp/mine", "x");
            try env.setFileAttrs("tmp", .{ .mode = 0o1777 });
            try env.dir.createDir(env.io, "group", .default_dir);
            try env.setFileAttrs("group", .{ .mode = 0o2770, .gid = 7 });

            env.setUser(.{ .uid = 2, .gid = 2, .groups = .{ 7, null, null, null } });
            // The others' digit: read, not written.
            var buf: [8]u8 = undefined;
            _ = try env.dir.readFile(env.io, "mine", &buf);
            try testing.expectError(error.AccessDenied, write(env, "mine", "y"));
            // The root directory is user 1000's.
            try testing.expectError(error.AccessDenied, write(env, "new", "y"));
            try testing.expectError(error.AccessDenied, env.dir.deleteFile(env.io, "mine"));
            // Sticky: anyone may add, and only the owner take away.
            try write(env, "tmp/theirs", "y");
            try testing.expectError(error.PermissionDenied, env.dir.deleteFile(env.io, "tmp/mine"));
            try testing.expectError(error.PermissionDenied, env.dir.rename("tmp/mine", env.dir, "tmp/taken", env.io));
            try testing.expectError(error.PermissionDenied, env.dir.rename("tmp/theirs", env.dir, "tmp/mine", env.io));
            try env.dir.rename("tmp/theirs", env.dir, "tmp/theirs2", env.io);
            // A link to a file of someone else's that it may not write.
            try testing.expectError(error.PermissionDenied, env.dir.hardLink("mine", env.dir, "tmp/link", env.io, .{}));
            // By group, and the set-group directory gives its group on.
            try write(env, "group/a", "y");
            try env.dir.createDir(env.io, "group/sub", .default_dir);
            try testing.expectEqual(tardis.FileAttrs{ .mode = 0o644, .uid = 2, .gid = 7 }, try env.fileAttrs("group/a"));
            try testing.expectEqual(tardis.FileAttrs{ .mode = 0o2755, .uid = 2, .gid = 7 }, try env.fileAttrs("group/sub"));

            // Root is refused only the execution of what nobody may execute.
            env.setUser(.{ .uid = 0, .gid = 0 });
            try write(env, "mine", "root");
            try testing.expectError(error.AccessDenied, env.dir.access(env.io, "mine", .{ .execute = true }));
            try env.dir.deleteFile(env.io, "tmp/mine");
            env.setUser(.{});
        }
    }.body, quiet);
}

test "permissions: a started program runs as its starter's user, and changes only its own" {
    var o = quiet;
    o.iterations = 20;
    try check(struct {
        var seen: u32 = 0;
        fn other(env: *Env) void {
            // Its own from here on, whoever the first one is.
            seen = 1;
            if (env.dir.access(env.io, "mine", .{ .write = true })) |_| {
                seen = 2;
            } else |_| {}
            env.setUser(.{});
            write(env, "mine", "started") catch return;
            seen += 10;
        }
        fn body(env: *Env) !void {
            try write(env, "mine", "x");
            env.setUser(.{ .uid = 2, .gid = 2 });
            const p = try env.spawnProcess(0, other, .{env});
            while (env.processAlive(p)) try Io.sleep(env.io, .fromMicroseconds(1), .awake);
            try testing.expectEqual(11, seen);
            try testing.expectError(error.AccessDenied, write(env, "mine", "y"));
        }
    }.body, o);
}

const Kept = struct {
    /// Which outcomes the campaign saw: the change lost, and kept.
    var seen: [2]bool = @splat(false);
    var how: enum { none, file } = .none;

    fn body(env: *Env) !void {
        try write(env, "key", "secret");
        const f = try env.dir.openFile(env.io, "key", .{ .mode = .read_write });
        try f.sync(env.io);
        f.close(env.io);
        // Durable to here: the file, its name and its first bits.
        try env.setFileAttrs("key", .{ .mode = 0o644 });
        try env.sim.vfs.changeMode(try env.sim.vfs.lookup(0, "key"), 0o600);
        switch (how) {
            .none => {},
            .file => {
                const g = try env.dir.openFile(env.io, "key", .{ .mode = .read_write });
                defer g.close(env.io);
                try g.sync(env.io);
            },
        }
        try env.crashAndReboot(.power_loss);
        const mode = (try env.fileAttrs("key")).mode;
        if (mode != 0o600 and mode != 0o644) return error.NeitherOldNorNew;
        seen[@intFromBool(mode == 0o600)] = true;
    }
};

test "permissions: a power loss may take back a change that was not synced" {
    for ([_]tardis.Persona{ .linux_ext4, .linux_xfs, .posix_strict }) |persona| {
        var o = quiet;
        o.personas = &.{persona};
        Kept.how = .none;
        Kept.seen = @splat(false);
        try check(Kept.body, o);
        try testing.expectEqual([2]bool{ true, true }, Kept.seen);
        // The file's own sync keeps it, everywhere.
        Kept.how = .file;
        Kept.seen = @splat(false);
        try check(Kept.body, o);
        try testing.expectEqual([2]bool{ false, true }, Kept.seen);
    }
}

test "permissions: NTFS has none of them" {
    var o = quiet;
    o.personas = &.{.windows_ntfs};
    try check(struct {
        fn body(env: *Env) !void {
            try write(env, "a", "x");
            try env.setFileAttrs("a", .{ .mode = 0 });
            var buf: [8]u8 = undefined;
            _ = try env.dir.readFile(env.io, "a", &buf);
        }
    }.body, o);
}

test "permissions: the set-user bit goes with a write and with a change of owner" {
    try check(struct {
        fn body(env: *Env) !void {
            try write(env, "tool", "x");
            try env.setFileAttrs("tool", .{ .mode = 0o6755 });
            const f = try env.dir.openFile(env.io, "tool", .{ .mode = .read_write });
            defer f.close(env.io);
            try f.writePositionalAll(env.io, "y", 0);
            try testing.expectEqual(0o755, (try env.fileAttrs("tool")).mode);
            // Without the group's execute bit it means locking, and stays.
            try env.setFileAttrs("tool", .{ .mode = 0o6745 });
            try f.setLength(env.io, 0);
            try testing.expectEqual(0o2745, (try env.fileAttrs("tool")).mode);
        }
    }.body, quiet);
}

test "permissions: the set-user and set-group bits of another's file, of a clone and under a umask" {
    try check(struct {
        fn body(env: *Env) !void {
            const io = env.io;
            const d = env.dir;
            // Neither owner named: nothing to refuse, but for the bits.
            for ([_]u12{ 0o755, 0o4755 }) |mode| {
                try write(env, "su", "x");
                try env.setFileAttrs("su", .{ .mode = mode, .uid = 0, .gid = 0 });
                if (builtin.os.tag != .windows) {
                    const r = d.setFileOwner(io, "su", null, null, .{});
                    if (mode == 0o755) try r else try testing.expectError(error.PermissionDenied, r);
                }
                try testing.expectEqual(mode, (try env.fileAttrs("su")).mode);
                try d.deleteFile(io, "su");
            }
            // A clone writes to its target.
            try write(env, "from", "x");
            try write(env, "to", "y");
            try env.setFileAttrs("to", .{ .mode = 0o6755 });
            {
                const from = try d.openFile(io, "from", .{});
                defer from.close(io);
                const to = try d.openFile(io, "to", .{ .mode = .read_write });
                defer to.close(io);
                try tardis.cloneFile(io, from, to);
            }
            try testing.expectEqual(0o755, (try env.fileAttrs("to")).mode);
            if (builtin.os.tag == .windows) return;
            // The umask comes after the set-group bit is looked at.
            try d.createDir(io, "g", .default_dir);
            try env.setFileAttrs("g", .{ .mode = 0o2777, .gid = 7 });
            env.setUser(.{ .umask = 0o077 });
            const f = try d.createFile(io, "g/f", .{ .permissions = .fromMode(0o2755) });
            f.close(io);
            try testing.expectEqual(0o700, (try env.fileAttrs("g/f")).mode);
        }
    }.body, blk: {
        var o = quiet;
        o.personas = &.{.linux_xfs};
        break :blk o;
    });
}

test "permissions: a node that crashed runs its programs as who it did at first" {
    var o = quiet;
    o.nodes = 2;
    try check(struct {
        fn who(env: *Env) !tardis.FileAttrs {
            (try env.dir.createFile(env.io, "who", .{})).close(env.io);
            defer env.dir.deleteFile(env.io, "who") catch {};
            return env.fileAttrs("who");
        }
        fn first(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "conf", .{});
            f.close(env.io);
            try env.setFileAttrs("conf", .{ .mode = 0o600 });
            env.setUser(.{ .uid = 2, .gid = 2, .umask = 0o077 });
            try env.dir.access(env.io, ".", .{});
            try testing.expectError(error.AccessDenied, env.dir.openFile(env.io, "conf", .{}));
        }
        fn second(env: *Env, done: *bool) !void {
            try testing.expectEqual(1000, (try who(env)).uid);
            (try env.dir.openFile(env.io, "conf", .{})).close(env.io);
            done.* = true;
        }
        fn body(env: *Env) !void {
            env.setUser(.{ .umask = 0o077 });
            try env.spawnOn(1, first, .{env});
            try env.io.sleep(.fromSeconds(1), .awake);
            env.crashNode(1, .process_crash);
            var done = false;
            try env.spawnOn(1, second, .{ env, &done });
            try env.io.sleep(.fromSeconds(1), .awake);
            try testing.expect(done);
            // The body's own process is none of that node's, and lives.
            try testing.expectEqual(0o600, (try who(env)).mode);
            env.crashNode(0, .process_crash);
            try testing.expectEqual(0o600, (try who(env)).mode);
            try env.crashAndReboot(.process_crash);
            try testing.expectEqual(0o600, (try who(env)).mode);
        }
    }.body, o);
}

test "permissions: what an ordinary user is refused, operation by operation" {
    try check(struct {
        fn body(env: *Env) !void {
            const io = env.io;
            const d = env.dir;
            const no = error.AccessDenied;
            var buf: [8]u8 = undefined;
            try d.createDirPath(io, "shut/in");
            try write(env, "shut/f", "x");
            try d.createDir(io, "ro", .default_dir);
            try write(env, "ro/f", "x");
            try d.createDir(io, "ro/d", .default_dir);
            try d.createDir(io, "wo", .default_dir);
            try write(env, "f", "x");
            try env.setFileAttrs("shut", .{ .mode = 0o600 }); // no way through
            try env.setFileAttrs("ro", .{ .mode = 0o500 });
            try env.setFileAttrs("wo", .{ .mode = 0o300 });

            // Through a directory: its execute bit, whatever is asked.
            try testing.expectError(no, d.statFile(io, "shut/f", .{}));
            try testing.expectError(no, d.statFile(io, "shut/none", .{}));
            try testing.expectError(no, d.readFile(io, "shut/f", &buf));
            try testing.expectError(no, d.openDir(io, "shut/in", .{}));
            try testing.expectError(no, d.createDirPath(io, "shut/in"));
            // Into it and out of it: its write bit.
            try testing.expectError(no, write(env, "ro/g", "y"));
            try testing.expectError(no, d.createDir(io, "ro/e", .default_dir));
            try testing.expectError(no, d.createDirPath(io, "ro/e"));
            try d.createDirPath(io, "ro/d");
            try testing.expectError(no, d.symLink(io, "f", "ro/l", .{}));
            try testing.expectError(no, d.hardLink("f", d, "ro/l", io, .{}));
            try testing.expectError(no, d.deleteFile(io, "ro/f"));
            try testing.expectError(no, d.deleteDir(io, "ro/d"));
            try testing.expectError(no, d.rename("ro/f", d, "g", io));
            try testing.expectError(no, d.rename("f", d, "ro/g", io));
            try testing.expectError(no, d.rename("f", d, "ro/f", io));
            try write(env, "ro/f", "y");
            // Listed: its read bit; gone through, not.
            try testing.expectError(no, d.openDir(io, "wo", .{ .iterate = true }));
            (try d.openDir(io, "wo", .{})).close(io);
            // A directory that changes its parent is written to.
            try testing.expectError(no, d.rename("ro", d, "wo/ro", io));
            try d.rename("ro", d, "ro2", io);
            // Something there is said before anything is refused.
            try testing.expectError(error.PathAlreadyExists, d.createDir(io, "ro2/d", .default_dir));

            // Another's file: neither its bits nor its owner, but for root.
            try env.setFileAttrs("f", .{ .mode = 0o666, .uid = 2, .gid = 2 });
            const f = try d.openFile(io, "f", .{ .mode = .read_write });
            defer f.close(io);
            try testing.expectError(error.PermissionDenied, f.setPermissions(io, .default_file));
            if (builtin.os.tag != .windows) {
                try testing.expectError(error.PermissionDenied, f.setOwner(io, 1000, null));
                try testing.expectError(error.PermissionDenied, d.setFileOwner(io, "wo", 2, null, .{}));
                try testing.expectError(error.PermissionDenied, d.setFileOwner(io, "wo", null, 7, .{}));
                try d.setFileOwner(io, "wo", 1000, 1000, .{});
                // A new file is open for what it was made for, whatever its bits.
                const g = try d.createFile(io, "g", .{ .permissions = .fromMode(0) });
                defer g.close(io);
                try g.writePositionalAll(io, "x", 0);
                try testing.expectError(no, d.openFile(io, "g", .{}));
                try d.setFilePermissions(io, "g", .fromMode(0o640), .{});
                try testing.expectEqual(0o640, (try d.statFile(io, "g", .{})).permissions.toMode() & 0o7777);
                env.setUser(.{ .umask = 0o077 });
                try write(env, "h", "x");
                try testing.expectEqual(0o600, (try env.fileAttrs("h")).mode);
                env.setUser(.{});
            }
        }
    }.body, quiet);
}

test "permissions: a hard link to another's file, by its bits" {
    // Measured on Linux 6.18 (revision 239).
    try check(struct {
        fn body(env: *Env) !void {
            try env.setFileAttrs("/", .{ .mode = 0o777, .uid = 2, .gid = 2 });
            env.setUser(.{ .uid = 2, .gid = 2 });
            for ([_]struct { u12, bool }{
                .{ 0o777, true },   .{ 0o666, true },   .{ 0o2767, true },
                .{ 0o2777, false }, .{ 0o4777, false }, .{ 0o4666, false },
                .{ 0o755, false },
            }, 0..) |case, i| {
                var buf: [2][8]u8 = undefined;
                const file = try std.fmt.bufPrint(&buf[0], "f{d}", .{i});
                const other = try std.fmt.bufPrint(&buf[1], "l{d}", .{i});
                try write(env, file, "x");
                try env.setFileAttrs(file, .{ .mode = case[0], .uid = 1, .gid = 1 });
                const linked = env.dir.hardLink(file, env.dir, other, env.io, .{});
                if (case[1]) try linked else try testing.expectError(error.PermissionDenied, linked);
            }
        }
    }.body, quiet);
}

test "permissions: a planted link in a shared directory is not followed" {
    try check(struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "tmp", .default_dir);
            try env.setFileAttrs("tmp", .{ .mode = 0o1777, .uid = 0, .gid = 0 });
            try write(env, "mine", "x");
            env.setUser(.{ .uid = 2, .gid = 2 });
            try env.dir.symLink(env.io, "../mine", "tmp/log", .{});
            try write(env, "tmp/other", "y");
            try env.setFileAttrs("tmp/other", .{ .mode = 0o666, .uid = 2, .gid = 2 });
            env.setUser(.{});
            // Their link, and their file where one of ours was to be made.
            try testing.expectError(error.AccessDenied, write(env, "tmp/log", "y"));
            try testing.expectError(error.AccessDenied, env.dir.access(env.io, "tmp/log", .{}));
            try testing.expectError(error.AccessDenied, write(env, "tmp/other", "y"));
            // Nor through a link of ours: it is the file's directory that counts.
            try env.dir.symLink(env.io, "other", "tmp/ours", .{});
            try testing.expectError(error.AccessDenied, write(env, "tmp/ours", "y"));
            try env.dir.symLink(env.io, "tmp/other", "outside", .{});
            try testing.expectError(error.AccessDenied, write(env, "outside", "y"));
            try env.dir.symLink(env.io, "../mine", "tmp/back", .{});
            try write(env, "tmp/back", "z");
            const f = try env.dir.openFile(env.io, "tmp/other", .{ .mode = .read_write });
            f.close(env.io);
            // On the way to something else theirs is followed: Linux asks
            // only of the link a path ends in (as measured, revision 239).
            try env.dir.createDir(env.io, "home", .default_dir);
            env.setUser(.{ .uid = 2, .gid = 2 });
            try env.dir.symLink(env.io, "../home", "tmp/way", .{});
            env.setUser(.{});
            try write(env, "tmp/way/a", "1");
            try env.dir.access(env.io, "tmp/way/a", .{});
            try env.dir.createDirPath(env.io, "tmp/way/b/c");
            try env.dir.rename("tmp/way/a", env.dir, "home/d", env.io);
            try testing.expectError(error.AccessDenied, env.dir.access(env.io, "tmp/way", .{}));
            try testing.expectError(error.AccessDenied, env.dir.access(env.io, "tmp/way/", .{}));
        }
    }.body, quiet);
}

const linux = std.os.linux;

fn sys(number: linux.SYS, args: [5]usize) isize {
    return @bitCast(linux.syscall5(number, args[0], args[1], args[2], args[3], args[4]));
}

fn errOf(e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

fn systemCalls(env: *Env) !void {
    const path = @intFromPtr("f");
    const cwd: usize = @bitCast(@as(isize, -100));
    const keep: usize = std.math.maxInt(u32);
    const wronly_creat = 0o101;
    try testing.expectEqual(1000, sys(.getuid, @splat(0)));
    try testing.expectEqual(0o022, sys(.umask, .{ 0o027, 0, 0, 0, 0 }));
    const fd: usize = @intCast(sys(.open, .{ path, wronly_creat, 0o666, 0, 0 }));
    try testing.expectEqual(0o640, (try env.fileAttrs("f")).mode);
    try testing.expectEqual(0, sys(.fchmod, .{ fd, 0o400, 0, 0, 0 }));
    var st: [18]u64 = undefined;
    try testing.expectEqual(0, sys(.fstat, .{ fd, @intFromPtr(&st), 0, 0, 0 }));
    // `st_mode` and `st_uid`, then `st_gid`.
    try testing.expectEqual(@as(u64, 1000) << 32 | 0o100400, st[3]);
    try testing.expectEqual(1000, st[4] & 0xffff_ffff);
    try testing.expectEqual(0, sys(.close, .{ fd, 0, 0, 0, 0 }));

    try testing.expectEqual(errOf(.ACCES), sys(.open, .{ path, 1, 0, 0, 0 }));
    // Create, for reading only: the file is there, and may be read; to
    // empty it is to write.
    const again = sys(.open, .{ path, 0o100, 0o666, 0, 0 });
    try testing.expect(again >= 0);
    _ = sys(.close, .{ @intCast(again), 0, 0, 0, 0 });
    try testing.expectEqual(errOf(.ACCES), sys(.open, .{ path, 0o1100, 0o666, 0, 0 }));
    try testing.expectEqual(errOf(.ACCES), sys(.open, .{ path, 0o1000, 0, 0, 0 }));
    try testing.expectEqual(0, sys(.access, .{ path, 4, 0, 0, 0 }));
    try testing.expectEqual(errOf(.ACCES), sys(.access, .{ path, 6, 0, 0, 0 }));
    try testing.expectEqual(errOf(.INVAL), sys(.access, .{ path, 8, 0, 0, 0 }));

    try testing.expectEqual(0, sys(.chmod, .{ path, 0o4755, 0, 0, 0 }));
    try testing.expectEqual(0, sys(.fchownat, .{ cwd, path, keep, 1000, 0 }));
    try testing.expectEqual(0o755, (try env.fileAttrs("f")).mode);
    try testing.expectEqual(errOf(.PERM), sys(.chown, .{ path, 0, keep, 0, 0 }));
    try testing.expectEqual(errOf(.NOTDIR), sys(.chmod, .{ @intFromPtr("f/x"), 0o755, 0, 0, 0 }));
    try testing.expectEqual(0, sys(.mkdirat, .{ cwd, @intFromPtr("d"), 0o7777, 0, 0 }));
    try testing.expectEqual(0o1750, (try env.fileAttrs("d")).mode);
    // Without its read bit a directory can be a place to start from
    // (`O_PATH`) and not be listed.
    try testing.expectEqual(0, sys(.fchmodat, .{ cwd, @intFromPtr("d"), 0o300, 0, 0 }));
    try testing.expectEqual(errOf(.ACCES), sys(.open, .{ @intFromPtr("d"), 0o200000, 0, 0, 0 }));
    // To write to one is wrong whatever its bits.
    for ([_]usize{ 2, 0o200002, 0o1000, 0o201000 }) |flags|
        try testing.expectEqual(errOf(.ISDIR), sys(.open, .{ @intFromPtr("d"), flags, 0, 0, 0 }));
    const place = sys(.open, .{ @intFromPtr("d"), 0o12200000, 0, 0, 0 });
    try testing.expect(place >= 0);
    _ = sys(.close, .{ @intCast(place), 0, 0, 0, 0 });
}

test "permissions: system calls set them, ask for them and are refused by them" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = quiet;
    o.mode = .syscalls;
    o.report = true;
    try check(if (tardis.syscall_mode_supported) systemCalls else unreachable, o);
}
