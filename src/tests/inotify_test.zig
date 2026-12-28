//! `inotify` in system-call mode against the Linux kernel's (plan5.md item
//! 30), and what it is for: a watcher that loses events.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;
const s = std.time.ns_per_s;

const supported = tardis.syscall_mode_supported;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, 0));
}

fn errno(comptime e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

const nonblock = 0o4000;
const in = struct {
    const access = 0x1;
    const modify = 0x2;
    const attrib = 0x4;
    const close_write = 0x8;
    const open = 0x20;
    const moved_from = 0x40;
    const moved_to = 0x80;
    const create = 0x100;
    const delete = 0x200;
    const delete_self = 0x400;
    const move_self = 0x800;
    const all = 0xfff;
    const overflow = 0x4000;
    const ignored = 0x8000;
    const isdir = 0x4000_0000;
};

// --- random calls, here and on the kernel ------------------------------------------

const Kind = enum { open, close, read, write, list, ftruncate, truncate, unlink, rmdir, mkdir, rename, link, chmod, fchmod, watch, unwatch, events, waiting, dup };
const Op = struct { kind: Kind, x: u8, y: u8, how: u32 };
const Result = struct { rc: isize = 0, digest: u64 = 0 };

const names = [_][]const u8{ "a", "b", "c", "d", "e", "d/a", "d/b", "e/a", "e/a-longer-name-x", "e/f", "." };
const files_open = 4;
const ops_max = 60;

fn generate(seed: u64, ops: []Op) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const heavy = [_]Kind{ .open, .open, .close, .rename, .rename, .unlink, .watch, .watch, .events, .events, .write, .mkdir };
    for (ops, 0..) |*op, i| {
        const n = r.uintLessThan(usize, heavy.len + std.enums.values(Kind).len);
        op.* = .{
            .kind = if (i < 2) .mkdir else if (i < 4) .watch else if (n < heavy.len) heavy[n] else std.enums.values(Kind)[n - heavy.len],
            .x = if (i < 2) @intCast(3 + i) else r.uintLessThan(u8, names.len),
            .y = r.uintLessThan(u8, names.len),
            .how = r.int(u32),
        };
    }
}

const World = struct {
    root: []const u8,
    paths: [2][128]u8 = undefined,
    fds: [files_open]?usize = @splat(null),
    notify: [2]usize = undefined,
    /// Cookies in the order they were seen.
    cookies: [64]u32 = undefined,
    cookies_len: usize = 0,

    fn path(w: *World, which: usize, name: u8) usize {
        return @intFromPtr((std.fmt.bufPrintSentinel(&w.paths[which], "{s}/{s}", .{ w.root, names[name] }, 0) catch unreachable).ptr);
    }

    /// The events in `bytes`, with their cookies counted from 1.
    fn digest(w: *World, bytes: []u8) u64 {
        var at: usize = 0;
        while (at < bytes.len) {
            const cookie = std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little);
            if (cookie != 0) {
                const known = std.mem.findScalar(u32, w.cookies[0..w.cookies_len], cookie) orelse blk: {
                    w.cookies[w.cookies_len] = cookie;
                    w.cookies_len += 1;
                    break :blk w.cookies_len - 1;
                };
                std.mem.writeInt(u32, bytes[at + 8 ..][0..4], @intCast(known + 1), .little);
            }
            at += 16 + std.mem.readInt(u32, bytes[at + 12 ..][0..4], .little);
        }
        return std.hash.Wyhash.hash(0, bytes);
    }
};

fn run(root: []const u8, ops: []const Op, out: []Result, verbose: bool) void {
    var w: World = .{ .root = root };
    for (&w.notify) |*n| n.* = @intCast(sys(.inotify_init1, nonblock, 0, 0));
    for (ops, out) |op, *res| {
        res.* = .{};
        step(&w, op, res, verbose);
    }
    for (w.notify) |n| _ = sys(.close, n, 0, 0);
    for (w.fds) |fd| if (fd) |f| {
        _ = sys(.close, f, 0, 0);
    };
}

fn step(w: *World, op: Op, res: *Result, verbose: bool) void {
    var buf: [8192]u8 = undefined;
    const slot = op.how % files_open;
    const n = w.notify[(op.how >> 8) % 2];
    // What Linux says of a change of `.` itself is not what this compares.
    const dot = names[op.x][0] == '.' or (names[op.y][0] == '.' and (op.kind == .rename or op.kind == .link));
    switch (op.kind) {
        .unlink, .rmdir, .mkdir, .rename, .link, .truncate => if (dot) return,
        else => {},
    }
    switch (op.kind) {
        .open => {
            if (w.fds[slot] != null) return;
            const flags = [_]usize{ 0, 1, 2, 0o101, 0o102, 0o1101, 0o1001, 0o1102, 0o201 | 0o100, 0o200000, 0o1000, 0o10000000, 0o2001 };
            const flag = flags[(op.how >> 4) % flags.len];
            if (dot and flag & 0o100 != 0) return;
            const rc = sys(.open, w.path(0, op.x), flag, 0o644);
            res.rc = @min(rc, 0);
            if (rc >= 0) w.fds[slot] = @intCast(rc);
        },
        .dup => {
            const other = (op.how >> 4) % files_open;
            if (w.fds[slot] == null or w.fds[other] != null) return;
            w.fds[other] = @intCast(sys(.dup, w.fds[slot].?, 0, 0));
        },
        .close => if (w.fds[slot]) |fd| {
            res.rc = sys(.close, fd, 0, 0);
            w.fds[slot] = null;
        },
        .read => if (w.fds[slot]) |fd| {
            res.rc = sys(.read, fd, @intFromPtr(&buf), 5);
        },
        .write => if (w.fds[slot]) |fd| {
            res.rc = sys(.write, fd, @intFromPtr("hello"), (op.how >> 4) % 6);
        },
        .list => if (w.fds[slot]) |fd| {
            res.rc = @min(sys(.getdents64, fd, @intFromPtr(&buf), buf.len), 1);
        },
        .ftruncate => if (w.fds[slot]) |fd| {
            res.rc = sys(.ftruncate, fd, op.how >> 28, 0);
        },
        .truncate => res.rc = sys(.truncate, w.path(0, op.x), op.how >> 28, 0),
        .unlink => res.rc = sys(.unlink, w.path(0, op.x), 0, 0),
        .rmdir => res.rc = sys(.rmdir, w.path(0, op.x), 0, 0),
        .mkdir => res.rc = sys(.mkdir, w.path(0, op.x), 0o755, 0),
        .rename => res.rc = sys(.rename, w.path(0, op.x), w.path(1, op.y), 0),
        .link => res.rc = sys(.link, w.path(0, op.x), w.path(1, op.y), 0),
        .chmod => res.rc = sys(.chmod, w.path(0, op.x), if (op.how & 16 == 0) 0o755 else 0o700, 0),
        .fchmod => if (w.fds[slot]) |fd| {
            res.rc = sys(.fchmod, fd, 0o755, 0);
        },
        .watch => {
            const masks = [_]u32{
                in.all,                            in.all,                                   in.all,               in.all,              in.all | 0x400_0000,
                in.create | in.delete,             in.moved_from | in.moved_to,              in.all | 0x8000_0000, in.all | 0x100_0000, in.modify | 0x2000_0000,
                in.close_write | 0x1000_0000,      in.delete_self | in.move_self,            0,                    0x800_0000,          0x3000_0001,
                in.open | in.access | 0x2000_0000, in.attrib | in.delete_self | 0x8000_0000, 0x100_0000,
            };
            res.rc = sys(.inotify_add_watch, n, w.path(0, op.x), masks[(op.how >> 12) % masks.len]);
        },
        .unwatch => res.rc = sys(.inotify_rm_watch, n, 1 + (op.how >> 12) % 8, 0),
        .events => {
            const size: usize = switch ((op.how >> 16) % 6) {
                0 => 16,
                1 => 40,
                2 => 100,
                else => buf.len,
            };
            res.rc = sys(.read, n, @intFromPtr(&buf), size);
            if (res.rc > 0) {
                const got = buf[0..@intCast(res.rc)];
                res.digest = w.digest(got);
                if (verbose) show(got);
            }
        },
        .waiting => {
            var bytes: i32 = -1;
            res.rc = sys(.ioctl, n, 0x541B, @intFromPtr(&bytes));
            var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(n), .events = 0x7f, .revents = 0 };
            _ = sys(.poll, @intFromPtr(&p), 1, 0);
            res.digest = @as(u64, @intCast(bytes)) << 16 | @as(u16, @bitCast(p.revents));
        },
    }
}

fn show(bytes: []const u8) void {
    var at: usize = 0;
    while (at < bytes.len) {
        const len = std.mem.readInt(u32, bytes[at + 12 ..][0..4], .little);
        std.debug.print("    wd {d} mask 0x{x} cookie {d} {s}\n", .{ std.mem.readInt(i32, bytes[at..][0..4], .little), std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little), std.mem.readInt(u32, bytes[at + 8 ..][0..4], .little), std.mem.sliceTo(bytes[at + 16 ..][0..len], 0) });
        at += 16 + len;
    }
}

const no_faults: tardis.FaultOptions = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0 };

const sequences = 1500;
const Record = struct { ran: bool = false, seed: u64 = 0, results: [ops_max]Result = undefined };
var records: []Record = undefined;

fn simulated(env: *Env) !void {
    if (env.iteration >= records.len) return;
    const record = &records[env.iteration];
    _ = sys(.mkdir, @intFromPtr("/w"), 0o755, 0);
    var ops: [ops_max]Op = undefined;
    generate(record.seed, &ops);
    var out: [ops_max]Result = undefined;
    run("/w", &ops, &out, false);
    record.results = out;
    record.ran = true;
}

/// Empties and removes the directory of one sequence, which holds only
/// what `names` can name.
/// Removes the directory `path` and what a sequence can have left below it:
/// a rename may have put any name under any other.
fn cleanUp(path: []const u8) void {
    var buf: [200]u8 = undefined;
    for ([_][]const u8{ "a", "b", "c", "d", "e", "f", "a-longer-name-x" }) |name| {
        const p = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ path, name }, 0) catch return;
        if (sys(.unlink, @intFromPtr(p.ptr), 0, 0) == -21) cleanUp(p);
    }
    const p = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return;
    _ = sys(.rmdir, @intFromPtr(p.ptr), 0, 0);
}

test "inotify: random calls give the events the Linux kernel gives" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    records = try gpa.alloc(Record, sequences);
    defer gpa.free(records);
    var prng: std.Random.DefaultPrng = .init(0x1f07);
    for (records) |*r| r.* = .{ .seed = prng.random().int(u64) };
    try tardis.check(gpa, simulated, .{ .iterations = sequences, .mode = .syscalls, .faults = no_faults, .swarm = false, .shrink = false, .leak_check = false, .personas = &.{.linux_ext4}, .determinism_check_every = 0, .report = false });

    var ops: [ops_max]Op = undefined;
    var real: [ops_max]Result = undefined;
    var compared: usize = 0;
    var different: usize = 0;
    var with_events: usize = 0;
    for (records, 0..) |*record, i| {
        if (!record.ran) continue;
        compared += 1;
        generate(record.seed, &ops);
        var buf: [64]u8 = undefined;
        const root = try std.fmt.bufPrintSentinel(&buf, "/tmp/tardis-inotify-{d}-{d}", .{ sys(.getpid, 0, 0, 0), i }, 0);
        if (sys(.mkdir, @intFromPtr(root.ptr), 0o755, 0) != 0) return error.SkipZigTest;
        run(root, &ops, &real, false);
        cleanUp(root);
        for (&real, &record.results, &ops, 0..) |want, got, op, k| {
            if (op.kind == .events and want.rc > 0) with_events += 1;
            if (std.meta.eql(want, got)) continue;
            different += 1;
            if (different > 3) break;
            std.debug.print("sequence {d}, call {d}: the kernel gave {any}, the simulator {any}\n", .{ i, k, want, got });
            for (ops[0 .. k + 1], real[0 .. k + 1]) |o, r| std.debug.print("  {s} {s} {s} how 0x{x} -> {d}\n", .{ @tagName(o.kind), names[o.x], names[o.y], o.how, r.rc });
            std.debug.print("the kernel:\n", .{});
            _ = sys(.mkdir, @intFromPtr(root.ptr), 0o755, 0);
            run(root, ops[0 .. k + 1], real[0 .. k + 1], true);
            cleanUp(root);
            break;
        }
    }
    try testing.expect(compared == sequences);
    try testing.expect(with_events > compared / 4);
    if (different > 0) {
        std.debug.print("{d} of {d} differ\n", .{ different, compared });
        return error.SimulatorDisagreesWithKernel;
    }
}

// --- waiting, and what is lost -----------------------------------------------------

const quiet: tardis.Options = .{ .iterations = 200, .mode = .syscalls, .faults = no_faults, .report = false };

fn makesLate(env: *Env) void {
    env.io.sleep(.fromSeconds(1), .awake) catch return;
    env.dir.writeFile(env.io, .{ .sub_path = "w/new", .data = "x" }) catch return;
}

test "inotify: a read, a poll and an epoll wait for the first event" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "w", .default_dir);
            const fd: usize = @intCast(sys(.inotify_init1, 0, 0, 0));
            defer _ = sys(.close, fd, 0, 0);
            try testing.expectEqual(@as(isize, 1), sys(.inotify_add_watch, fd, @intFromPtr("/w"), in.create | in.close_write));
            var other = env.io.async(makesLate, .{env});
            defer other.await(env.io);
            var event: [12]u8 = @splat(0);
            event[0] = 1;
            const set: usize = @intCast(sys(.epoll_create1, 0, 0, 0));
            defer _ = sys(.close, set, 0, 0);
            switch (try env.fuzz(u8) % 3) {
                0 => {},
                1 => {
                    var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(fd), .events = 1, .revents = 0 };
                    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&p), 1, @bitCast(@as(isize, -1))));
                },
                else => {
                    try testing.expectEqual(@as(isize, 0), @as(isize, @bitCast(linux.syscall4(.epoll_ctl, set, 1, fd, @intFromPtr(&event)))));
                    try testing.expectEqual(@as(isize, 1), @as(isize, @bitCast(linux.syscall4(.epoll_wait, set, @intFromPtr(&event), 1, @bitCast(@as(isize, -1))))));
                },
            }
            var buf: [256]u8 = undefined;
            const n = sys(.read, fd, @intFromPtr(&buf), buf.len);
            try testing.expect(n >= 32 and env.nowNs() >= s);
            try testing.expectEqualStrings("new", std.mem.sliceTo(buf[16..32], 0));
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

/// Keeps count of the files in `/w` by its events alone. `careful`: when the
/// queue has overflown it counts them again.
fn counts(env: *Env, careful: bool) !void {
    const io = env.io;
    try env.dir.createDir(io, "w", .default_dir);
    env.setResourceLimits(.{ .watch_events = 4 });
    const fd: usize = @intCast(sys(.inotify_init1, nonblock, 0, 0));
    defer _ = sys(.close, fd, 0, 0);
    _ = sys(.inotify_add_watch, fd, @intFromPtr("/w"), in.create);
    const made = 1 + try env.fuzz(u8) % 8;
    var count: usize = 0;
    var name: [8]u8 = undefined;
    for (0..made) |i| {
        try env.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "w/{d}", .{i}), .data = "" });
    }
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = sys(.read, fd, @intFromPtr(&buf), buf.len);
        if (n <= 0) break;
        var at: usize = 0;
        while (at < n) : (at += 16 + std.mem.readInt(u32, buf[at + 12 ..][0..4], .little)) {
            const mask = std.mem.readInt(u32, buf[at + 4 ..][0..4], .little);
            if (mask & in.create != 0) count += 1;
            if (mask & in.overflow != 0 and careful) count = made;
        }
    }
    try env.always("every file is counted", count == made);
}

test "inotify: a watcher that ignores a full queue is caught, one that looks again is not" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn careless(env: *Env) !void {
            try counts(env, false);
        }
        fn careful(env: *Env) !void {
            try counts(env, true);
        }
    };
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, S.careless, quiet));
    try tardis.check(gpa, S.careful, quiet);
}

fn makesBelow(env: *Env) void {
    env.dir.createDir(env.io, "w/sub", .default_dir) catch return;
    env.dir.writeFile(env.io, .{ .sub_path = "w/sub/file", .data = "" }) catch return;
}

/// Watches a tree: a directory that appears gets a watch of its own.
/// `careful`: and is listed after that, for what was made before it.
fn watchesTree(env: *Env, careful: bool) !void {
    try env.dir.createDir(env.io, "w", .default_dir);
    const fd: usize = @intCast(sys(.inotify_init1, 0, 0, 0));
    defer _ = sys(.close, fd, 0, 0);
    _ = sys(.inotify_add_watch, fd, @intFromPtr("/w"), in.create);
    var other = env.io.async(makesBelow, .{env});
    defer other.await(env.io);
    var buf: [1024]u8 = undefined;
    _ = sys(.read, fd, @intFromPtr(&buf), buf.len);
    _ = sys(.inotify_add_watch, fd, @intFromPtr("/w/sub"), in.create);
    var found = careful and if (env.dir.access(env.io, "w/sub/file", .{})) |_| true else |_| false;
    if (!found) {
        var p = extern struct { fd: i32, events: i16, revents: i16 }{ .fd = @intCast(fd), .events = 1, .revents = 0 };
        found = sys(.poll, @intFromPtr(&p), 1, 5000) == 1;
    }
    try env.always("the file is found", found);
}

test "inotify: a file made before its new directory is watched is caught" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn careless(env: *Env) !void {
            try watchesTree(env, false);
        }
        fn careful(env: *Env) !void {
            try watchesTree(env, true);
        }
    };
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, S.careless, quiet));
    try tardis.check(gpa, S.careful, quiet);
}

test "inotify: limits, wrong calls and a crash" {
    if (!supported) return error.SkipZigTest;
    const S = struct {
        fn body(env: *Env) !void {
            try env.dir.createDir(env.io, "w", .default_dir);
            const fd: usize = @intCast(sys(.inotify_init, 0, 0, 0));
            const root = @intFromPtr("/");
            const w = @intFromPtr("/w");
            try testing.expectEqual(errno(.INVAL), sys(.inotify_init1, 1, 0, 0));
            try testing.expectEqual(errno(.INVAL), sys(.inotify_add_watch, 99, w, 0));
            try testing.expectEqual(errno(.BADF), sys(.inotify_add_watch, 99, w, 1));
            try testing.expectEqual(errno(.NOENT), sys(.inotify_add_watch, fd, @intFromPtr("/no"), 1));
            try testing.expectEqual(errno(.BADF), sys(.write, fd, w, 1));
            try testing.expectEqual(@as(isize, 0), sys(.fcntl, fd, 3, 0));
            env.setResourceLimits(.{ .watches = 1 });
            try testing.expectEqual(@as(isize, 1), sys(.inotify_add_watch, fd, w, 1));
            try testing.expectEqual(@as(isize, 1), sys(.inotify_add_watch, fd, w, 2));
            try testing.expectEqual(errno(.NOSPC), sys(.inotify_add_watch, fd, root, 2));
            try testing.expectEqual(errno(.INVAL), sys(.inotify_rm_watch, fd, 7, 0));
            const file: usize = @intCast(sys(.open, @intFromPtr("/w/f"), 0o102, 0o644));
            try testing.expectEqual(errno(.INVAL), sys(.inotify_add_watch, file, w, 1));
            try testing.expectEqual(errno(.INVAL), sys(.inotify_rm_watch, file, 1, 0));
            _ = sys(.close, file, 0, 0);
            try env.crashAndReboot(.power_loss);
            try testing.expectEqual(errno(.BADF), sys(.inotify_rm_watch, fd, 1, 0));
            try testing.expect(sys(.inotify_init, 0, 0, 0) >= 0);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

fn tooMany(env: *Env) !void {
    // More than a queue has room for: it keeps to that.
    env.setResourceLimits(.{ .watch_events = 40_000 });
    _ = sys(.mkdir, @intFromPtr("/w"), 0o755, 0);
    const fd: usize = @intCast(sys(.inotify_init1, 0o4000, 0, 0));
    try testing.expectEqual(1, sys(.inotify_add_watch, fd, @intFromPtr("/w"), 0xfff));
    const x: [96]u8 = @splat('x');
    const long: []const u8 = "/w/" ++ x ++ "\x00";
    _ = sys(.creat, @intFromPtr(long.ptr), 0o644, 0);
    for (0..9000) |_| _ = sys(.close, @intCast(sys(.open, @intFromPtr(long.ptr), 0, 0)), 0, 0);
    var waiting: i32 = 0;
    try testing.expectEqual(0, sys(.ioctl, fd, 0x541B, @intFromPtr(&waiting)));
    // As many events, and the one that says that more were lost.
    try testing.expectEqual(16_384 * (16 + 112) + 16, waiting);
}

test "inotify: a limit on events above what a queue holds is the queue's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, tooMany, .{ .iterations = 1, .leak_check = false, .mode = .syscalls, .faults = no_faults, .determinism_check_every = 0 });
}

fn readsNothing(env: *Env) !void {
    _ = env;
    _ = sys(.creat, @intFromPtr("/empty"), 0o644, 0);
    const file: usize = @intCast(sys(.open, @intFromPtr("/empty"), 0, 0));
    const fd: usize = @intCast(sys(.inotify_init1, 0o4000, 0, 0));
    try testing.expectEqual(1, sys(.inotify_add_watch, fd, @intFromPtr("/empty"), 0xfff));
    var to: [8]u8 = undefined;
    var got: [64]u8 = undefined;
    try testing.expectEqual(0, sys(.read, file, @intFromPtr(&to), to.len));
    try testing.expectEqual(-11, sys(.read, fd, @intFromPtr(&got), got.len));
    // Linux tells of a `readv` that finds nothing, and not of such a `read`.
    const iov: std.posix.iovec = .{ .base = &to, .len = to.len };
    try testing.expectEqual(0, sys(.readv, file, @intFromPtr(&iov), 1));
    // No offset is below 0, also for no vectors.
    try testing.expectEqual(errno(.INVAL), @as(isize, @bitCast(linux.syscall4(.preadv, file, 0, 0, std.math.maxInt(usize)))));
    try testing.expectEqual(16, sys(.read, fd, @intFromPtr(&got), got.len));
    try testing.expectEqual(1, std.mem.readInt(u32, got[4..8], .little));
}

test "inotify: a readv of nothing is told" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, readsNothing, .{ .iterations = 1, .leak_check = false, .mode = .syscalls, .faults = no_faults });
}
