//! `tardis.strength` (revision 206): what a check would not notice.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;

/// Replaces "config" through a new file: the content is synced, renamed,
/// and the directory synced. `crash` decides whether that is tested.
fn replace(comptime crash: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            try put(io, "config", "old");
            try syncDir(io);
            try put(io, "config.new", "new");
            try cwd.rename("config.new", cwd, "config", io);
            try syncDir(io);
            if (crash) try env.crashAndReboot(.power_loss);
            var buf: [8]u8 = undefined;
            const f = try cwd.openFile(io, "config", .{});
            defer f.close(io);
            const n = try f.readPositionalAll(io, &buf, 0);
            if (!std.mem.eql(u8, buf[0..n], "new")) return error.OldConfig;
        }
        fn put(io: Io, name: []const u8, text: []const u8) !void {
            const f = try Io.Dir.cwd().createFile(io, name, .{});
            defer f.close(io);
            try f.writePositionalAll(io, text, 0);
            try f.sync(io);
        }
        fn syncDir(io: Io) !void {
            const d = try Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true });
            defer d.close(io);
            try d.sync(io);
        }
    }.run;
}

const quiet: tardis.StrengthOptions = .{ .report = false, .kinds = .initMany(&.{ .sync, .write, .set_length, .delete, .rename, .file_lock }) };

test "a test with a crash notices each sync that matters; one without none of them" {
    // ZFS writes in order: a rename that is there has what was written
    // before it. There the sync of the new file is not needed, and its loss
    // not noticed.
    var zfs = try tardis.strength(testing.allocator, replace(true), .{ .iterations = 100, .personas = &.{.freebsd_zfs} }, quiet);
    defer zfs.deinit();
    try testing.expect(!zfs.find(.sync, "/config.new").?.noticed());

    const o: tardis.Options = .{ .iterations = 100, .personas = &.{.linux_xfs} };
    var with = try tardis.strength(testing.allocator, replace(true), o, quiet);
    defer with.deinit();
    try testing.expect(with.find(.sync, "/config.new").?.noticed());
    try testing.expect(with.find(.sync, "/").?.noticed());
    try testing.expect(with.find(.write, "/config.new").?.noticed());
    try testing.expect(with.find(.rename, "/config").?.noticed());
    // The old file is replaced whole: nothing depends on its sync.
    try testing.expect(!with.find(.sync, "/config").?.noticed());

    var without = try tardis.strength(testing.allocator, replace(false), o, quiet);
    defer without.deinit();
    try testing.expect(!without.find(.sync, "/config.new").?.noticed());
    try testing.expect(!without.find(.sync, "/").?.noticed());
    try testing.expect(without.find(.write, "/config.new").?.noticed());
    try testing.expect(without.find(.rename, "/config").?.noticed());

    // The two syncs of the directory one by one: only the last is needed.
    var first: ?bool = null;
    var second: ?bool = null;
    for (with.entries) |*e| if (e.site.kind == .sync and std.mem.eql(u8, e.site.path(), "/")) {
        if (e.nth) |n| (if (n == 0) &first else &second).* = e.noticed();
    };
    try testing.expectEqual(false, first);
    try testing.expectEqual(true, second);
}

fn counter(comptime L: type) fn (*Env) anyerror!void {
    return struct {
        const Counter = struct { m: L = .init, n: u32 = 0 };
        fn run(env: *Env) !void {
            var c: Counter = .{};
            var g: Io.Group = .init;
            defer g.cancel(env.io);
            for (0..2) |_| try g.concurrent(env.io, add, .{ env.io, &c });
            try g.await(env.io);
            if (c.n != 2) return error.LostUpdate;
        }
        fn add(io: Io, c: *Counter) Io.Cancelable!void {
            try c.m.lock(io);
            defer c.m.unlock(io);
            const n = c.n;
            tardis.yield();
            c.n = n + 1;
        }
    }.run;
}

test "a lock left out is noticed by a test whose tasks meet, and only tried when asked" {
    inline for (.{ tardis.sync.Mutex, tardis.sync.RwLock }) |L| {
        var r = try tardis.strength(testing.allocator, counter(L), .{ .iterations = 200 }, .{ .report = false, .kinds = .initOne(.mutex) });
        defer r.deinit();
        try testing.expect(r.entries.len > 0);
        try testing.expectEqual(error.LostUpdate, r.entries[0].err.?);
        var none = try tardis.strength(testing.allocator, counter(L), .{ .iterations = 20 }, quiet);
        defer none.deinit();
        try testing.expectEqual(0, none.entries.len);
    }
}

test "file locks, by call and in an open, set-length, and a delete" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            const a = try cwd.createFile(io, "a", .{ .lock = .exclusive });
            defer a.close(io);
            const a2 = try cwd.openFile(io, "a", .{ .mode = .read_write });
            defer a2.close(io);
            if (try a2.tryLock(io, .exclusive)) return error.BothHoldIt;
            const d = try cwd.createFile(io, "d", .{});
            defer d.close(io);
            const d2 = try cwd.openFile(io, "d", .{ .mode = .read_write });
            defer d2.close(io);
            if (!try d.tryLock(io, .exclusive)) return error.NotFree;
            if (try d2.tryLock(io, .shared)) return error.BothTriedIt;
            const b = try cwd.createFile(io, "b", .{});
            defer b.close(io);
            try b.setLength(io, 10);
            if (try b.length(io) != 10) return error.Length;
            (try cwd.createFile(io, "c", .{})).close(io);
            try cwd.deleteFile(io, "c");
            if (cwd.access(io, "c", .{})) |_| return error.StillThere else |_| {}
        }
    }.run, .{ .iterations = 10 }, quiet);
    defer r.deinit();
    try testing.expectEqual(error.BothHoldIt, r.find(.file_lock, "/a").?.err.?);
    try testing.expectEqual(error.BothTriedIt, r.find(.file_lock, "/d").?.err.?);
    try testing.expectEqual(error.Length, r.find(.set_length, "/b").?.err.?);
    try testing.expectEqual(error.StillThere, r.find(.delete, "/c").?.err.?);
}

test "several workers find the same; a check that fails is not asked" {
    const o: tardis.Options = .{ .iterations = 60 };
    var many = o;
    many.workers = 3;
    var a = try tardis.strength(testing.allocator, replace(true), o, quiet);
    defer a.deinit();
    var b = try tardis.strength(testing.allocator, replace(true), many, quiet);
    defer b.deinit();
    try testing.expectEqual(a.entries.len, b.entries.len);
    for (a.entries, b.entries) |*x, *y| try testing.expectEqual(x.err, y.err);
    try testing.expectError(error.Wrong, tardis.strength(testing.allocator, struct {
        fn run(_: *Env) !void {
            return error.Wrong;
        }
    }.run, .{ .iterations = 2 }, quiet));
}

test "an omission said to end the process is not tried, and counts as noticed" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const cwd = Io.Dir.cwd();
            (try cwd.createFile(env.io, "c", .{})).close(env.io);
            try cwd.deleteFile(env.io, "c");
            if (cwd.access(env.io, "c", .{})) |_| @panic("still there") else |_| {}
        }
    }.run, .{ .iterations = 2 }, .{ .report = false, .ends_process = &.{"the delete of /c"} });
    defer r.deinit();
    try testing.expectEqual(1, r.entries.len);
    try testing.expectEqual(error.EndsTheProcess, r.entries[0].err.?);
}

/// The names left in the directory, to tell what a body's operations did.
fn has(env: *Env, name: []const u8) bool {
    return if (Io.Dir.cwd().access(env.io, name, .{})) |_| true else |_| false;
}

test "code that repeats a delete until it has worked is stopped" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const cwd = Io.Dir.cwd();
            try cwd.createDirPath(env.io, "d/e");
            (try cwd.createFile(env.io, "d/e/f", .{})).close(env.io);
            try cwd.deleteTree(env.io, "d");
            if (has(env, "d")) return error.StillThere;
        }
    }.run, .{ .iterations = 2 }, quiet);
    defer r.deinit();
    try testing.expectEqual(error.Livelock, r.find(.delete, "/d/e/f").?.err.?);
    try testing.expect(r.find(.delete, "/d/e").?.noticed());
    try testing.expect(r.find(.delete, "/d").?.noticed());
}

test "an operation left out was not made: an expectation misses it, one that fails still fails" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            env.calls().expect(.sync, .{ .path = "a" }, .{ .at_least = 1 });
            const f = try cwd.createFile(io, "a", .{});
            defer f.close(io);
            try f.sync(io);
            if (cwd.deleteFile(io, "gone")) |_| return error.SaysItWasThere else |_| {}
            if (cwd.deleteDir(io, "gone")) |_| return error.SaysItWasThere else |_| {}
            if (cwd.rename("gone", cwd, "b", io)) |_| return error.SaysItWasThere else |_| {}
        }
    }.run, .{ .iterations = 3 }, quiet);
    defer r.deinit();
    try testing.expectEqual(error.ExpectationFailed, r.find(.sync, "/a").?.err.?);
    try testing.expectEqual(1, r.entries.len);
}

test "a directory's delete, a rename that preserves, a streaming write, a shared lock" {
    var o = quiet;
    o.kinds = .full;
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            try cwd.createDirPath(io, "d");
            try cwd.deleteDir(io, "d");
            if (has(env, "d")) return error.DirThere;
            (try cwd.createFile(io, "one", .{})).close(io);
            try cwd.renamePreserve("one", cwd, "two", io);
            if (!has(env, "two")) return error.NotRenamed;
            {
                const f = try cwd.createFile(io, "s", .{ .read = true });
                defer f.close(io);
                try f.writeStreamingAll(io, "ab");
                try f.writeStreamingAll(io, "cd");
                var buf: [4]u8 = @splat(0);
                _ = try f.readPositionalAll(io, &buf, 0);
                // The second goes where it would have gone, with or
                // without the first.
                if (!std.mem.eql(u8, buf[2..], "cd")) return error.Position;
                if (!std.mem.eql(u8, buf[0..2], "ab")) return error.First;
            }
            var rl: tardis.sync.RwLock = .init;
            try rl.lockShared(io);
            const alone = rl.tryLock(io);
            if (alone) rl.unlock(io);
            rl.unlockShared(io);
            if (alone) return error.NotShared;
        }
    }.run, .{ .iterations = 5, .faults = .{ .short_io_ppm = 0 } }, o);
    defer r.deinit();
    try testing.expectEqual(error.DirThere, r.find(.delete, "/d").?.err.?);
    try testing.expectEqual(error.NotRenamed, r.find(.rename, "/two").?.err.?);
    var first = false;
    var shared = false;
    for (r.entries) |*e| {
        if (e.site.kind == .write and e.nth == 0) first = e.err.? == error.First;
        if (e.site.kind == .mutex and e.err != null and e.err.? == error.NotShared) shared = true;
    }
    try testing.expect(first and shared);
}

test "a shared lock taken twice and given back twice was never held" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            var rl: tardis.sync.RwLock = .init;
            for (0..2) |_| try rl.lockShared(env.io);
            for (0..2) |_| rl.unlockShared(env.io);
            if (!rl.tryLock(env.io)) return error.StillHeld;
            rl.unlock(env.io);
        }
    }.run, .{ .iterations = 3 }, .{ .report = false, .kinds = .initOne(.mutex) });
    defer r.deinit();
    try testing.expect(r.entries.len > 0);
    try testing.expectEqual(r.entries.len, r.unnoticed());
}

test "what a crashed task thought it held is not its successor's" {
    var r = try tardis.strength(testing.allocator, struct {
        fn take(io: Io, m: *tardis.sync.Mutex, stay: bool) Io.Cancelable!void {
            try m.lock(io);
            if (stay) try io.sleep(.fromSeconds(1000), .awake);
            m.unlock(io);
        }
        fn run(env: *Env) !void {
            var m: tardis.sync.Mutex = .init;
            try env.spawnOn(1, take, .{ env.io, &m, true });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            const held = !m.tryLock();
            env.crashNode(1, .process_crash);
            m = .init;
            try env.spawnOn(1, take, .{ env.io, &m, false });
            try env.io.sleep(.fromMilliseconds(1), .awake);
            if (!m.tryLock()) return error.StillHeld;
            m.unlock(env.io);
            if (!held) return error.NotHeld;
        }
    }.run, .{ .iterations = 3, .nodes = 2 }, .{ .report = false, .kinds = .initOne(.mutex) });
    defer r.deinit();
    var one = false;
    for (r.entries) |*e| if (e.nth == 0) {
        try testing.expectEqual(error.NotHeld, e.err.?);
        one = true;
    };
    try testing.expect(one);
}

threadlocal var own: u32 = 0;

test "several workers and a thread-local of each task" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            own += 1;
            try (try env.dir.createFile(env.io, "a", .{ .truncate = false })).sync(env.io);
        }
    }.run, .{ .iterations = 6, .workers = 3, .leak_check = false, .task_locals = &.{std.mem.asBytes(&own)} }, quiet);
    defer r.deinit();
    try testing.expect(!r.find(.sync, "/a").?.noticed());
}

test "running out of memory without an operation is noticing it" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "a", .{});
            defer f.close(env.io);
            try f.setLength(env.io, 8);
            if (try f.length(env.io) != 8) return error.OutOfMemory;
        }
    }.run, .{ .iterations = 2 }, quiet);
    defer r.deinit();
    try testing.expectEqual(error.OutOfMemory, r.find(.set_length, "/a").?.err.?);
}

test "the first calls only, as many as asked; a warm start changes nothing" {
    const o: tardis.Options = .{ .iterations = 3, .warm_restore = true };
    const body = struct {
        fn run(env: *Env) !void {
            const f = try env.dir.createFile(env.io, "a", .{});
            defer f.close(env.io);
            for (1..7) |n| {
                try f.setLength(env.io, n);
                if (try f.length(env.io) != n) return error.Length;
            }
        }
    }.run;
    for ([_]u32{ 0, 2, 9 }) |max| {
        var x = quiet;
        x.nth_max = max;
        var r = try tardis.strength(testing.allocator, body, o, x);
        defer r.deinit();
        try testing.expectEqual(1 + @min(max, 6), r.entries.len);
        for (r.entries) |*e| try testing.expect(e.noticed());
    }
}

test "a filesystem without case: one file, one place" {
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            for ([_][]const u8{ "Name", "nAME" }) |name| {
                const f = try env.dir.createFile(io, name, .{ .truncate = false });
                defer f.close(io);
                const n = try f.length(io);
                try f.setLength(io, n + 1);
            }
            const f = try env.dir.openFile(io, "name", .{});
            defer f.close(io);
            if (try f.length(io) != 2) return error.Length;
        }
    }.run, .{ .iterations = 2, .personas = &.{.windows_ntfs} }, quiet);
    defer r.deinit();
    // Both calls are of it, so it is left out one at a time too.
    try testing.expectEqual(3, r.entries.len);
}

test "system-call mode: an fsync left out" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const linux = std.os.linux;
    var r = try tardis.strength(testing.allocator, struct {
        fn run(env: *Env) !void {
            const fd: i32 = @intCast(linux.openat(linux.AT.FDCWD, "/m", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644));
            if (linux.pwrite(fd, "data", 4, 0) != 4) return error.Write;
            if (linux.fsync(fd) != 0) return error.Sync;
            _ = linux.close(fd);
            const d: i32 = @intCast(linux.openat(linux.AT.FDCWD, "/", .{ .DIRECTORY = true }, 0));
            if (linux.fsync(d) != 0) return error.Sync;
            _ = linux.close(d);
            try env.crashAndReboot(.power_loss);
            const f = try Io.Dir.cwd().openFile(env.io, "m", .{});
            defer f.close(env.io);
            var buf: [4]u8 = undefined;
            if (try f.readPositionalAll(env.io, &buf, 0) != 4 or !std.mem.eql(u8, &buf, "data")) return error.Lost;
        }
    }.run, .{ .iterations = 60, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 } }, quiet);
    defer r.deinit();
    try testing.expect(r.find(.sync, "/m").?.noticed());
}

test "system-call mode: flock, a record lock and msync left out" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const linux = std.os.linux;
    var r = try tardis.strength(testing.allocator, struct {
        fn open(name: [*:0]const u8) i32 {
            return @intCast(linux.openat(linux.AT.FDCWD, name, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644));
        }
        const Lock = extern struct { type: i16 = 1, whence: i16 = 0, start: i64 = 0, len: i64 = 0, pid: i32 = 0 };
        fn run(env: *Env) !void {
            const a = open("/a");
            const b = open("/a");
            const m = open("/m");
            if (linux.flock(a, 2) != 0) return error.Lock;
            const both = linux.flock(b, 2 | 4) == 0;
            if (both) return error.BothFlock;
            const c = open("/c");
            const d = open("/c");
            var l: Lock = .{};
            if (linux.fcntl(c, 37, @intFromPtr(&l)) != 0) return error.Lock;
            if (linux.fcntl(d, 37, @intFromPtr(&l)) == 0) return error.BothRecord;
            _ = linux.ftruncate(m, 4096);
            if (linux.fsync(m) != 0) return error.Sync;
            const root: i32 = @intCast(linux.openat(linux.AT.FDCWD, "/", .{ .DIRECTORY = true }, 0));
            if (linux.fsync(root) != 0) return error.Sync;
            _ = linux.close(root);
            const at = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, m, 0);
            @as(*volatile u8, @ptrFromInt(at)).* = 'x';
            if (linux.msync(@ptrFromInt(at), 4096, 4) != 0) return error.Sync;
            _ = linux.munmap(@ptrFromInt(at), 4096);
            for ([_]i32{ a, b, c, d, m }) |fd| _ = linux.close(fd);
            try env.crashAndReboot(.power_loss);
            const f = try Io.Dir.cwd().openFile(env.io, "m", .{});
            defer f.close(env.io);
            var buf: [1]u8 = undefined;
            if (try f.readPositionalAll(env.io, &buf, 0) != 1 or buf[0] != 'x') return error.Lost;
        }
    }.run, .{ .iterations = 60, .mode = .syscalls, .faults = .{ .short_io_ppm = 0 } }, .{ .report = false, .kinds = .initMany(&.{ .sync, .file_lock }) });
    defer r.deinit();
    try testing.expectEqual(error.BothFlock, r.find(.file_lock, "/a").?.err.?);
    try testing.expectEqual(error.BothRecord, r.find(.file_lock, "/c").?.err.?);
    var last: ?bool = null;
    for (r.entries) |*e| if (e.site.kind == .sync and std.mem.eql(u8, e.site.path(), "/m") and e.nth == 1) {
        last = e.noticed();
    };
    try testing.expectEqual(true, last);
}
