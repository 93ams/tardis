//! A file lock held by a program that is not in the test
//! (`Env.lockedByAnother`, plan5.md item 31).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const s = std.time.ns_per_s;
const quiet: tardis.Options = .{ .iterations = 40, .report = false };

fn open(env: *Env, path: []const u8) !std.Io.File {
    return env.dir.openFile(env.io, path, .{ .mode = .read_write });
}

test "outer lock: refused while it is held, waited for, and gone after" {
    const S = struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.lockedByAnother("app.lock", .exclusive, 2 * s);
            const f = try open(env, "app.lock");
            defer f.close(io);
            try testing.expect(!try f.tryLock(io, .exclusive));
            try testing.expect(!try f.tryLock(io, .shared));
            try testing.expectError(error.WouldBlock, env.dir.openFile(io, "app.lock", .{ .lock = .shared, .lock_nonblocking = true }));
            const before = env.nowNs();
            try f.lock(io, .exclusive);
            try testing.expect(env.nowNs() <= before + 2 * s and env.nowNs() >= 2 * s);
            f.unlock(io);
            try testing.expect(try f.tryLock(io, .exclusive));
            // Another file is free, and a shared lock lets shared ones in.
            try testing.expectError(error.LockedInTest, env.lockedByAnother("app.lock", .shared, s));
            f.unlock(io);
            try env.lockedByAnother("app.lock", .shared, s);
            try testing.expect(try f.tryLock(io, .shared));
            f.unlock(io);
            try testing.expect(!try f.tryLock(io, .exclusive));
            const other = try env.dir.createFile(io, "other", .{});
            defer other.close(io);
            try testing.expect(try other.tryLock(io, .exclusive));
        }
    };
    for (std.enums.values(tardis.Persona)) |p| {
        var o = quiet;
        o.personas = &.{p};
        try tardis.check(gpa, S.body, o);
    }
}

/// Two programs that may not run twice. One gives up at once when the lock
/// is taken, one waits without a limit.
fn startsOnce(env: *Env, waits: bool) !void {
    const io = env.io;
    const held: u64 = if (try env.fuzz(bool)) std.math.maxInt(u64) else s;
    try env.lockedByAnother("app.lock", .exclusive, held);
    const f = try open(env, "app.lock");
    defer f.close(io);
    if (waits) {
        try f.lock(io, .exclusive);
    } else {
        // It tries for three seconds.
        for (0..4) |_| {
            if (try f.tryLock(io, .exclusive)) return;
            try io.sleep(.fromSeconds(1), .awake);
        }
        try env.always("it knows for how long at most", held == std.math.maxInt(u64));
    }
}

test "outer lock: a wait without a limit is caught, one with a limit is not" {
    const S = struct {
        fn waits(env: *Env) !void {
            try startsOnce(env, true);
        }
        fn tries(env: *Env) !void {
            try startsOnce(env, false);
        }
        fn once(env: *Env) !void {
            try env.lockedByAnother("app.lock", .exclusive, s);
            const f = try open(env, "app.lock");
            defer f.close(env.io);
            try env.always("it starts", try f.tryLock(env.io, .exclusive));
        }
    };
    try testing.expectError(error.Deadlock, tardis.check(gpa, S.waits, quiet));
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, S.once, quiet));
    try tardis.check(gpa, S.tries, quiet);
}

test "outer lock: it is the file's, ends with the power, and outlives the process under test" {
    const S = struct {
        fn free(env: *Env, path: []const u8) !bool {
            const f = try open(env, path);
            defer f.close(env.io);
            return f.tryLock(env.io, .exclusive);
        }
        fn body(env: *Env) !void {
            const io = env.io;
            try env.lockedByAnother("a", .exclusive, std.math.maxInt(u64));
            try env.dir.rename("a", env.dir, "b", io);
            try testing.expect(!try free(env, "b"));
            // Deleted, and another of the same name (and place) made.
            try env.dir.deleteFile(io, "b");
            try env.dir.writeFile(io, .{ .sub_path = "b", .data = "" });
            try testing.expect(try free(env, "b"));

            try env.lockedByAnother("b", .exclusive, std.math.maxInt(u64));
            try env.crashAndReboot(.process_crash);
            try testing.expect(!try free(env, "b"));
            try env.crashAndReboot(.power_loss);
            try testing.expect(try free(env, "b"));
            for (0..8) |_| try env.lockedByAnother("b", .shared, std.math.maxInt(u64));
            try testing.expectError(error.TooManyLocks, env.lockedByAnother("b", .shared, s));
        }
        fn setup(env: *Env) !void {
            try env.lockedByAnother("a", .exclusive, s);
        }
        fn after(env: *Env) !void {
            try testing.expect(!try free(env, "a"));
            try env.io.sleep(.fromSeconds(1), .awake);
            try testing.expect(try free(env, "a"));
        }
    };
    try tardis.check(gpa, S.body, quiet);
    var o = quiet;
    o.setup = S.setup;
    try tardis.check(gpa, S.after, o);
}

test "outer lock: on Windows' filesystem nobody else reads or writes it" {
    const S = struct {
        fn body(env: *Env) !void {
            const io = env.io;
            try env.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
            try env.lockedByAnother("f", .exclusive, s);
            const f = try open(env, "f");
            defer f.close(io);
            var buf: [1]u8 = undefined;
            const got = f.readPositionalAll(io, &buf, 0);
            try testing.expect(if (got) |_| env.persona != .windows_ntfs else |_| env.persona == .windows_ntfs);
            try io.sleep(.fromSeconds(1), .awake);
            try testing.expectEqual(@as(usize, 1), try f.readPositionalAll(io, &buf, 0));
        }
    };
    var o = quiet;
    o.personas = &.{ .windows_ntfs, .linux_ext4 };
    try tardis.check(gpa, S.body, o);
}

test "outer lock: flock and fcntl in system-call mode" {
    if (!tardis.syscall_mode_supported) return error.SkipZigTest;
    const linux = std.os.linux;
    const S = struct {
        const Flock = extern struct { type: i16, whence: i16 = 0, start: i64 = 0, len: i64 = 0, pid: i32 = 0 };
        fn call(n: linux.SYS, a: usize, b: usize, c: usize) isize {
            return @bitCast(linux.syscall3(n, a, b, c));
        }
        fn body(env: *Env) !void {
            const again = -@as(isize, @backingInt(linux.E.AGAIN));
            try env.lockedByAnother("app.lock", .exclusive, 2 * s);
            const fd: usize = @intCast(call(.open, @intFromPtr("/app.lock"), 2, 0));
            defer _ = call(.close, fd, 0, 0);
            try testing.expectEqual(again, call(.flock, fd, 2 | 4, 0));
            var l: Flock = .{ .type = 1, .start = 5, .len = 1 };
            // F_GETLK, F_SETLK, F_OFD_SETLK.
            try testing.expectEqual(@as(isize, 0), call(.fcntl, fd, 5, @intFromPtr(&l)));
            try testing.expect(l.type == 1 and l.start == 0 and l.len == 0 and l.pid > 0);
            for ([_]usize{ 6, 37 }) |cmd| {
                l = .{ .type = 1, .len = 1 };
                try testing.expectEqual(again, call(.fcntl, fd, cmd, @intFromPtr(&l)));
            }
            try testing.expectEqual(@as(isize, 0), call(.flock, fd, 2, 0));
            try testing.expect(env.nowNs() >= 2 * s and env.nowNs() < 3 * s);
            try testing.expectError(error.LockedInTest, env.lockedByAnother("app.lock", .shared, s));
            _ = call(.flock, fd, 8, 0);
            try env.lockedByAnother("app.lock", .shared, s);
            l = .{ .type = 0, .len = 1 };
            try testing.expectEqual(@as(isize, 0), call(.fcntl, fd, 6, @intFromPtr(&l)));
            l = .{ .type = 1, .len = 1 };
            const before = env.nowNs();
            try testing.expectEqual(@as(isize, 0), call(.fcntl, fd, 7, @intFromPtr(&l)));
            try testing.expect(env.nowNs() >= before + s - s / 10);
        }
    };
    var o = quiet;
    o.mode = .syscalls;
    try tardis.check(gpa, S.body, o);
}
