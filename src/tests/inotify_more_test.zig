//! More of `inotify` in system-call mode.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;

const supported = tardis.syscall_mode_supported;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, 0));
}

fn errno(comptime e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

const nonblock = 0o4000;
const in_create = 0x100;
const in_q_overflow = 0x4000;

const no_faults: tardis.FaultOptions = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0 };
const quiet: tardis.Options = .{ .iterations = 5, .mode = .syscalls, .faults = no_faults, .swarm = false, .report = false };

test "inotify: a queue holds as many events as it is said to, and then says it is full" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "w", .default_dir);
            env.setResourceLimits(.{ .watch_events = 2 });
            const fd: usize = @intCast(sys(.inotify_init1, nonblock, 0, 0));
            defer _ = sys(.close, fd, 0, 0);
            try testing.expectEqual(1, sys(.inotify_add_watch, fd, @intFromPtr("/w"), in_create));
            for ([_][]const u8{ "w/a", "w/b", "w/c" }) |name| try env.dir.writeFile(env.io, .{ .sub_path = name, .data = "" });
            var buf: [256]u8 = undefined;
            const n = sys(.read, fd, @intFromPtr(&buf), buf.len);
            try testing.expect(n > 0);
            var at: usize = 0;
            for ([_][2]i64{ .{ 1, in_create }, .{ 1, in_create }, .{ -1, in_q_overflow } }) |want| {
                try testing.expect(at + 16 <= n);
                try testing.expectEqual(want[0], std.mem.readInt(i32, buf[at..][0..4], .little));
                try testing.expectEqual(want[1], std.mem.readInt(u32, buf[at + 4 ..][0..4], .little));
                at += 16 + std.mem.readInt(u32, buf[at + 12 ..][0..4], .little);
            }
            try testing.expectEqual(n, @as(isize, @intCast(at)));
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "inotify: the watches of an instance are gone with its last descriptor" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "w", .default_dir);
            const first: usize = @intCast(sys(.inotify_init1, nonblock, 0, 0));
            try testing.expectEqual(1, sys(.inotify_add_watch, first, @intFromPtr("/w"), in_create));
            _ = sys(.close, first, 0, 0);
            const fd: usize = @intCast(sys(.inotify_init1, nonblock, 0, 0));
            defer _ = sys(.close, fd, 0, 0);
            try env.dir.writeFile(env.io, .{ .sub_path = "w/a", .data = "" });
            var buf: [256]u8 = undefined;
            try testing.expectEqual(errno(.AGAIN), sys(.read, fd, @intFromPtr(&buf), buf.len));
            try testing.expectEqual(errno(.INVAL), sys(.inotify_rm_watch, fd, 1, 0));
        }
    };
    try tardis.check(gpa, S.body, quiet);
}
