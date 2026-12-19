//! Rules on operations (`Env.calls`, plan4.md R1, revision 177).

const std = @import("std");
const tardis = @import("../root.zig");
const testing = std.testing;

const opts: tardis.Options = .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } };

test "rules: a sync of a matching file fails once; other files and later syncs do not" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.dir.createDirPath(io, "data");
            env.calls().fail(.sync, .{ .path = "data/*.wal" }, error.InputOutput, .{ .times = 1 });
            var wal = try env.dir.createFile(io, "data/a.wal", .{});
            defer wal.close(io);
            var other = try env.dir.createFile(io, "data/a.txt", .{});
            defer other.close(io);
            try wal.writePositionalAll(io, "x", 0);
            try other.sync(io);
            try testing.expectError(error.InputOutput, wal.sync(io));
            try wal.sync(io);
        }
    }.run, opts);
}

test "rules: skip lets the first matches through, times bounds the rest" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var f = try env.dir.createFile(io, "conf", .{});
            f.close(io);
            env.calls().fail(.open, .{ .path = "conf" }, error.AccessDenied, .{ .skip = 1, .times = 2 });
            (try env.dir.openFile(io, "conf", .{})).close(io);
            try testing.expectError(error.AccessDenied, env.dir.openFile(io, "conf", .{}));
            try testing.expectError(error.AccessDenied, env.dir.openFile(io, "conf", .{}));
            (try env.dir.openFile(io, "conf", .{})).close(io);
        }
    }.run, opts);
}

test "rules: every matching rule counts; the first that is due acts" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var f = try env.dir.createFile(io, "f", .{});
            defer f.close(io);
            env.calls().fail(.write, .{}, error.NoSpaceLeft, .{ .skip = 1 });
            env.calls().fail(.write, .{}, error.InputOutput, .{ .skip = 1 });
            // Both skip the first write. From the second on both are due,
            // and only the first acts; the second counts all the same.
            try f.writePositionalAll(io, "a", 0);
            try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "a", 0));
            try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "a", 0));
            try testing.expectEqual(@as(u32, 3), env.sim.rules.rules[1].matched);
            try testing.expectEqual(@as(u32, 0), env.sim.rules.rules[1].acted);
        }
    }.run, opts);
}

test "rules: a delay waits in virtual time; a path reaches handles opened after the rule" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().delay(.sync, .{ .path = "slow" }, 5 * std.time.ns_per_ms, .{});
            var f = try env.dir.createFile(io, "slow", .{});
            defer f.close(io);
            // A path rule registered after a file was opened does not reach
            // its handle; this one was registered first.
            var late = try env.dir.createFile(io, "late", .{});
            defer late.close(io);
            env.calls().delay(.sync, .{ .path = "late" }, 7 * std.time.ns_per_ms, .{});
            const before = env.sim.now_ns;
            try f.sync(io);
            const waited = env.sim.now_ns - before;
            try testing.expect(waited >= 5 * std.time.ns_per_ms);
            const before_late = env.sim.now_ns;
            try late.sync(io);
            try testing.expect(env.sim.now_ns - before_late < 5 * std.time.ns_per_ms);
        }
    }.run, opts);
}

test "rules: a path matches as the persona compares names" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().fail(.create, .{ .path = "Logs/*.LOG" }, error.AccessDenied, .{});
            try env.dir.createDirPath(io, "logs");
            const r = env.dir.createFile(io, "logs/a.log", .{});
            if (env.persona == .windows_ntfs) {
                try testing.expectError(error.AccessDenied, r);
            } else {
                (try r).close(io);
            }
        }
    }.run, .{ .iterations = 2, .personas = &.{ .linux_ext4, .windows_ntfs } });
}

test "rules: a rule is forgotten at the end of its run, and until_reboot at a crash" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try testing.expectEqual(@as(u8, 0), env.sim.rules.len);
            env.calls().fail(.mkdir, .{}, error.AccessDenied, .{ .until_reboot = true });
            env.calls().fail(.delete, .{}, error.AccessDenied, .{});
            try testing.expectError(error.AccessDenied, env.dir.createDirPath(io, "d"));
            try env.crashAndReboot(.process_crash);
            try env.dir.createDirPath(io, "d");
            try testing.expectError(error.AccessDenied, env.dir.deleteDir(io, "d"));
        }
    }.run, opts);
}

test "rules: stat and rename are hooked, by the path the operation names" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.dir.createDirPath(io, "a/b");
            (try env.dir.createFile(io, "a/b/x", .{})).close(io);
            env.calls().fail(.stat, .{ .path = "a/**/x" }, error.AccessDenied, .{});
            env.calls().fail(.rename, .{ .path = "/a/b/x" }, error.AccessDenied, .{ .times = 1 });
            var sub = try env.dir.openDir(io, "a", .{});
            defer sub.close(io);
            try testing.expectError(error.AccessDenied, sub.statFile(io, "b/x", .{}));
            try testing.expectError(error.AccessDenied, sub.rename("b/../b/x", sub, "y", io));
            try sub.rename("b/x", sub, "y", io);
        }
    }.run, opts);
}

test "rules: a run with rules replays" {
    const body = struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().delay(.write, .{}, 1000, .{ .skip = 2 });
            var f = try env.dir.createFile(io, "r", .{});
            defer f.close(io);
            for (0..5) |i| try f.writePositionalAll(io, "z", i);
        }
    }.run;
    const a = try tardis.traceHash(testing.allocator, body, 11, .linux_ext4, opts);
    const b = try tardis.traceHash(testing.allocator, body, 11, .linux_ext4, opts);
    try testing.expectEqual(a, b);
}

test "rules: a directory's sync, and a rename by its destination" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().fail(.sync, .{ .path = "data" }, error.InputOutput, .{ .times = 1 });
            env.calls().fail(.rename, .{ .path = "data/manifest" }, error.AccessDenied, .{ .times = 1 });
            try env.dir.createDirPath(io, "data");
            (try env.dir.createFile(io, "data/tmp", .{})).close(io);
            try testing.expectError(error.AccessDenied, env.dir.rename("data/tmp", env.dir, "data/manifest", io));
            try env.dir.rename("data/tmp", env.dir, "data/manifest", io);
            var d = try env.dir.openDir(io, "data", .{});
            defer d.close(io);
            const as_file: std.Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
            try testing.expectError(error.InputOutput, as_file.sync(io));
        }
    }.run, opts);
}

test "rules: a node filter, and another node's crash leaves this node's handles their rules" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().fail(.mkdir, .{}, error.AccessDenied, .{ .until_reboot = true });
            env.calls().fail(.sync, .{ .path = "b" }, error.InputOutput, .{});
            env.calls().fail(.write, .{ .node = 1 }, error.NoSpaceLeft, .{});
            var b = try env.dir.createFile(io, "b", .{});
            defer b.close(io);
            try b.writePositionalAll(io, "x", 0); // the write rule is node 1's
            env.crashNode(1, .process_crash);
            // The mkdir rule is gone; the sync rule still reaches `b`, and a
            // rule added now does not reach it by path.
            try env.dir.createDirPath(io, "d");
            env.calls().fail(.sync, .{ .path = "**" }, error.NoSpaceLeft, .{});
            try testing.expectError(error.InputOutput, b.sync(io));
        }
    }.run, .{ .iterations = 3, .nodes = 2, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

test "rules: a short read and a short write move half, and a loop over them gets everything" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().short(.write, .{ .path = "f" }, .{ .times = 1 });
            env.calls().short(.read, .{ .path = "f" }, .{ .times = 1 });
            var f = try env.dir.createFile(io, "f", .{ .read = true });
            defer f.close(io);
            try testing.expectEqual(@as(usize, 3), try f.writePositional(io, &.{"abcdef"}, 0));
            try f.writePositionalAll(io, "def", 3);
            var buf: [6]u8 = undefined;
            try testing.expectEqual(@as(usize, 3), try f.readPositional(io, &.{&buf}, 0));
            try testing.expectEqual(@as(usize, 6), try f.readPositionalAll(io, &buf, 0));
            try testing.expectEqualStrings("abcdef", &buf);
        }
    }.run, opts);
}

var acts_seen: [64]u8 = undefined;

fn sometimes(env: *tardis.Env) !void {
    const io = env.io;
    env.calls().fail(.sync, .{}, error.InputOutput, .{ .chance_ppm = 500_000 });
    var f = try env.dir.createFile(io, "c", .{});
    defer f.close(io);
    var n: u8 = 0;
    for (0..8) |_| {
        if (f.sync(io)) |_| {} else |_| n += 1;
    }
    acts_seen[env.seed % 64] = n;
}

test "rules: a rule with a chance acts on some operations, by the seed, and replays" {
    @memset(&acts_seen, 0xFF);
    try tardis.check(testing.allocator, sometimes, .{ .iterations = 64, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .determinism_check_every = 1 });
    var some = false;
    var all_or_none = true;
    for (acts_seen) |n| {
        if (n == 0xFF) continue;
        if (n > 0) some = true;
        if (n != 0 and n != 8) all_or_none = false;
    }
    try testing.expect(some and !all_or_none);
}

fn withOtherRule(comptime other: bool) fn (*tardis.Env) anyerror!void {
    return struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            if (other) env.calls().delay(.sync, .{}, 1, .{ .chance_ppm = 500_000 });
            env.calls().fail(.sync, .{}, error.InputOutput, .{ .chance_ppm = 500_000 });
            var f = try env.dir.createFile(io, "c", .{});
            defer f.close(io);
            var pattern: u8 = 0;
            for (0..8) |i| {
                if (f.sync(io)) |_| {} else |_| pattern |= @as(u8, 1) << @intCast(i);
            }
            try env.always("pattern recorded", true);
            patterns[@intFromBool(other)] = pattern;
        }
    }.run;
}

var patterns: [2]u8 = .{ 0, 0 };

test "rules: another rule's draws do not move a rule's" {
    var o = opts;
    o.iterations = 1;
    for (1..9) |seed| {
        _ = try tardis.traceHash(testing.allocator, withOtherRule(false), seed, .linux_ext4, o);
        _ = try tardis.traceHash(testing.allocator, withOtherRule(true), seed, .linux_ext4, o);
        try testing.expectEqual(patterns[0], patterns[1]);
    }
}

var failures_total: u32 = 0;
var syncs_total: u32 = 0;

fn twice(env: *tardis.Env) !void {
    const io = env.io;
    // Two rules defined alike draw apart: together they fail about three
    // syncs in four, not one in two.
    env.calls().fail(.sync, .{}, error.InputOutput, .{ .chance_ppm = 500_000 });
    env.calls().fail(.sync, .{}, error.InputOutput, .{ .chance_ppm = 500_000 });
    var f = try env.dir.createFile(io, "c", .{});
    defer f.close(io);
    for (0..8) |_| {
        syncs_total += 1;
        if (f.sync(io)) |_| {} else |_| failures_total += 1;
    }
}

test "rules: two rules defined alike draw apart" {
    failures_total = 0;
    syncs_total = 0;
    try tardis.check(testing.allocator, twice, .{ .iterations = 64, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .determinism_check_every = 0 });
    // Three in four expected (384 of 512 syncs, give or take 10); one
    // shared draw would give one in two (256, give or take 11). Checked as
    // a ratio, so it holds however many iterations run.
    try testing.expect(failures_total * 8 > syncs_total * 5);
}

// ---------------------------------------------------------------------------
// Network operations (revision 179)

const Io = std.Io;
const IpAddress = Io.net.IpAddress;

fn echoOnce(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var buf: [64]u8 = undefined;
    var r = stream.reader(io, &buf);
    const line = r.interface.takeDelimiterInclusive('\n') catch return r.err orelse error.EndOfStream;
    var wbuf: [64]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(line) catch return w.err.?;
    w.interface.flush() catch return w.err.?;
}

fn roundTrip(io: Io, port: u16, request: []const u8, out: []u8) ![]const u8 {
    const stream = try (IpAddress{ .ip4 = .loopback(port) }).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [64]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll(request) catch return w.err.?;
    w.interface.flush() catch return w.err.?;
    var rbuf: [64]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    const line = r.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.ReadFailed => return r.err.?,
        else => |e| return e,
    };
    @memcpy(out[0..line.len], line);
    return out[0..line.len];
}

test "rules: a connect to a port fails, once; then the echo goes through" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
            defer server.deinit(io);
            const port = server.socket.address.ip4.port;
            env.calls().fail(.connect, .{ .port = port }, error.ConnectionRefused, .{ .times = 1 });
            env.calls().fail(.connect, .{ .port = port +% 1 }, error.NetworkUnreachable, .{});
            try testing.expectError(error.ConnectionRefused, (IpAddress{ .ip4 = .loopback(port) }).connect(io, .{ .mode = .stream }));
            var f = try io.concurrent(echoOnce, .{ io, &server });
            var out: [64]u8 = undefined;
            try testing.expectEqualStrings("ping", try roundTrip(io, port, "ping\n", &out));
            try f.await(io);
            try testing.expectEqual(@as(u32, 0), env.sim.rules.rules[1].matched);
        }
    }.run, opts);
}

test "rules: an accept fails by its port, and a datagram send by its destination" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
            defer server.deinit(io);
            const port = server.socket.address.ip4.port;
            env.calls().fail(.accept, .{ .port = port }, error.ConnectionAborted, .{ .times = 1 });
            env.calls().fail(.accept, .{ .port = port +% 1 }, error.SystemResources, .{});
            try testing.expectError(error.ConnectionAborted, server.accept(io));
            try testing.expectEqual(@as(u32, 0), env.sim.rules.rules[1].matched);
            env.calls().fail(.send, .{ .port = 9999 }, error.NetworkUnreachable, .{});
            const sock = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
            defer sock.close(io);
            const dest: IpAddress = .{ .ip4 = .loopback(9999) };
            try testing.expectError(error.NetworkUnreachable, sock.send(io, &dest, "x"));
            const other: IpAddress = .{ .ip4 = .loopback(9998) };
            try sock.send(io, &other, "x");
        }
    }.run, opts);
}

test "rules: short sends and receives, a delayed accept, and a peer filter, on a stream" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
            defer server.deinit(io);
            const port = server.socket.address.ip4.port;
            env.calls().short(.send, .{ .port = port }, .{});
            env.calls().short(.recv, .{}, .{ .times = 1 });
            env.calls().delay(.accept, .{ .port = port }, 3 * std.time.ns_per_ms, .{});
            env.calls().fail(.send, .{ .peer_node = 1 }, error.ConnectionResetByPeer, .{});
            const before = env.sim.now_ns;
            var f = try io.concurrent(echoOnce, .{ io, &server });
            var out: [64]u8 = undefined;
            try testing.expectEqualStrings("a longer line, sent in pieces", try roundTrip(io, port, "a longer line, sent in pieces\n", &out));
            try f.await(io);
            const r = env.sim.rules.rules[0..4];
            try testing.expect(r[0].acted >= 1); // the client's sends to the port
            try testing.expectEqual(@as(u32, 1), r[1].acted);
            try testing.expectEqual(@as(u32, 1), r[2].acted);
            try testing.expectEqual(@as(u32, 0), r[3].matched); // node 1 is no peer here
            try testing.expect(env.sim.now_ns - before >= 3 * std.time.ns_per_ms);
        }
    }.run, opts);
}

test "rules: a host name lookup fails by its name" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.addHost("db.internal", 0);
            env.calls().fail(.lookup, .{ .host = "DB.*" }, error.UnknownHostName, .{ .times = 1 });
            const name = try Io.net.HostName.init("db.internal");
            try testing.expectError(error.UnknownHostName, name.connect(io, 5432, .{ .mode = .stream }));
            try testing.expectError(error.ConnectionRefused, name.connect(io, 5432, .{ .mode = .stream }));
        }
    }.run, opts);
}

const linux = std.os.linux;

fn errnoOf(rc: usize) linux.E {
    return linux.errno(rc);
}

fn rawCalls(env: *tardis.Env) !void {
    const at_fdcwd: i32 = -100;
    env.calls().fail(.open, .{ .path = "etc/app.conf" }, error.AccessDenied, .{ .times = 1 });
    env.calls().fail(.sync, .{ .path = "data/*" }, error.InputOutput, .{});
    // The file exists (made through env.dir), so the open is an open.
    (try env.dir.createFile(env.io, "conf-src", .{})).close(env.io);
    try env.dir.createDirPath(env.io, "etc");
    try env.dir.rename("conf-src", env.dir, "etc/app.conf", env.io);
    try env.dir.createDirPath(env.io, "data");
    const first = linux.openat(at_fdcwd, "/etc/app.conf", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.ACCES, errnoOf(first));
    const again = linux.openat(at_fdcwd, "/etc/app.conf", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(again));
    _ = linux.close(@intCast(again));
    const fd = linux.openat(at_fdcwd, "/data/log", .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
    defer _ = linux.close(@intCast(fd));
    try testing.expectEqual(linux.E.IO, errnoOf(linux.fsync(@intCast(fd))));
}

/// The emulator's own operations inside a call match no rule; the
/// program's do.
fn rawInternal(env: *tardis.Env) !void {
    const at_fdcwd: i32 = -100;
    try env.dir.createDirPath(env.io, "data");
    (try env.dir.createFile(env.io, "data/t", .{})).close(env.io);
    env.calls().fail(.set_length, .{ .path = "data/t" }, error.InputOutput, .{ .times = 1 });
    env.calls().fail(.open, .{}, error.AccessDenied, .{ .times = 1 });
    // `truncate(path)` opens the file itself: that open is not the
    // program's, and leaves the open rule for the next real one. Its
    // setting of the length is the program's, and meets that rule.
    try testing.expectEqual(linux.E.IO, errnoOf(linux.syscall2(.truncate, @intFromPtr("/data/t"), 0)));
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(linux.syscall2(.truncate, @intFromPtr("/data/t"), 0)));
    try testing.expectEqual(linux.E.ACCES, errnoOf(linux.openat(at_fdcwd, "/data/t", .{ .ACCMODE = .RDONLY }, 0)));
    // `O_TRUNC`'s truncation is part of the open, not a set-length.
    env.calls().fail(.set_length, .{}, error.InputOutput, .{});
    const fd = linux.openat(at_fdcwd, "/data/t", .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
    _ = linux.close(@intCast(fd));
}

test "rules: in system-call mode, the emulator's own operations inside a call match no rule" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawInternal, .{ .iterations = 3, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

test "rules: in system-call mode, a program's own open and fsync meet the rules" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawCalls, .{ .iterations = 3, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

fn rawConnect(env: *tardis.Env) !void {
    env.calls().fail(.connect, .{ .port = 5555 }, error.NetworkUnreachable, .{});
    const fd = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
    defer _ = linux.close(@intCast(fd));
    var sa: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, 5555), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
    try testing.expectEqual(linux.E.NETUNREACH, errnoOf(linux.connect(@intCast(fd), @ptrCast(&sa), @sizeOf(linux.sockaddr.in))));
}

test "rules: in system-call mode, a program's own connect meets the rules" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawConnect, .{ .iterations = 3, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

// ---------------------------------------------------------------------------
// Expectations (revision 182)

const quiet: tardis.Options = .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .report = false };

/// Writes `data/current` by a temporary file, synced (or not), renamed.
fn saveCurrent(env: *tardis.Env, contents: []const u8, sync: bool) !void {
    const io = env.io;
    var tmp = try env.dir.createFile(io, "data/current.tmp", .{});
    defer tmp.close(io);
    try tmp.writePositionalAll(io, contents, 0);
    if (sync) try tmp.sync(io);
    try env.dir.rename("data/current.tmp", env.dir, "data/current", io);
}

fn expectRenameAfterSync(env: *tardis.Env) void {
    env.calls().expect(.rename, .{ .path = "data/current" }, .{
        .at_least = 1,
        .after = .{ .kind = .sync, .match = .{ .path = "data/current.tmp" }, .each = true },
    });
}

test "expectations: each rename after a sync of its own passes" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.dir.createDirPath(env.io, "data");
            expectRenameAfterSync(env);
            try saveCurrent(env, "one", true);
            try saveCurrent(env, "two", true);
        }
    }.run, opts);
}

test "expectations: a rename with no sync since the previous one fails the run" {
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            try env.dir.createDirPath(env.io, "data");
            expectRenameAfterSync(env);
            try saveCurrent(env, "one", true);
            try saveCurrent(env, "two", false);
        }
    }.run, quiet));
}

test "expectations: a sync that failed does not count" {
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.dir.createDirPath(io, "data");
            expectRenameAfterSync(env);
            env.calls().fail(.sync, .{ .path = "data/current.tmp" }, error.InputOutput, .{ .times = 1 });
            var tmp = try env.dir.createFile(io, "data/current.tmp", .{});
            defer tmp.close(io);
            try tmp.writePositionalAll(io, "x", 0);
            // A program that goes on after a failed sync.
            tmp.sync(io) catch {};
            try env.dir.rename("data/current.tmp", env.dir, "data/current", io);
        }
    }.run, quiet));
}

test "expectations: at_least is checked at the end, and only when the body passed" {
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            env.calls().expect(.sync, .{}, .{ .at_least = 1 });
            var f = try env.dir.createFile(env.io, "f", .{});
            f.close(env.io);
        }
    }.run, quiet));
    try testing.expectError(error.Mine, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            env.calls().expect(.sync, .{}, .{ .at_least = 1 });
            return error.Mine;
        }
    }.run, quiet));
}

test "expectations: expectNone fails the run as the operation succeeds, whatever the body returns after" {
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().expectNone(.open, .{ .path = "home/**" });
            try env.dir.createDirPath(io, "home/u");
            (try env.dir.createFile(io, "home/u/secret", .{})).close(io);
            // A create is not an open, and an open that fails does not count.
            try testing.expectError(error.FileNotFound, env.dir.openFile(io, "home/u/none", .{}));
            (try env.dir.openFile(io, "home/u/secret", .{})).close(io);
            return error.Mine;
        }
    }.run, quiet));
}

test "expectations: writes count by the path their file was opened by" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            try env.dir.createDirPath(io, "data");
            env.calls().expect(.write, .{ .path = "data/*" }, .{ .at_least = 2, .at_most = 2 });
            var a = try env.dir.createFile(io, "data/a", .{});
            defer a.close(io);
            var b = try env.dir.createFile(io, "b", .{});
            defer b.close(io);
            try a.writePositionalAll(io, "1", 0);
            try b.writePositionalAll(io, "1", 0);
            try b.writePositionalAll(io, "2", 1);
            try a.writePositionalAll(io, "2", 1);
        }
    }.run, opts);
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().expect(.write, .{ .path = "a" }, .{ .at_most = 1 });
            var a = try env.dir.createFile(io, "a", .{});
            defer a.close(io);
            try a.writePositionalAll(io, "1", 0);
            try a.writePositionalAll(io, "2", 1);
        }
    }.run, quiet));
}

test "expectations: per boot, counts start again at a crash" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            (try env.dir.createFile(io, "wal", .{})).close(io);
            env.calls().expect(.open, .{ .path = "wal" }, .{ .at_least = 1, .at_most = 1, .per_boot = true });
            (try env.dir.openFile(io, "wal", .{})).close(io);
            try env.crashAndReboot(.process_crash);
            (try env.dir.openFile(io, "wal", .{})).close(io);
        }
    }.run, opts);
}

test "expectations: connects, sends and receives count when they succeed, batched or not" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
            defer server.deinit(io);
            const port = server.socket.address.ip4.port;
            env.calls().expect(.connect, .{ .port = port }, .{ .at_least = 1, .at_most = 1 });
            env.calls().expect(.accept, .{ .port = port }, .{ .at_least = 1, .at_most = 1 });
            env.calls().expect(.send, .{ .port = port }, .{ .at_least = 1, .after = .{ .kind = .connect, .match = .{ .port = port } } });
            env.calls().expect(.recv, .{ .port = port }, .{ .at_least = 1 });
            env.calls().expectNone(.connect, .{ .port = port +% 1 });
            env.calls().expectNone(.lookup, .{ .host = "evil.*" });
            var f = try io.concurrent(echoOnce, .{ io, &server });
            var out: [64]u8 = undefined;
            try testing.expectEqualStrings("ping", try roundTrip(io, port, "ping\n", &out));
            try f.await(io);
            const sock = try (IpAddress{ .ip4 = .loopback(0) }).bind(io, .{ .mode = .dgram });
            defer sock.close(io);
            env.calls().expect(.send, .{ .port = 9998 }, .{ .at_least = 1, .at_most = 1 });
            const other: IpAddress = .{ .ip4 = .loopback(9998) };
            try sock.send(io, &other, "x");
        }
    }.run, opts);
}

test "expectations: a connect a rule refuses does not count" {
    try testing.expectError(error.ExpectationFailed, tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
            defer server.deinit(io);
            const port = server.socket.address.ip4.port;
            env.calls().fail(.connect, .{ .port = port }, error.ConnectionRefused, .{});
            env.calls().expect(.connect, .{ .port = port }, .{ .at_least = 1 });
            _ = (IpAddress{ .ip4 = .loopback(port) }).connect(io, .{ .mode = .stream }) catch {};
        }
    }.run, quiet));
}

fn rawExpect(env: *tardis.Env) !void {
    const at_fdcwd: i32 = -100;
    try env.dir.createDirPath(env.io, "data");
    env.calls().expect(.sync, .{ .path = "data/*" }, .{ .at_least = 1, .after = .{ .kind = .write, .match = .{ .path = "data/*" } } });
    // `O_TRUNC`'s truncation is the emulator's own operation inside the
    // open: it is not a set-length of the program's.
    env.calls().expectNone(.set_length, .{});
    const fd = linux.openat(at_fdcwd, "/data/log", .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
    defer _ = linux.close(@intCast(fd));
    try testing.expectEqual(@as(usize, 3), linux.write(@intCast(fd), "abc", 3));
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(linux.fsync(@intCast(fd))));
}

test "expectations: in system-call mode, a program's own calls count, the emulator's do not" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawExpect, .{ .iterations = 3, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

test "expectations: the loop form fails an iteration that breaks one" {
    var sim = try tardis.sim(testing.allocator, quiet);
    defer sim.deinit();
    while (sim.step()) |env| {
        env.calls().expectNone(.mkdir, .{ .path = "x" });
        try env.dir.createDirPath(env.io, "x");
    }
    try testing.expectError(error.ExpectationFailed, sim.finish());
}

test "expectations: a read at the end of a file counts, streaming or not" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            (try env.dir.createFile(io, "empty", .{})).close(io);
            env.calls().expect(.read, .{ .path = "empty" }, .{ .at_least = 2, .at_most = 2 });
            var f = try env.dir.openFile(io, "empty", .{});
            defer f.close(io);
            var buf: [4]u8 = undefined;
            try testing.expectEqual(@as(usize, 0), try f.readPositional(io, &.{&buf}, 0));
            var rbuf: [16]u8 = undefined;
            var r = f.readerStreaming(io, &rbuf);
            try testing.expectError(error.EndOfStream, r.interface.takeByte());
        }
    }.run, opts);
}

test "expectations: an order between tasks, without each" {
    try tardis.check(testing.allocator, struct {
        fn writer(env: *tardis.Env) !void {
            var f = try env.dir.createFile(env.io, "ready", .{});
            defer f.close(env.io);
            try f.sync(env.io);
        }
        fn run(env: *tardis.Env) !void {
            const io = env.io;
            env.calls().expect(.open, .{ .path = "ready" }, .{ .at_least = 2, .after = .{ .kind = .sync, .match = .{ .path = "ready" } } });
            var t = try io.concurrent(writer, .{env});
            try t.await(io);
            // Both opens follow the one sync.
            (try env.dir.openFile(io, "ready", .{})).close(io);
            (try env.dir.openFile(io, "ready", .{})).close(io);
        }
    }.run, opts);
}

// ---------------------------------------------------------------------------
// Answers for calls the simulation does not answer (revision 183)

fn rawStray(env: *tardis.Env) !void {
    const at_fdcwd: i32 = -100;
    // sysfs(2), number 139: nothing answers it.
    env.calls().strayReturns(139, 7);
    env.calls().strayReturns(139, 42);
    try testing.expectEqual(@as(usize, 42), linux.syscall3(.sysfs, 3, 0, 0));
    // An error, as the kernel returns one.
    env.calls().strayReturns(139, -@as(i64, @backingInt(linux.E.PERM)));
    try testing.expectEqual(linux.E.PERM, errnoOf(linux.syscall3(.sysfs, 3, 0, 0)));
    // A file of the host's trees: one the simulation reports missing, one
    // it knows nothing of, and one of its own, replaced.
    env.calls().strayFile("/proc/self/cgroup", "0::/app\n");
    env.calls().strayFile("/sys/fs/cgroup/cpu.max", "max 100000\n");
    env.calls().strayFile("/proc/loadavg", "9.00 9.00 9.00 1/1 1\n");
    inline for (.{ .{ "/proc/self/cgroup", "0::/app\n" }, .{ "/sys/fs/cgroup/cpu.max", "max 100000\n" }, .{ "/proc/loadavg", "9.00 9.00 9.00 1/1 1\n" } }) |pair| {
        const fd = linux.openat(at_fdcwd, pair[0], .{ .ACCMODE = .RDONLY }, 0);
        try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
        defer _ = linux.close(@intCast(fd));
        var buf: [64]u8 = undefined;
        const n = linux.read(@intCast(fd), &buf, buf.len);
        try testing.expectEqualStrings(pair[1], buf[0..n]);
        try testing.expectEqual(@as(usize, 0), linux.read(@intCast(fd), &buf, buf.len));
    }
    // The simulation's own answers are as they were.
    const fd = linux.openat(at_fdcwd, "/proc/uptime", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(fd));
    _ = linux.close(@intCast(fd));
    // It is a file: not a directory, and replaced under an open descriptor
    // it reads anew from the start.
    try testing.expectEqual(linux.E.NOTDIR, errnoOf(linux.openat(at_fdcwd, "/proc/self/cgroup", .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0)));
    const kept = linux.openat(at_fdcwd, "/proc/self/cgroup", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(kept));
    defer _ = linux.close(@intCast(kept));
    env.calls().strayFile("/proc/self/cgroup", "0::/other\n");
    var buf: [64]u8 = undefined;
    const n = linux.pread(@intCast(kept), &buf, buf.len, 0);
    try testing.expectEqualStrings("0::/other\n", buf[0..n]);
    // `struct stat`: `st_mode` is at byte 24.
    var st: [144]u8 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(linux.syscall2(.fstat, kept, @intFromPtr(&st))));
    try testing.expectEqual(@as(u32, 0o100444), std.mem.readInt(u32, st[24..28], .little));
}

test "stray answers: in system-call mode, a call and a host file nothing answers are answered by a rule" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, rawStray, .{ .iterations = 3, .mode = .syscalls, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}

fn rawStrayUnanswered(env: *tardis.Env) !void {
    // A rule for another number, and for another path: these stay strays.
    env.calls().strayReturns(140, 0);
    env.calls().strayFile("/proc/self/cgroup", "0::/\n");
    _ = linux.syscall3(.sysfs, 3, 0, 0);
}

fn rawStrayOtherPath(env: *tardis.Env) !void {
    env.calls().strayFile("/proc/self/cgroup", "0::/\n");
    _ = linux.openat(-100, "/proc/self/mountinfo", .{ .ACCMODE = .RDONLY }, 0);
}

fn rawStrayWrite(env: *tardis.Env) !void {
    env.calls().strayFile("/sys/fs/cgroup/cpu.max", "max\n");
    _ = linux.openat(-100, "/sys/fs/cgroup/cpu.max", .{ .ACCMODE = .WRONLY }, 0);
}

fn rawStrayNextRun(env: *tardis.Env) !void {
    // Only the first iteration registers the rule: it is forgotten after.
    if (env.iteration == 0) env.calls().strayReturns(139, 1);
    _ = linux.syscall3(.sysfs, 3, 0, 0);
}

test "stray answers: what no rule answers still fails the run, and a rule ends with its run" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const o: tardis.Options = .{ .iterations = 2, .mode = .syscalls, .report = false, .shrink = false, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } };
    try testing.expectError(error.StraySyscall, tardis.check(testing.allocator, rawStrayUnanswered, o));
    try testing.expectError(error.StraySyscall, tardis.check(testing.allocator, rawStrayOtherPath, o));
    try testing.expectError(error.StraySyscall, tardis.check(testing.allocator, rawStrayWrite, o));
    try testing.expectError(error.StraySyscall, tardis.check(testing.allocator, rawStrayNextRun, o));
}

// ---------------------------------------------------------------------------
// Recording the operations a check makes (revision 184)

fn recordedBody(env: *tardis.Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = "always", .data = "x" });
    // Every other run: a second file, read back.
    if (env.iteration % 2 == 1) {
        try env.dir.writeFile(env.io, .{ .sub_path = "sometimes", .data = "yy" });
        var buf: [8]u8 = undefined;
        _ = try env.dir.readFile(env.io, "sometimes", &buf);
    }
    // An open that fails is tried, and does not succeed.
    if (env.dir.openFile(env.io, "missing", .{})) |f| f.close(env.io) else |_| {}
}

fn recordedText(gpa: std.mem.Allocator, tmp: *const testing.TmpDir, buf: []u8) ![]u8 {
    const path = try std.fmt.bufPrint(buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 20));
}

test "recorder: a check's operations are written as expectations, the fewest and the most of one run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0, .short_io_ppm = 0 };
    try tardis.check(testing.allocator, recordedBody, .{ .iterations = 4, .faults = no_faults, .record_calls = path });
    var buf2: [128]u8 = undefined;
    const text = try recordedText(testing.allocator, &tmp, &buf2);
    defer testing.allocator.free(text);
    const lines = [_][]const u8{
        ": 4 runs that passed.",
        "// env.calls().expect(.create, .{ .path = \"/always\" }, .{ .at_least = 1, .at_most = 1 }); // tried 4 times in all\n",
        "// env.calls().expect(.write, .{ .path = \"/always\" }, .{ .at_least = 1, .at_most = 1 }); // tried 4 times in all\n",
        "// env.calls().expect(.create, .{ .path = \"/sometimes\" }, .{ .at_least = 0, .at_most = 1 }); // tried 2 times in all\n",
        "// env.calls().expect(.open, .{ .path = \"/sometimes\" }, .{ .at_least = 0, .at_most = 1 }); // tried 2 times in all\n",
        "// env.calls().expect(.open, .{ .path = \"/missing\" }, .{ .at_least = 0, .at_most = 0 }); // tried 4 times in all\n",
    };
    for (lines) |line| {
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("missing: {s}\nin:\n{s}\n", .{ line, text });
            return error.TestExpectedEqual;
        }
    }
}

fn recordedExpecting(env: *tardis.Env) !void {
    // What the recording said of `recordedBody`, as a test would paste it.
    env.calls().expect(.create, .{ .path = "/always" }, .{ .at_least = 1, .at_most = 1 });
    env.calls().expect(.write, .{ .path = "/always" }, .{ .at_least = 1, .at_most = 1 });
    env.calls().expect(.create, .{ .path = "/sometimes" }, .{ .at_least = 0, .at_most = 1 });
    env.calls().expect(.open, .{ .path = "/sometimes" }, .{ .at_least = 0, .at_most = 1 });
    env.calls().expect(.open, .{ .path = "/missing" }, .{ .at_least = 0, .at_most = 0 });
    try recordedBody(env);
}

test "recorder: the lines it writes hold for the check they were recorded from" {
    const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0, .short_io_ppm = 0 };
    try tardis.check(testing.allocator, recordedExpecting, .{ .iterations = 4, .faults = no_faults });
}

fn recordedFailing(env: *tardis.Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = "f", .data = "x" });
    if (env.iteration == 2) {
        try env.dir.writeFile(env.io, .{ .sub_path = "late", .data = "x" });
        return error.Boom;
    }
}

test "recorder: a run that fails is not counted, nor is the shrinking after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0, .short_io_ppm = 0 };
    try testing.expectError(error.Boom, tardis.check(testing.allocator, recordedFailing, .{ .iterations = 5, .faults = no_faults, .report = false, .record_calls = path }));
    var buf2: [128]u8 = undefined;
    const text = try recordedText(testing.allocator, &tmp, &buf2);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, ": 2 runs that passed.") != null);
    try testing.expect(std.mem.indexOf(u8, text, "// A run failed") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"/f\" }, .{ .at_least = 1, .at_most = 1 }); // tried 2 times in all") != null);
    try testing.expect(std.mem.indexOf(u8, text, "/late") == null);
}

fn recordedFaulty(env: *tardis.Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = "n", .data = "abc" });
    var buf: [8]u8 = undefined;
    _ = try env.dir.readFile(env.io, "n", &buf);
    _ = try env.fuzz(u32);
}

test "recorder: the same run fails first, with the same token, recorded or not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    // With faults on: the same runs fail or pass, at the same seed.
    var plain: tardis.ShrinkReport = .{};
    var recorded: tardis.ShrinkReport = .{};
    const a = tardis.check(testing.allocator, recordedFaulty, .{ .iterations = 200, .report = false, .shrink_report = &plain });
    const b = tardis.check(testing.allocator, recordedFaulty, .{ .iterations = 200, .report = false, .shrink_report = &recorded, .record_calls = path });
    const ea: ?anyerror = if (a) |_| null else |e| e;
    const eb: ?anyerror = if (b) |_| null else |e| e;
    try testing.expectEqual(ea, eb);
    try testing.expectEqualStrings(plain.token(), recorded.token());
}

fn recordedRenames(env: *tardis.Env) !void {
    // A log rotated: "log" is a rename's source, then another's destination.
    try env.dir.writeFile(env.io, .{ .sub_path = "log", .data = "1" });
    try env.dir.rename("log", env.dir, "log.1", env.io);
    try env.dir.writeFile(env.io, .{ .sub_path = "log.tmp", .data = "2" });
    try env.dir.rename("log.tmp", env.dir, "log", env.io);
}

fn recordedRenamesExpecting(env: *tardis.Env) !void {
    env.calls().expect(.rename, .{ .path = "/log" }, .{ .at_least = 2, .at_most = 2 });
    env.calls().expect(.rename, .{ .path = "/log.1" }, .{ .at_least = 1, .at_most = 1 });
    env.calls().expect(.rename, .{ .path = "/log.tmp" }, .{ .at_least = 1, .at_most = 1 });
    try recordedRenames(env);
}

test "recorder: a rename counts in the line of each of its paths, as an expectation counts it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    const no_faults: tardis.FaultOptions = .{ .io_error_ppm = 0, .short_io_ppm = 0 };
    try tardis.check(testing.allocator, recordedRenames, .{ .iterations = 2, .faults = no_faults, .record_calls = path });
    // A second check to the same file adds to it.
    try tardis.check(testing.allocator, recordedRenames, .{ .iterations = 3, .faults = no_faults, .record_calls = path });
    var buf2: [128]u8 = undefined;
    const text = try recordedText(testing.allocator, &tmp, &buf2);
    defer testing.allocator.free(text);
    const lines = [_][]const u8{
        ": 2 runs that passed.",
        ": 3 runs that passed.",
        "// env.calls().expect(.rename, .{ .path = \"/log\" }, .{ .at_least = 2, .at_most = 2 }); // tried 4 times in all\n",
        "// env.calls().expect(.rename, .{ .path = \"/log.1\" }, .{ .at_least = 1, .at_most = 1 }); // tried 2 times in all\n",
        "// env.calls().expect(.rename, .{ .path = \"/log.tmp\" }, .{ .at_least = 1, .at_most = 1 }); // tried 3 times in all\n",
    };
    for (lines) |line| {
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("missing: {s}\nin:\n{s}\n", .{ line, text });
            return error.TestExpectedEqual;
        }
    }
    try tardis.check(testing.allocator, recordedRenamesExpecting, .{ .iterations = 2, .faults = no_faults });
}

fn readLine(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var buf: [64]u8 = undefined;
    var r = stream.reader(io, &buf);
    _ = r.interface.takeDelimiterInclusive('\n') catch return r.err orelse error.EndOfStream;
}

/// A receive that waits, then a rule registered, then the bytes: the rule
/// does not reach the receive that began before it, so it matches nothing.
fn recordedLateRule(env: *tardis.Env) !void {
    const io = env.io;
    var server = try (IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer server.deinit(io);
    var f = try io.concurrent(readLine, .{ io, &server });
    const stream = try (IpAddress{ .ip4 = .loopback(server.socket.address.ip4.port) }).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    // The reader accepts and waits in its receive.
    try io.sleep(.fromSeconds(1), .awake);
    env.calls().short(.recv, .{}, .{});
    var wbuf: [64]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    w.interface.writeAll("one line in one send\n") catch return w.err.?;
    w.interface.flush() catch return w.err.?;
    try f.await(io);
    try testing.expectEqual(@as(u32, 0), env.sim.rules.rules[0].matched);
}

test "recorder: a rule registered while a receive waits does not reach it, recorded or not" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/calls.zig", .{&tmp.sub_path});
    const o: tardis.Options = .{ .iterations = 20, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .preempt_ppm = 0 };
    try tardis.check(testing.allocator, recordedLateRule, o);
    var recorded = o;
    recorded.record_calls = path;
    try tardis.check(testing.allocator, recordedLateRule, recorded);
    // The network operations are in the file: a line for all of a kind,
    // and one by peer.
    var buf2: [128]u8 = undefined;
    const text = try recordedText(testing.allocator, &tmp, &buf2);
    defer testing.allocator.free(text);
    const lines = [_][]const u8{
        "// env.calls().expect(.accept, .{}, .{ .at_least = 1, .at_most = 1 }); // tried 20 times in all\n",
        "// env.calls().expect(.connect, .{}, .{ .at_least = 1, .at_most = 1 }); // tried 20 times in all\n",
        "// env.calls().expect(.send, .{}, .{ .at_least = 1, .at_most = 1 });\n",
        "// env.calls().expect(.send, .{ .peer_node = 0 }, .{ .at_least = 1, .at_most = 1 });\n",
        "// env.calls().expect(.recv, .{ .peer_node = 0 }, .{ .at_least = 1, .at_most = 1 });\n",
    };
    for (lines) |line| {
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("missing: {s}\nin:\n{s}\n", .{ line, text });
            return error.TestExpectedEqual;
        }
    }
}

// ---------------------------------------------------------------------------
// A persona's own errors (revision 186)

const ms = std.time.ns_per_ms;

fn heldBody(env: *tardis.Env) !void {
    const io = env.io;
    const ntfs = env.sim.vfs.persona == .windows_ntfs;
    try env.dir.writeFile(io, .{ .sub_path = "app.db", .data = "rows" });
    try env.dir.writeFile(io, .{ .sub_path = "other", .data = "x" });
    const kept = try env.dir.openFile(io, "app.db", .{});
    defer kept.close(io);
    env.calls().heldByAnother("*.DB", 60 * std.time.ns_per_s);
    if (!ntfs) {
        // Nowhere else does an open file refuse anyone.
        (try env.dir.openFile(io, "app.db", .{})).close(io);
        try env.dir.rename("app.db", env.dir, "app.old", io);
        try env.dir.deleteFile(io, "app.old");
        return;
    }
    // What opens the file anew is refused after std.Io's 4.095 s of tries.
    var at = env.sim.now_ns;
    try testing.expectError(error.FileBusy, env.dir.openFile(io, "app.db", .{}));
    try testing.expect(env.sim.now_ns - at >= 4095 * ms and env.sim.now_ns - at < 4200 * ms);
    at = env.sim.now_ns;
    try testing.expectError(error.FileBusy, env.dir.statFile(io, "app.db", .{}));
    try testing.expect(env.sim.now_ns - at >= 4095 * ms);
    try testing.expectError(error.FileBusy, env.dir.createFile(io, "app.db", .{}));
    at = env.sim.now_ns;
    try testing.expectError(error.FileBusy, env.dir.rename("app.db", env.dir, "app.old", io));
    try testing.expect(env.sim.now_ns - at >= 4095 * ms);
    try testing.expectError(error.AccessDenied, env.dir.rename("other", env.dir, "app.db", io));
    // A source that is not there fails as that, at once.
    at = env.sim.now_ns;
    try testing.expectError(error.FileNotFound, env.dir.rename("nothing", env.dir, "app.db", io));
    try testing.expect(env.sim.now_ns - at < 100 * ms);
    // A delete is refused at once.
    at = env.sim.now_ns;
    try testing.expectError(error.FileBusy, env.dir.deleteFile(io, "app.db"));
    try testing.expect(env.sim.now_ns - at < 100 * ms);
    // An atomic file is made, and fails where it replaces the held one.
    {
        var atomic = try env.dir.createFileAtomic(io, "app.db", .{ .replace = true });
        defer atomic.deinit(io);
        try atomic.file.writePositionalAll(io, "new", 0);
        try testing.expectError(error.AccessDenied, atomic.replace(io));
    }
    // What does not open it anew goes on: the handle held, and an access.
    at = env.sim.now_ns;
    var buf: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 4), try kept.readPositionalAll(io, &buf, 0));
    try env.dir.access(io, "app.db", .{});
    // As without it: an exclusive create, a file that is not there, and
    // a file nobody holds.
    try testing.expectError(error.PathAlreadyExists, env.dir.createFile(io, "app.db", .{ .exclusive = true }));
    try testing.expectError(error.FileNotFound, env.dir.openFile(io, "none.db", .{}));
    (try env.dir.openFile(io, "other", .{})).close(io);
    try testing.expect(env.sim.now_ns - at < 100 * ms);
    // The program lets go.
    try io.sleep(.fromSeconds(60), .awake);
    (try env.dir.openFile(io, "app.db", .{})).close(io);
    try env.dir.deleteFile(io, "app.db");
}

test "persona errors: a file another program holds is busy on NTFS, and only there" {
    const o: tardis.Options = .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .personas = &.{ .windows_ntfs, .linux_ext4, .macos_apfs } };
    try tardis.check(testing.allocator, heldBody, o);
}

fn heldBriefly(env: *tardis.Env) !void {
    const io = env.io;
    try env.dir.writeFile(io, .{ .sub_path = "app.db", .data = "rows" });
    env.calls().heldByAnother("app.db", std.time.ns_per_s);
    // The tries come 0, 1, 3, 7 ... 511, 1023 ms after the first: the one
    // at 1023 ms finds the file free.
    const at = env.sim.now_ns;
    (try env.dir.openFile(io, "app.db", .{})).close(io);
    try testing.expect(env.sim.now_ns - at >= 1023 * ms and env.sim.now_ns - at < 1100 * ms);
    // A hold that ended leaves nothing behind.
    try testing.expectEqual(@as(u8, 0), env.sim.holds.len);
    for (0..20) |_| env.calls().heldByAnother("app.db", 0);
    // The other program outlives a crash of the process under test, and
    // goes down with the machine.
    env.calls().heldByAnother("app.db", std.math.maxInt(u64));
    try testing.expectError(error.FileBusy, env.dir.deleteFile(io, "app.db"));
    try env.crashAndReboot(.process_crash);
    try testing.expectError(error.FileBusy, env.dir.deleteFile(io, "app.db"));
    try env.crashAndReboot(.power_loss);
    try testing.expectEqual(@as(u8, 0), env.sim.holds.len);
}

fn heldCanceled(env: *tardis.Env) !void {
    const io = env.io;
    try env.dir.writeFile(io, .{ .sub_path = "app.db", .data = "rows" });
    env.calls().heldByAnother("app.db", std.math.maxInt(u64));
    const open = struct {
        fn run(e: *tardis.Env) !void {
            (try e.dir.openFile(e.io, "app.db", .{})).close(e.io);
        }
    }.run;
    var f = try io.concurrent(open, .{env});
    try io.sleep(.fromMilliseconds(100), .awake);
    // The open is in its tries: a cancel ends them.
    const at = env.sim.now_ns;
    try testing.expectError(error.Canceled, f.cancel(io));
    try testing.expect(env.sim.now_ns - at < 100 * ms);
}

test "persona errors: a cancel ends the tries of an open of a held file" {
    try tardis.check(testing.allocator, heldCanceled, .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .personas = &.{.windows_ntfs} });
}

test "persona errors: a try after the program lets go succeeds, and only the machine going down ends a hold" {
    try tardis.check(testing.allocator, heldBriefly, .{ .iterations = 3, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 }, .personas = &.{.windows_ntfs} });
}

fn heldRaw(env: *tardis.Env) !void {
    try env.dir.writeFile(env.io, .{ .sub_path = "app.db", .data = "rows" });
    try env.dir.writeFile(env.io, .{ .sub_path = "other", .data = "x" });
    env.calls().heldByAnother("app.db", std.time.ns_per_s);
    // A system call does not try again.
    const at = env.sim.now_ns;
    try testing.expectEqual(linux.E.BUSY, errnoOf(linux.openat(-100, "/app.db", .{ .ACCMODE = .RDONLY }, 0)));
    try testing.expectEqual(linux.E.BUSY, errnoOf(linux.unlinkat(-100, "/app.db", 0)));
    try testing.expectEqual(linux.E.ACCES, errnoOf(linux.renameat(-100, "/other", -100, "/app.db")));
    try testing.expectEqual(linux.E.BUSY, errnoOf(linux.renameat(-100, "/app.db", -100, "/app.old")));
    // A stat and an access open nothing.
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(linux.faccessat(-100, "/app.db", 0, 0)));
    var st: [144]u8 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(linux.syscall4(.newfstatat, @bitCast(@as(isize, -100)), @intFromPtr("/app.db"), @intFromPtr(&st), 0)));
    try testing.expect(env.sim.now_ns - at < 100 * ms);
    try env.io.sleep(.fromSeconds(1), .awake);
    const again = linux.openat(-100, "/app.db", .{ .ACCMODE = .RDONLY }, 0);
    try testing.expectEqual(linux.E.SUCCESS, errnoOf(again));
    _ = linux.close(@intCast(again));
}

test "persona errors: in system-call mode a held file is EBUSY, at once" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(testing.allocator, heldRaw, .{ .iterations = 2, .mode = .syscalls, .personas = &.{.windows_ntfs}, .faults = .{ .io_error_ppm = 0, .short_io_ppm = 0 } });
}
