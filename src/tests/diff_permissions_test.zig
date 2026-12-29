//! Differential test of owners and permission bits (`Options.permissions`,
//! revision 212): the same random operations on the simulated filesystem
//! and on the host's Linux filesystem, by an ordinary user; run as root,
//! also by three users in turn (`setfsuid`, which is one thread's). Root is
//! one of the three if it has the right to pass over permission bits; the
//! rights to change user, group and owner are enough for the rest. What an
//! operation gives, the error it fails with, and the owner and bits of
//! what it leaves are compared.

const std = @import("std");
const builtin = @import("builtin");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const linux = std.os.linux;

const names = [_][]const u8{ "a", "b", "d", "d/x", "d/y", "d/e", "d/e/z" };

/// What links lead to: from within `d`, the last two may be directories.
const targets = [_][]const u8{ "a", "d", "e", "x" };

const modes = [_]u32{
    0,      0o100,  0o200,  0o300,  0o400,  0o500,  0o600,  0o700,
    0o644,  0o755,  0o777,  0o666,  0o070,  0o007,  0o050,  0o005,
    0o710,  0o1777, 0o1770, 0o2775, 0o2755, 0o4755, 0o6777, 0o2664,
    0o4777, 0o2777,
};

const Kind = enum {
    write,
    create_new,
    read,
    append,
    set_length,
    delete,
    make_dir,
    make_path,
    delete_dir,
    rename,
    hard_link,
    sym_link,
    read_link,
    stat,
    access,
    open_dir,
    list,
    chmod,
    fchmod,
    chown,
    become,
};

const Op = struct { kind: Kind, name: []const u8, other: []const u8, mode: u32, bits: u3, gid: ?u32, uid: ?u32 };

const Result = struct {
    err: ?[]const u8 = null,
    a: u64 = 0,

    fn eql(x: Result, y: Result) bool {
        if (x.err == null or y.err == null) return x.err == null and y.err == null and x.a == y.a;
        return std.mem.eql(u8, x.err.?, y.err.?);
    }
};

fn failed(e: anyerror) Result {
    return .{ .err = @errorName(e) };
}

fn apply(io: Io, dir: Io.Dir, op: Op) Result {
    const mode: Io.File.Permissions = .fromMode(op.mode);
    switch (op.kind) {
        .write => {
            const f = dir.createFile(io, op.name, .{ .permissions = mode }) catch |e| return failed(e);
            defer f.close(io);
            f.writePositionalAll(io, "hello", 0) catch |e| return failed(e);
        },
        .create_new => {
            const f = dir.createFile(io, op.name, .{ .permissions = mode, .exclusive = true, .read = true }) catch |e| return failed(e);
            f.close(io);
        },
        .read => {
            var buf: [32]u8 = undefined;
            const got = dir.readFile(io, op.name, &buf) catch |e| return failed(e);
            return .{ .a = got.len };
        },
        .append => {
            const f = dir.openFile(io, op.name, .{ .mode = if (op.bits & 1 == 0) .write_only else .read_write }) catch |e| return failed(e);
            defer f.close(io);
            f.writePositionalAll(io, "x", 7) catch |e| return failed(e);
        },
        .set_length => {
            const f = dir.openFile(io, op.name, .{ .mode = .write_only }) catch |e| return failed(e);
            defer f.close(io);
            f.setLength(io, op.bits) catch |e| return failed(e);
        },
        .delete => dir.deleteFile(io, op.name) catch |e| return failed(e),
        .make_dir => dir.createDir(io, op.name, mode) catch |e| return failed(e),
        .make_path => _ = dir.createDirPathStatus(io, op.name, mode) catch |e| return failed(e),
        .delete_dir => dir.deleteDir(io, op.name) catch |e| return failed(e),
        .rename => dir.rename(op.name, dir, op.other, io) catch |e| return failed(e),
        .hard_link => dir.hardLink(op.name, dir, op.other, io, .{}) catch |e| return failed(e),
        .sym_link => dir.symLink(io, targets[op.bits % targets.len], op.name, .{}) catch |e| return failed(e),
        .read_link => {
            var buf: [32]u8 = undefined;
            return .{ .a = dir.readLink(io, op.name, &buf) catch |e| return failed(e) };
        },
        .stat => {
            const st = dir.statFile(io, op.name, .{}) catch |e| return failed(e);
            return .{ .a = st.permissions.toMode() };
        },
        .access => dir.access(io, op.name, .{ .read = op.bits & 4 != 0, .write = op.bits & 2 != 0, .execute = op.bits & 1 != 0 }) catch |e| return failed(e),
        .open_dir => {
            const d = dir.openDir(io, op.name, .{}) catch |e| return failed(e);
            d.close(io);
        },
        .list => {
            const d = dir.openDir(io, op.name, .{ .iterate = true }) catch |e| return failed(e);
            defer d.close(io);
            var it = d.iterate();
            var n: u64 = 0;
            while (it.next(io) catch |e| return failed(e)) |_| n += 1;
            return .{ .a = n };
        },
        .chmod => dir.setFilePermissions(io, op.name, mode, .{}) catch |e| return failed(e),
        .fchmod => {
            const f = dir.openFile(io, op.name, .{}) catch |e| return failed(e);
            defer f.close(io);
            f.setPermissions(io, mode) catch |e| return failed(e);
        },
        // std's real `Io` has none yet (a panic).
        .chown => if (io.userdata == testing.io.userdata) return realChown(dir, op) else dir.setFileOwner(io, op.name, op.uid, op.gid, .{ .follow_symlinks = op.bits & 1 == 0 }) catch |e| return failed(e),
        .become => {},
    }
    return .{};
}

/// Whose files the calling thread makes and may use, for the real side.
fn realUser(uid: u32, gid: u32) void {
    // The group first: only root may set either.
    _ = linux.syscall1(.setfsuid, 0);
    _ = linux.syscall1(.setfsgid, gid);
    _ = linux.syscall1(.setfsuid, uid);
}

fn realChown(dir: Io.Dir, op: Op) Result {
    var path: [32]u8 = undefined;
    const flags: usize = if (op.bits & 1 == 0) 0 else linux.AT.SYMLINK_NOFOLLOW;
    const same = std.math.maxInt(u32);
    const rc = linux.syscall5(.fchownat, @as(u32, @bitCast(dir.handle)), @intFromPtr(zeroed(&path, op.name).ptr), op.uid orelse same, op.gid orelse same, flags);
    return switch (linux.errno(rc)) {
        .SUCCESS => .{},
        .ACCES => failed(error.AccessDenied),
        .PERM => failed(error.PermissionDenied),
        .NOENT, .NOTDIR => failed(error.FileNotFound),
        .LOOP => failed(error.SymLinkLoop),
        else => failed(error.Unexpected),
    };
}

fn zeroed(buf: *[32]u8, name: []const u8) [:0]const u8 {
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

fn realAttrs(dir: Io.Dir, name: []const u8) ?tardis.FileAttrs {
    var path: [32]u8 = undefined;
    const z = zeroed(&path, name);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir.handle, z, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &st)) != .SUCCESS) return null;
    return .{ .mode = @truncate(st.mode), .uid = st.uid, .gid = st.gid };
}

fn simAttrs(env: *Env, name: []const u8) ?tardis.FileAttrs {
    const v = env.sim.vfs;
    return v.inodes[v.lookupEx(0, name, false) catch return null].attrs;
}

/// Opens every directory below `dir` up again, so that it can be deleted.
/// Root makes them its own first: it may not have the right to open others'.
fn unlock(io: Io, dir: Io.Dir) void {
    for ([_][]const u8{ "a", "b", "d", "x", "y", "e", "z" }) |name| {
        const st = dir.statFile(io, name, .{ .follow_symlinks = false }) catch continue;
        if (st.kind != .directory) continue;
        if (several) _ = realChown(dir, .{ .kind = .chown, .name = name, .other = name, .mode = 0, .bits = 1, .uid = 0, .gid = 0 });
        dir.setFilePermissions(io, name, .fromMode(0o700), .{}) catch continue;
        const d = dir.openDir(io, name, .{}) catch continue;
        defer d.close(io);
        unlock(io, d);
    }
}

var real_root: Io.Dir = undefined;
var me: tardis.User = .{};
var several = false;
/// Whether root is one of the several users.
var root_too = false;
var sequences: u32 = 0;
var operations: u32 = 0;
var refused: u32 = 0;
var mismatches: u32 = 0;

fn body(env: *Env) !void {
    var prng: std.Random.DefaultPrng = .init(env.seed);
    const random = prng.random();
    const io = testing.io;
    var buf: [24]u8 = undefined;
    const sub = try std.fmt.bufPrint(&buf, "s{d}", .{sequences});
    sequences += 1;
    try real_root.createDir(io, sub, .default_dir);
    // `iterate`: bits cannot be set on a handle that only names a path.
    const real = try real_root.openDir(io, sub, .{ .iterate = true });
    defer real.close(io);
    var user = me;
    if (several and !root_too) {
        user.uid = 1001;
        user.gid = 1001;
    }
    defer {
        if (several) realUser(0, 0);
        unlock(io, real);
        real_root.deleteTree(io, sub) catch {};
    }
    env.setUser(user);
    const top: tardis.FileAttrs = .{ .mode = if (several) 0o777 else 0o755, .uid = me.uid, .gid = me.gid };
    try env.setFileAttrs("/", top);
    if (several) try real.setPermissions(io, .fromMode(0o777));
    // A directory they share, as `/tmp` is or a group's: its rules are
    // seldom met by chance.
    if (several and random.boolean()) {
        const mode = ([_]u12{ 0o1777, 0o2777, 0o3777, 0o1770, 0o777 })[random.uintLessThan(usize, 5)];
        const owner = ([_]u32{ 0, 1001, 1002, 1004 })[random.uintLessThan(usize, 4)];
        try env.dir.createDir(env.io, "d", .default_dir);
        try env.setFileAttrs("/d", .{ .mode = mode, .uid = owner, .gid = owner });
        // The bits first: a group that is not root's own would cost one.
        try real.createDir(io, "d", .default_dir);
        try real.setFilePermissions(io, "d", .fromMode(mode), .{});
        const given = realChown(real, .{ .kind = .chown, .name = "d", .other = "d", .mode = 0, .bits = 0, .uid = owner, .gid = owner });
        try testing.expectEqual(null, given.err);
    }

    var log: [48]Op = undefined;
    for (0..log.len) |step| {
        const op: Op = .{
            .kind = random.enumValue(Kind),
            .name = names[random.uintLessThan(usize, names.len)],
            .other = names[random.uintLessThan(usize, names.len)],
            .mode = modes[random.uintLessThan(usize, modes.len)],
            .bits = random.int(u3),
            .uid = switch (random.uintLessThan(u8, 4)) {
                0 => user.uid,
                1 => 1001,
                else => null,
            },
            .gid = switch (random.uintLessThan(u8, 4)) {
                0 => user.gid,
                1 => user.groups[0],
                2 => 1002,
                else => null,
            },
        };
        log[step] = op;
        // A directory into itself, as `diff_fs_test.zig` says.
        if (op.kind == .rename and std.mem.indexOfScalar(u8, op.other, '/') != null) {
            const depth = std.mem.count(u8, op.name, "/");
            if (depth < std.mem.count(u8, op.other, "/")) continue;
        }
        // `access` asks for the real user, which `setfsuid` leaves alone.
        if (several and op.kind == .access) continue;
        if (op.kind == .become) {
            if (!several) continue;
            const id: u32 = switch (random.uintLessThan(u8, 3)) {
                0 => if (root_too) 0 else 1004,
                1 => 1001,
                else => 1002,
            };
            user.uid = id;
            user.gid = id;
            env.setUser(user);
            continue;
        }
        const sim_result = apply(env.io, env.dir, op);
        if (several) realUser(user.uid, user.gid);
        const real_result = apply(io, real, op);
        if (several) realUser(0, 0);
        operations += 1;
        if (sim_result.err) |e| refused += @intFromBool(std.mem.eql(u8, e, "AccessDenied") or std.mem.eql(u8, e, "PermissionDenied"));
        var same = sim_result.eql(real_result);
        if (!same and mismatches < 8) std.debug.print("diff_permissions: seed 0x{x} step {d}: {t} {s} (other {s}, mode 0{o}, bits {d}, owner {?d}:{?d}) by {d}: simulated {s} {o}, real {s} {o}\n", .{ env.seed, step, op.kind, op.name, op.other, op.mode, op.bits, op.uid, op.gid, user.uid, sim_result.err orelse "ok", sim_result.a, real_result.err orelse "ok", real_result.a });
        // What it left, as each user sees it, or does not: nobody but root
        // can always look.
        const alone = [_]u32{user.uid};
        const lookers: []const u32 = if (!several) &alone else if (root_too) &.{0} else &.{ 1001, 1002, 1004 };
        for (lookers) |id| {
            var looker = user;
            if (several) {
                looker.uid = id;
                looker.gid = id;
                realUser(id, id);
            }
            env.setUser(looker);
            defer {
                env.setUser(user);
                if (several) realUser(0, 0);
            }
            for (names) |name| {
                const r = realAttrs(real, name);
                const s = simAttrs(env, name);
                if (std.meta.eql(r, s)) continue;
                if (same and mismatches < 8) std.debug.print("diff_permissions: seed 0x{x} step {d}: {t} {s} (other {s}, mode 0{o}, bits {d}, owner {?d}:{?d}) by {d} leaves {s}, as {d} sees it, {any}, real {any}\n", .{ env.seed, step, op.kind, op.name, op.other, op.mode, op.bits, op.uid, op.gid, user.uid, name, looker.uid, s, r });
                same = false;
            }
        }
        if (same) continue;
        if (mismatches == 0) for (log[0..step], 0..) |o, i| std.debug.print("  {d}: {t} {s} -> {s} 0{o} bits {d} {?d}:{?d}\n", .{ i, o.kind, o.name, o.other, o.mode, o.bits, o.uid, o.gid });
        mismatches += 1;
        return;
    }
}

fn hostSays(comptime what: []const u8, value: u8) bool {
    var buf: [8]u8 = undefined;
    const got = Io.Dir.cwd().readFile(testing.io, "/proc/sys/fs/protected_" ++ what, &buf) catch return false;
    return got.len > 0 and got[0] == value;
}

/// Whether the thread has `CAP_DAC_OVERRIDE` in effect.
fn passesOverBits() bool {
    var header = [2]u32{ 0x2008_0522, 0 };
    var sets: [6]u32 = @splat(0);
    if (linux.errno(linux.syscall2(.capget, @intFromPtr(&header), @intFromPtr(&sets))) != .SUCCESS) return false;
    return sets[0] & 1 << 1 != 0;
}

test "diff_permissions: owners and permission bits agree with Linux on random operation sequences" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    if (tardis.security_by_default) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    real_root = tmp.dir;
    // The kernel's umask is the process's: this test's for its time.
    const umask = linux.syscall1(.umask, 0o022);
    defer _ = linux.syscall1(.umask, umask);
    me = .{ .uid = linux.geteuid(), .gid = linux.getegid() };
    var groups: [64]u32 = undefined;
    const n = linux.syscall2(.getgroups, groups.len, @intFromPtr(&groups));
    if (linux.errno(n) == .SUCCESS) for (groups[0..n]) |g| {
        if (g == me.gid or g == 1002) continue;
        me.groups[0] = g;
        break;
    };
    several = me.uid == 0;
    if (several) {
        // The model has the rules for links and shared directories as
        // distributions set them; the kernel's own default is none.
        if (!hostSays("symlinks", '1') or !hostSays("hardlinks", '1') or !hostSays("regular", '2')) {
            std.debug.print("diff_permissions: /proc/sys/fs/protected_* are not 1, 1 and 2: users not compared\n", .{});
            return error.SkipZigTest;
        }
        // `setfsuid` leaves the thread's other groups, root's own among
        // them: one that all users are in, instead.
        me.groups = (tardis.User{}).groups;
        const shared = [1]u32{1003};
        me.groups[0] = shared[0];
        if (linux.errno(linux.syscall2(.setgroups, shared.len, @intFromPtr(&shared))) != .SUCCESS) return error.SkipZigTest;
        root_too = passesOverBits();
    }
    sequences = 0;
    operations = 0;
    refused = 0;
    mismatches = 0;
    try tardis.check(testing.allocator, body, .{
        .iterations = 3000,
        .personas = &.{.linux_ext4},
        .permissions = true,
        // The body calls the real filesystem, which is the point.
        .trap_syscalls = false,
        .faults = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0, .io_latency_min_ns = 0, .io_latency_max_ns = 0, .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 },
        .limits = .{ .fiber_stack_bytes = 4 << 20, .tasks_max = 4 },
        .determinism_check_every = 0,
        .warm_restore = false,
    });
    if (mismatches != 0) {
        std.debug.print("diff_permissions: {d} of {d} sequences disagreed ({d} operations compared)\n", .{ mismatches, sequences, operations });
        return error.ModelDisagreesWithHost;
    }
    // The point is the refusals.
    try testing.expect(refused > operations / 20);
}
