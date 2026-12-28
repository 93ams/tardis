//! The lock an open asks for (`CreateFileOptions.lock`,
//! `OpenFileOptions.lock`; revision 204), and cancels that arrive just
//! before a wait begins.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;

const all_personas = std.enums.values(tardis.Persona);

fn check(comptime body: fn (*Env) anyerror!void, personas: []const tardis.Persona) !void {
    try tardis.check(testing.allocator, body, .{ .iterations = 200, .personas = personas });
}

test "an open that asks for a lock has it, or says WouldBlock and leaves nothing open" {
    try check(struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            const a = try cwd.createFile(io, "l", .{ .lock = .exclusive });
            try testing.expectError(error.WouldBlock, cwd.createFile(io, "l", .{ .truncate = false, .lock = .shared, .lock_nonblocking = true }));
            try testing.expectError(error.WouldBlock, cwd.openFile(io, "l", .{ .lock = .shared, .lock_nonblocking = true }));
            // Without the option the open does not look at the lock.
            (try cwd.openFile(io, "l", .{})).close(io);
            a.close(io);
            const b = try cwd.openFile(io, "l", .{ .lock = .shared, .lock_nonblocking = true });
            defer b.close(io);
            const c = try cwd.openFile(io, "l", .{ .lock = .shared });
            defer c.close(io);
            try testing.expect(!try c.tryLock(io, .exclusive));
        }
    }.run, all_personas);
}

test "a create refused the lock has emptied the file, but on the BSDs" {
    try check(struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            const a = try cwd.createFile(io, "l", .{ .lock = .exclusive });
            defer a.close(io);
            try a.writeStreamingAll(io, "abc");
            try testing.expectError(error.WouldBlock, cwd.createFile(io, "l", .{ .lock = .exclusive, .lock_nonblocking = true }));
            try testing.expectEqual(@as(u64, if (env.persona == .macos_apfs or env.persona == .freebsd_zfs) 3 else 0), try a.length(io));
        }
    }.run, all_personas);
}

test "a create that has the lock empties the file on every persona" {
    try check(struct {
        fn run(env: *Env) !void {
            const cwd = Io.Dir.cwd();
            try cwd.writeFile(env.io, .{ .sub_path = "l", .data = "abc" });
            const a = try cwd.createFile(env.io, "l", .{ .lock = .exclusive });
            defer a.close(env.io);
            try testing.expectEqual(0, try a.length(env.io));
        }
    }.run, all_personas);
}

test "an exclusive lock is refused beside a shared one; without truncate the content stays" {
    try check(struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const cwd = Io.Dir.cwd();
            try cwd.writeFile(io, .{ .sub_path = "l", .data = "abc" });
            const a = try cwd.createFile(io, "l", .{ .truncate = false, .lock = .shared });
            defer a.close(io);
            try testing.expectEqual(3, try a.length(io));
            try testing.expectError(error.WouldBlock, cwd.openFile(io, "l", .{ .lock = .exclusive, .lock_nonblocking = true }));
        }
    }.run, all_personas);
}

test "on the BSDs a create that waited truncates when it has the lock, not when it asked" {
    try check(struct {
        fn waits(env: *Env) anyerror!void {
            const f = try Io.Dir.cwd().createFile(env.io, "l", .{ .lock = .exclusive });
            f.close(env.io);
        }
        fn run(env: *Env) !void {
            const io = env.io;
            const a = try Io.Dir.cwd().createFile(io, "l", .{ .lock = .exclusive });
            try a.writeStreamingAll(io, "abc");
            const before = (try a.stat(io)).mtime;
            var waiter = try io.concurrent(waits, .{env});
            try io.sleep(.fromSeconds(5), .awake);
            a.close(io);
            try waiter.await(io);
            const after = (try Io.Dir.cwd().statFile(io, "l", .{})).mtime;
            try testing.expect(before.durationTo(after).toNanoseconds() > 4 * std.time.ns_per_s);
        }
    }.run, &.{ .macos_apfs, .freebsd_zfs });
}

test "a process that ends gives back its lock on a directory" {
    try check(struct {
        fn holds(env: *Env) void {
            // Never closed: the process's end does.
            _ = Io.Dir.cwd().openFile(env.io, "d", .{ .allow_directory = true, .lock = .exclusive }) catch return;
            env.io.sleep(.fromMilliseconds(1), .awake) catch return;
        }
        fn run(env: *Env) !void {
            const io = env.io;
            try Io.Dir.cwd().createDir(io, "d", .default_dir);
            _ = try env.spawnProcess(0, holds, .{env});
            try io.sleep(.fromMicroseconds(500), .awake);
            const d = try Io.Dir.cwd().openFile(io, "d", .{ .allow_directory = true, .lock = .exclusive });
            d.close(io);
        }
    }.run, &.{.linux_ext4});
}

test "opens that ask for an exclusive lock take turns" {
    try check(struct {
        fn turn(env: *Env, inside: *u8) anyerror!void {
            const f = try Io.Dir.cwd().createFile(env.io, "l", .{ .truncate = false, .lock = .exclusive });
            defer f.close(env.io);
            inside.* += 1;
            defer inside.* -= 1;
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectEqual(1, inside.*);
        }
        fn run(env: *Env) !void {
            var inside: u8 = 0;
            var turns: [3]Io.Future(anyerror!void) = undefined;
            for (&turns) |*t| t.* = try env.io.concurrent(turn, .{ env, &inside });
            var failed: ?anyerror = null;
            for (&turns) |*t| t.await(env.io) catch |err| {
                failed = err;
            };
            if (failed) |err| return err;
        }
    }.run, all_personas);
}

test "an open canceled while it waits for its lock leaves nothing open" {
    try check(struct {
        fn waits(env: *Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "l", .{ .lock = .exclusive });
            f.close(env.io);
        }
        fn run(env: *Env) !void {
            const a = try Io.Dir.cwd().createFile(env.io, "l", .{ .lock = .exclusive });
            var waiter = try env.io.concurrent(waits, .{env});
            if (try env.fuzz(bool)) try env.io.sleep(.fromMilliseconds(1), .awake);
            try testing.expectError(error.Canceled, waiter.cancel(env.io));
            a.close(env.io);
            const b = try Io.Dir.cwd().openFile(env.io, "l", .{ .lock = .exclusive, .lock_nonblocking = true });
            b.close(env.io);
        }
    }.run, all_personas);
}

// --- a cancel just before the wait ------------------------------------------

fn reads(p: *tardis.Process) anyerror!u8 {
    var buf: [8]u8 = undefined;
    var r = p.stdin.readerStreaming(p.io, &buf);
    _ = r.interface.takeByte() catch |err| if (err != error.EndOfStream) return err;
    return 0;
}

test "a child killed at any moment of a read of its input ends" {
    inline for (.{ tardis.Schedule.random, tardis.Schedule.pct }) |schedule| {
        try tardis.check(testing.allocator, struct {
            fn run(env: *Env) !void {
                try env.registerProgram("reads", reads);
                var child = try std.process.spawn(env.io, .{ .argv = &.{"reads"}, .stdin = .pipe });
                if (try env.fuzz(bool)) try env.io.sleep(.fromMicroseconds(1), .awake);
                child.kill(env.io);
            }
        }.run, .{ .iterations = 2_000, .schedule = schedule });
    }
}

test "a cancel does not end a wait that is protected from it" {
    try check(struct {
        fn waits(env: *Env, has: *bool) anyerror!void {
            const io = env.io;
            const f = try Io.Dir.cwd().openFile(io, "l", .{});
            defer f.close(io);
            const prev = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prev);
            try f.lock(io, .exclusive);
            has.* = true;
        }
        fn frees(env: *Env, held: Io.File) anyerror!void {
            try env.io.sleep(.fromMilliseconds(1), .awake);
            held.close(env.io);
        }
        fn run(env: *Env) !void {
            const io = env.io;
            const held = try Io.Dir.cwd().createFile(io, "l", .{ .lock = .exclusive });
            var has = false;
            var waiter = try io.concurrent(waits, .{ env, &has });
            var freer = try io.concurrent(frees, .{ env, held });
            try io.sleep(.fromMicroseconds(500), .awake);
            try waiter.cancel(io);
            try testing.expect(has);
            try freer.await(io);
        }
    }.run, &.{.linux_ext4});
}

test "a cancel does not shorten a wait that cannot be canceled" {
    try tardis.check(testing.allocator, struct {
        fn writes(env: *Env) anyerror!void {
            const f = try Io.Dir.cwd().openFile(env.io, "l", .{ .mode = .read_write });
            defer f.close(env.io);
            const started = env.nowNs();
            // The latency of a write is not a cancelation point.
            f.writePositionalAll(env.io, "a", 0) catch |err| if (err != error.Canceled) return err else return;
            try testing.expect(env.nowNs() - started >= std.time.ns_per_ms);
        }
        fn run(env: *Env) !void {
            const io = env.io;
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = "l", .data = "abc" });
            var w = try io.concurrent(writes, .{env});
            if (try env.fuzz(bool)) try io.sleep(.fromMicroseconds(1), .awake);
            w.cancel(io) catch |err| if (err != error.Canceled) return err;
        }
    }.run, .{ .iterations = 3_000, .swarm = false, .faults = .{ .io_latency_min_ns = std.time.ns_per_ms, .io_latency_max_ns = std.time.ns_per_ms } });
}

test "a cancel is never lost, whatever the task was about to wait for" {
    const Wait = enum { event, accept, datagram, lock, sleep, queue };
    try tardis.check(testing.allocator, struct {
        const Shared = struct { event: Io.Event = .unset, queue: Io.Queue(u8) = .init(&.{}) };
        fn waits(env: *Env, shared: *Shared, wait: Wait) !void {
            const io = env.io;
            const at: Io.net.IpAddress = .{ .ip4 = .loopback(80) };
            switch (wait) {
                .event => try shared.event.wait(io),
                .queue => _ = try shared.queue.getOne(io),
                .sleep => try io.sleep(.fromSeconds(1_000_000), .awake),
                .accept => {
                    var server = try at.listen(io, .{});
                    defer server.deinit(io);
                    _ = try server.accept(io);
                },
                .datagram => {
                    const s = try at.bind(io, .{ .mode = .dgram });
                    defer s.close(io);
                    var buf: [8]u8 = undefined;
                    _ = try s.receive(io, &buf);
                },
                .lock => {
                    const f = try Io.Dir.cwd().openFile(io, "l", .{});
                    defer f.close(io);
                    try f.lock(io, .exclusive);
                },
            }
        }
        fn run(env: *Env) !void {
            const held = try Io.Dir.cwd().createFile(env.io, "l", .{ .lock = .exclusive });
            defer held.close(env.io);
            var shared: Shared = .{};
            const started = env.nowNs();
            var waiter = try env.io.concurrent(waits, .{ env, &shared, try env.fuzz(Wait) });
            if (try env.fuzz(bool)) try env.io.sleep(.fromMicroseconds(1), .awake);
            try testing.expectError(error.Canceled, waiter.cancel(env.io));
            // Ended by the cancel, not by the sleep's own end.
            try testing.expect(env.nowNs() - started < std.time.ns_per_s);
        }
    }.run, .{ .iterations = 3_000 });
}

test "a mapping a run in system-call mode left behind is nothing to a later run without it" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const linux = std.os.linux;
    try tardis.check(testing.allocator, struct {
        fn run(_: *Env) !void {
            const fd: i32 = @intCast(linux.openat(linux.AT.FDCWD, "/m", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644));
            defer _ = linux.close(fd);
            try testing.expectEqual(1, linux.pwrite(fd, "a", 1, 0));
            _ = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        }
    }.run, .{ .iterations = 2, .mode = .syscalls });
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.crashAndReboot(.power_loss);
            try env.dir.writeFile(env.io, .{ .sub_path = "a", .data = "x" });
            try env.crashAndReboot(.process_crash);
            var buf: [2]u8 = undefined;
            try testing.expectEqualStrings("x", try env.dir.readFile(env.io, "a", &buf));
        }
    }.run, .{ .iterations = 10 });
}
