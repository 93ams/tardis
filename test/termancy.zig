//! termancy's crash-sensitive code under TARDIS: `sys.files` (atomic writes,
//! the private store) and `sys.update.install` (self-update with rollback).
//!
//! Each property is checked across filesystem personas with power loss at
//! random points. Four of them failed on termancy before its durability
//! fixes (each test says how); they now guard against regressions.

const std = @import("std");
const builtin = @import("builtin");
const tardis = @import("tardis");
const sys = @import("sys");
const cfg = @import("cfg");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

/// `install` keeps two `max_path` buffers on the stack (~96 KiB each on
/// Windows); fibers get 256 KiB by default.
const big_stacks: tardis.Limits = .{ .fiber_stack_bytes = 1024 * 1024 };

const all_personas: []const tardis.Persona = &.{ .linux_ext4, .linux_xfs, .posix_strict, .windows_ntfs, .macos_apfs, .freebsd_zfs };

fn readOr(env: *Env, dir: Io.Dir, sub_path: []const u8, buf: []u8) []const u8 {
    return dir.readFile(env.io, sub_path, buf) catch "";
}

// ---------------------------------------------------------------------------
// sys.files.writeAtomic

/// Write `old`, make it durable, then replace it with `new` while a power
/// loss strikes at a random point (the writer runs as its own task, and the
/// test body crashes the machine after a fuzzed delay).
fn atomicWriteRace(env: *Env, comptime check_durable: bool) !void {
    const io = env.io;
    try sys.files.writeAtomic(io, env.dir, "settings.toml", "old = true\n", .{});
    {
        var d = try env.dir.openFile(io, ".", .{});
        defer d.close(io);
        try d.sync(io);
    }
    const Writer = struct {
        fn run(i: Io, dir: Io.Dir, done: *bool) void {
            sys.files.writeAtomic(i, dir, "settings.toml", "new = true\n", .{}) catch return;
            done.* = true;
        }
    };
    var done = false;
    var task = try io.concurrent(Writer.run, .{ io, env.dir, &done });
    const delay = try env.fuzz(u16);
    io.sleep(.fromMicroseconds(delay), .awake) catch {};
    if (check_durable) task.await(io) else _ = task.cancel(io);
    try env.crashAndReboot(.power_loss);
    var buf: [32]u8 = undefined;
    const got = readOr(env, env.dir, "settings.toml", &buf);
    const old = std.mem.eql(u8, got, "old = true\n");
    const new = std.mem.eql(u8, got, "new = true\n");
    try env.always("writeAtomic: the file is the old or the new contents, never torn or missing", old or new);
    if (check_durable and done) try env.always("writeAtomic: a write that returned survives power loss", new);
}

fn atomicNeverTorn(env: *Env) !void {
    return atomicWriteRace(env, false);
}

fn atomicDurable(env: *Env) !void {
    return atomicWriteRace(env, true);
}

test "termancy writeAtomic: old or new after power loss, on every persona" {
    try tardis.check(gpa, atomicNeverTorn, .{ .iterations = 150, .personas = all_personas });
}

test "termancy writeAtomic: a write that returned survives power loss" {
    // Failed before termancy synced the directory after the publishing
    // rename: the old contents came back though the call had returned.
    try tardis.check(gpa, atomicDurable, .{ .iterations = 150, .personas = all_personas });
}

// ---------------------------------------------------------------------------
// sys.files.Store

fn storeRoundTrip(env: *Env) !void {
    const io = env.io;
    const store = try sys.files.Store.open(io, env.dir, "state");
    try store.write(io, "token", "v1");
    {
        var d = try env.dir.openFile(io, "state", .{});
        defer d.close(io);
        try d.sync(io);
    }
    try store.write(io, "token", "v2-longer");
    store.close(io);
    try env.crashAndReboot(.power_loss);
    const again = try sys.files.Store.open(io, env.dir, "state");
    defer again.close(io);
    const got = try again.read(io, env.allocator, "token", .limited(64));
    defer if (got) |g| env.allocator.free(g);
    const ok = if (got) |g| std.mem.eql(u8, g, "v1") or std.mem.eql(u8, g, "v2-longer") else false;
    try env.always("Store: a blob is the old or the new value after power loss", ok);
    try testing.expect((try again.read(io, env.allocator, "missing", .limited(8))) == null);
}

test "termancy Store: blobs are old or new after power loss" {
    try tardis.check(gpa, storeRoundTrip, .{ .iterations = 100, .personas = all_personas });
}

// ---------------------------------------------------------------------------
// sys.files.Lock
//
// Every task here is the one real process, with its one PID, so these are
// the properties that hold whatever the PIDs: one holder at a time (which,
// with one PID, is the exclusive create and the release: a taker that finds
// the file sees its own PID and is refused at once, never breaking it), and
// a lock a power loss left half made is taken again. A holder that died
// while another process waits needs processes of their own (system-call
// mode, `env.spawnProcess`) and a `kill(pid, 0)` that answers for them.

const LockRace = struct {
    holders: u32 = 0,
    taken: u32 = 0,
    /// Refused while another held it: the race happened.
    refused_held: u32 = 0,
    /// Two held it at once.
    shared: bool = false,

    fn run(env: *Env, race: *LockRace) void {
        const io = env.io;
        for (0..4) |_| {
            const lock = sys.files.Lock.acquire(io, env.dir, "app.lock") catch {
                if (race.holders == 1) race.refused_held += 1;
                io.sleep(.fromMicroseconds(50), .awake) catch {};
                continue;
            };
            race.holders += 1;
            race.taken += 1;
            if (race.holders != 1) race.shared = true;
            io.sleep(.fromMicroseconds(env.fuzz(u8) catch 0), .awake) catch {};
            race.holders -= 1;
            lock.release(io);
        }
    }
};

fn lockRace(env: *Env) !void {
    const io = env.io;
    var race: LockRace = .{};
    var a = try io.concurrent(LockRace.run, .{ env, &race });
    var b = try io.concurrent(LockRace.run, .{ env, &race });
    var c = try io.concurrent(LockRace.run, .{ env, &race });
    a.await(io);
    b.await(io);
    c.await(io);
    try env.always("Lock: one holder at a time", !race.shared);
    env.sometimes("Lock: taken more than once in a run", race.taken > 1);
    env.sometimes("Lock: a taker refused while another held it", race.refused_held > 0);
    // Released every time: free now.
    const lock = try sys.files.Lock.acquire(io, env.dir, "app.lock");
    lock.release(io);
}

test "termancy Lock: one holder at a time among racing takers" {
    // The pinned termancy reads a PID still being written (`93` of `932`)
    // as another process's, and asks the host whether it runs (`kill(pid,
    // 0)`, a stray call under the trap, and the host's answer without it):
    // only the fixed one, which reads it as no PID, keeps the race inside
    // the simulation.
    if (!try termancyIgnoresTornPid()) return error.SkipZigTest;
    try tardis.check(gpa, lockRace, .{ .iterations = 100 });
}

/// Takes the lock, and power fails at a drawn point of it. What the file
/// holds then may be nothing, the PID whole, zeros (a file system that kept
/// the file's size and not its data), or a prefix of the PID (a power loss
/// between the two parts of a short write); termancy must read the last two
/// as no PID. It never names another process; and once the stale-lock grace has passed
/// the lock can be taken again, unless the file names this very process
/// (the one real process lives on through the simulated reboot, where a real
/// one would have a new PID).
fn lockAfterPowerLoss(env: *Env) !void {
    const io = env.io;
    const Taker = struct {
        fn run(e: *Env) void {
            const lock = sys.files.Lock.acquire(e.io, e.dir, "app.lock") catch return;
            _ = lock;
        }
    };
    var t = try io.concurrent(Taker.run, .{env});
    io.sleep(.fromMicroseconds(try env.fuzz(u8)), .awake) catch {};
    _ = t.cancel(io);
    try env.crashAndReboot(.power_loss);
    const me = sys.process.currentId();
    const holder = try sys.files.Lock.owner(io, env.dir, "app.lock");
    try env.always("Lock: a lock file a power loss left names its holder or no one", holder == null or holder.? == me);
    if (holder != null) return;
    env.sometimes("Lock: a power loss left a lock file with no PID in it", blk: {
        var buf: [32]u8 = undefined;
        break :blk readOr(env, env.dir, "app.lock", &buf).len > 0;
    });
    io.sleep(sys.files.Lock.stale_grace, .awake) catch {};
    io.sleep(.fromMilliseconds(1), .awake) catch {};
    const lock = sys.files.Lock.acquire(io, env.dir, "app.lock") catch |err| {
        try env.always("Lock: a lock a power loss left half made is taken again after the grace", false);
        return err;
    };
    lock.release(io);
}

/// Found by this campaign: a power loss between the two parts of a short
/// write left a prefix of the PID (`93` of `932`), which termancy read as
/// PID 93, another process's, perhaps one that never exits, so the lock
/// was held for good. Fixed in termancy (a PID counts only with the newline
/// its writer ends it with). Told apart by what the termancy built against
/// makes of such a prefix.
fn termancyIgnoresTornPid() !bool {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "torn.lock", .data = "93" });
    return (try sys.files.Lock.owner(testing.io, tmp.dir, "torn.lock")) == null;
}

test "termancy Lock: a lock a power loss left half made is taken again" {
    const options: tardis.Options = .{ .iterations = 150, .personas = all_personas };
    if (try termancyIgnoresTornPid()) return tardis.check(gpa, lockAfterPowerLoss, options);
    // The pinned termancy predates the fix: the campaign must still find
    // the torn PID, until the pin moves past it. With NTFS no longer
    // refusing to delete an open file (revision 181) the same campaign
    // seed reaches it later than its first 150 runs.
    var o = options;
    o.iterations = 1500;
    o.report = false;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, lockAfterPowerLoss, o));
}

// ---------------------------------------------------------------------------
// cfg.Config: a watch loop (`changed`, then `reload`) against a writer
//
// The writer replaces the file with `sys.files.writeAtomic`, as `termancy
// cfg set` does; the watcher polls `changed` (size, modification time and
// inode, one stat) and reloads when it says so. Once the writer is done, the
// watcher must hold the last value: a change it never noticed is a setting
// that never takes effect.

const ConfigRace = struct {
    writes: u8 = 0,
    done: bool = false,
    failed: ?anyerror = null,

    fn write(env: *Env, race: *ConfigRace) void {
        // Always say so when done: a watcher waiting on a writer that gave up
        // would sleep forever in simulated time, which no deadlock check sees.
        defer race.done = true;
        const io = env.io;
        var text: [16]u8 = undefined;
        for (1..6) |n| {
            const line = std.fmt.bufPrint(&text, "level = {d}\n", .{n}) catch unreachable;
            sys.files.writeAtomic(io, env.dir, "app.toml", line, .{}) catch |err| {
                race.failed = err;
                return;
            };
            race.writes = @intCast(n);
            const pause = env.fuzz(u8) catch 0;
            if (pause % 2 == 0) io.sleep(.fromMicroseconds(pause), .awake) catch {};
            // Now and then a pause past termancy's racy window, so the
            // watcher's stamp settles and it goes back to one stat a look.
            if (pause % 16 == 1) io.sleep(.fromSeconds(3), .awake) catch {};
        }
    }
};

fn configWatch(env: *Env) !void {
    const io = env.io;
    try sys.files.writeAtomic(io, env.dir, "app.toml", "level = 0\n", .{});
    var config = cfg.Config.init(env.allocator);
    defer config.deinit();
    try config.loadFile(io, env.dir, "app.toml", null, null);
    var arena: std.heap.ArenaAllocator = .init(env.allocator);
    defer arena.deinit();
    var race: ConfigRace = .{};
    var writer = try io.concurrent(ConfigRace.write, .{ env, &race });
    // On an error out of the loop: the writer stopped, not left running.
    var awaited = false;
    defer if (!awaited) writer.cancel(io);
    var reloads_while_writing: u32 = 0;
    while (!race.done) {
        if (config.changed(io)) {
            _ = try config.reload(io, arena.allocator(), null);
            reloads_while_writing += 1;
        }
        const wait = try env.fuzz(u8);
        io.sleep(if (wait % 16 == 0) .fromSeconds(1) else .fromMicroseconds(1 + wait / 4), .awake) catch {};
    }
    writer.await(io);
    awaited = true;
    if (race.failed) |err| {
        std.debug.print("writeAtomic failed after {d} writes: {t}\n", .{ race.writes, err });
        return err;
    }
    try testing.expectEqual(@as(u8, 5), race.writes);
    // The last look: whatever the watcher missed, it sees now.
    if (config.changed(io)) _ = try config.reload(io, arena.allocator(), null);
    env.sometimes("Config: reloaded while the writer wrote", reloads_while_writing > 0);
    const level = try config.getInt(u8, "level");
    try env.always("Config: a watch loop ends with the last value written", level != null and level.? == 5);
}

test "termancy Config: a watch loop never misses the last write" {
    const options: tardis.Options = .{ .iterations = 200, .personas = all_personas };
    // Found here: two writes of one size in one clock tick, the second onto
    // the inode number the first freed, left `changed`'s stamp as it was and
    // the watcher on the old value. termancy's fix compares the bytes of a
    // file read within `racy_window_ns` of its modification; until the pin
    // takes it, the campaign must still find the miss.
    if (@hasDecl(cfg.Config, "racy_window_ns")) return tardis.check(gpa, configWatch, options);
    var o = options;
    o.report = false;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, configWatch, o));
}

// ---------------------------------------------------------------------------
// sys.update.install

fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    comptime {
        var out: [text.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        const final = out;
        return &final;
    }
}

const old_exe = repeat("old-binary-v1", 64);
const new_exe = repeat("new-binary-v2", 80);

fn reject(context: ?*anyopaque, io: Io, dir: Io.Dir, exe_path: []const u8) error{Rejected}!void {
    _ = context;
    _ = io;
    _ = dir;
    _ = exe_path;
    return error.Rejected;
}

fn setUpOld(env: *Env) !void {
    const io = env.io;
    var f = try env.dir.createFile(io, "app", .{});
    defer f.close(io);
    try f.writeStreamingAll(io, old_exe);
    try f.sync(io);
    var d = try env.dir.openFile(io, ".", .{});
    defer d.close(io);
    try d.sync(io);
}

fn exeIsOldOrNew(env: *Env) !void {
    var buf: [new_exe.len + 16]u8 = undefined;
    const got = readOr(env, env.dir, "app", &buf);
    try env.always("install: the executable is the old or the new build after power loss", std.mem.eql(u8, got, old_exe) or std.mem.eql(u8, got, new_exe));
}

/// Power loss at a random point during an install.
fn installCrash(env: *Env, comptime strategy: sys.update.Strategy) !void {
    const io = env.io;
    try setUpOld(env);
    const Installer = struct {
        fn run(i: Io, dir: Io.Dir) void {
            sys.update.install(i, dir, "app", new_exe, .{ .strategy = strategy }) catch {};
        }
    };
    var task = try io.concurrent(Installer.run, .{ io, env.dir });
    const delay = try env.fuzz(u16);
    io.sleep(.fromMicroseconds(delay), .awake) catch {};
    _ = task.cancel(io);
    try env.crashAndReboot(.power_loss);
    // What termancy documents for start-up.
    try sys.update.removeLeftovers(io, env.dir, "app");
    try exeIsOldOrNew(env);
}

fn installCrashRenameOver(env: *Env) !void {
    return installCrash(env, .rename_over);
}

fn installCrashMoveAside(env: *Env) !void {
    return installCrash(env, .move_aside);
}

test "termancy install (rename_over): the executable survives power loss mid-install" {
    try tardis.check(gpa, installCrashRenameOver, .{ .limits = big_stacks, .iterations = 150, .personas = all_personas });
}

test "termancy install (move_aside): the executable survives power loss mid-install" {
    // `move_aside` renames the running image to `<exe>.old`, then `<exe>.new`
    // over the name; a crash between the two can leave only `<exe>.old`.
    // Failed before `removeLeftovers` put `.old` back: it deleted it.
    // On a Windows host `renameImage` calls `MoveFileExW` directly, outside
    // `std.Io`, so this only runs elsewhere.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try tardis.check(gpa, installCrashMoveAside, .{ .limits = big_stacks, .iterations = 300, .personas = all_personas });
}

/// The accept hook rejects the new build, `install` rolls back, and then
/// the power fails.
fn rejectedThenCrash(env: *Env, comptime property: enum { intact, rolled_back }) !void {
    const io = env.io;
    try setUpOld(env);
    try testing.expectError(error.Rejected, sys.update.install(io, env.dir, "app", new_exe, .{
        .strategy = .rename_over,
        .accept = .{ .run = reject },
    }));
    try env.crashAndReboot(.power_loss);
    var buf: [new_exe.len + 16]u8 = undefined;
    const got = readOr(env, env.dir, "app", &buf);
    switch (property) {
        .intact => try env.always("install: after a rollback and power loss the executable is intact", std.mem.eql(u8, got, old_exe) or std.mem.eql(u8, got, new_exe)),
        .rolled_back => try env.always("install: a rejected build stays rolled back after power loss", std.mem.eql(u8, got, old_exe)),
    }
}

fn rejectedIntact(env: *Env) !void {
    return rejectedThenCrash(env, .intact);
}

fn rejectedRolledBack(env: *Env) !void {
    return rejectedThenCrash(env, .rolled_back);
}

/// `rollBack` goes through `renameImage`, which on a Windows host calls
/// `MoveFileExW` directly (outside `std.Io`), so it cannot run simulated.
fn skipOnWindowsHost() !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

test "termancy install: the executable stays intact through a rollback and power loss" {
    // Failed on XFS (rename does not flush data) before the rollback copy
    // was synced: it came from `Dir.copyFile`, which never syncs, so a power
    // loss kept the rollback rename and lost the copy's data.
    try skipOnWindowsHost();
    try tardis.check(gpa, rejectedIntact, .{ .limits = big_stacks, .iterations = 100, .personas = all_personas });
}

test "termancy install: a rejected build stays rolled back after power loss" {
    // Failed on ext4 before the directory was synced after the rollback: a
    // crash kept the swap to the rejected build and lost the rename undoing it.
    try skipOnWindowsHost();
    try tardis.check(gpa, rejectedRolledBack, .{ .limits = big_stacks, .iterations = 100, .personas = all_personas });
}

// ---------------------------------------------------------------------------
// sys.web.Server under a hostile peer (`tardis.peer`)
//
// termancy's web server (HTTP/1.1, then WebSocket) runs on `std.Io`, so it
// runs simulated unchanged, on node 1 at 10.0.0.2:8080. The peer speaks
// HTTP requests and WebSocket frames, generated, mutated and flooded, and
// a few named attacks. The properties: no session without the token; the
// server's heap stays bounded; a connection that stalls is hung up on; and
// an honest browser still gets a session after the attack.

const web = sys.web;
const web_port = 8080;
const web_token = "0123456789abcdef0123456789abcdef";
const web_host = "10.0.0.2:8080";
const web_origin = "http://" ++ web_host;

fn webEcho(_: ?*anyopaque, s: *web.Server.Session) anyerror!void {
    while (true) switch (try s.next(.none)) {
        .data => |bytes| s.write(bytes) catch return,
        .closed => return,
        else => {},
    };
}

const web_config: web.Server.Config = .{
    .handler = webEcho,
    .token = web_token,
    .max_sessions = 4,
    .head_timeout = .fromMilliseconds(500),
    .idle_timeout = .fromSeconds(2),
    .ping_interval = .fromSeconds(1),
};

fn webServer(io: Io, gpa_node: std.mem.Allocator) !void {
    const any: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = web_port } };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    try web.Server.serve(gpa_node, io, &listener, &web_config);
}

/// HTTP/1.1 requests and WebSocket frames, as a browser or an attacker
/// would send them. `Token` says which credentials a request may carry.
fn WebProtocol(comptime Token: type) type {
    return struct {
        pub const Message = union(enum) {
            request: struct {
                target: enum { root, ws, page, elsewhere },
                token: Token,
                origin: enum { same, other, none },
                upgrade: bool,
                junk_headers: u4,
            },
            frame: struct { opcode: u4, fin: bool, masked: bool, len: u8 },
            /// A frame header that claims more than follows.
            lying_frame: struct { claim: enum { two_bytes, eight_bytes, top_bit } },
            raw: struct { bytes: [16]u8, len: u4 },
        };

        pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
            switch (msg) {
                .request => |r| {
                    const path = switch (r.target) {
                        .root => "/",
                        .ws => "/ws",
                        .page => "/page",
                        .elsewhere => "/elsewhere",
                    };
                    const kind = @tagName(r.token);
                    const token: []const u8 = if (std.mem.eql(u8, kind, "good"))
                        "?token=" ++ web_token
                    else if (std.mem.eql(u8, kind, "bad"))
                        "?token=0000000000000000000000000000000f"
                    else
                        "";
                    try w.print("GET {s}{s} HTTP/1.1\r\nhost: {s}\r\n", .{ path, token, web_host });
                    switch (r.origin) {
                        .same => try w.writeAll("origin: " ++ web_origin ++ "\r\n"),
                        .other => try w.writeAll("origin: http://evil.example\r\n"),
                        .none => {},
                    }
                    if (r.upgrade) try w.writeAll("upgrade: websocket\r\nconnection: upgrade\r\nsec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n");
                    for (0..r.junk_headers) |i| try w.print("x-junk-{d}: {d}\r\n", .{ i, i });
                    try w.writeAll("\r\n");
                },
                .frame => |f| {
                    const len: u8 = @min(f.len, 125);
                    try w.writeByte((if (f.fin) @as(u8, 0x80) else 0) | f.opcode);
                    try w.writeByte((if (f.masked) @as(u8, 0x80) else 0) | len);
                    if (f.masked) try w.writeAll(&.{ 1, 2, 3, 4 });
                    try w.splatByteAll('m', len);
                },
                .lying_frame => |l| {
                    try w.writeByte(0x82);
                    switch (l.claim) {
                        .two_bytes => try w.writeAll(&.{ 0x80 | 126, 0xff, 0xff }),
                        .eight_bytes => try w.writeAll(&.{ 0x80 | 127, 0, 0, 0, 1, 0, 0, 0, 0 }),
                        .top_bit => try w.writeAll(&.{ 0x80 | 127, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }),
                    }
                    try w.writeAll(&.{ 1, 2, 3, 4, 'x' });
                },
                .raw => |r| try w.writeAll(r.bytes[0..@min(r.len, r.bytes.len)]),
            }
        }

        /// An HTTP response is its head and its `content-length`; after a
        /// 101, the server's WebSocket frames (never masked).
        pub fn replyLength(b: []const u8) ?usize {
            if (std.mem.startsWith(u8, b, "HTTP/")) {
                const end = std.mem.indexOf(u8, b, "\r\n\r\n") orelse return null;
                var length: usize = 0;
                var lines = std.mem.splitSequence(u8, b[0..end], "\r\n");
                while (lines.next()) |line| {
                    const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                    if (!std.ascii.eqlIgnoreCase(line[0..colon], "content-length")) continue;
                    length = std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10) catch 0;
                }
                return end + 4 + length;
            }
            if (b.len < 2) return null;
            const len7 = b[1] & 0x7f;
            if (len7 < 126) return 2 + @as(usize, len7);
            if (len7 == 126) {
                if (b.len < 4) return null;
                return 4 + @as(usize, std.mem.readInt(u16, b[2..4], .big));
            }
            if (b.len < 10) return null;
            const n = std.mem.readInt(u64, b[2..10], .big);
            return if (n > 1 << 20) 0 else 10 + @as(usize, @intCast(n));
        }

        pub fn classify(frame: []const u8) tardis.peer.Reply {
            if (std.mem.startsWith(u8, frame, "HTTP/1.1 101")) return .{ .kind = .application };
            if (std.mem.startsWith(u8, frame, "HTTP/")) return .{};
            if (frame.len < 2) return .{};
            return switch (frame[0] & 0x0f) {
                0x8 => .{ .kind = .terminal },
                0x1, 0x2 => .{ .kind = .application },
                else => .{},
            };
        }

        pub const attacks = struct {
            /// A request a byte at a time, too slowly to finish within
            /// `head_timeout` (slowloris): the server must hang up.
            pub fn slowloris(p: anytype) !void {
                p.violated();
                const msg: Message = .{ .request = .{ .target = .root, .token = .none, .origin = .none, .upgrade = false, .junk_headers = 15 } };
                try p.drip(msg, 50 * std.time.ns_per_ms);
            }

            /// A request head with thousands of headers.
            pub fn header_flood(p: anytype) !void {
                try p.sendRaw("GET / HTTP/1.1\r\nhost: " ++ web_host ++ "\r\n");
                var line: [32]u8 = undefined;
                const n = 1000 + p.draw(3000);
                var i: u64 = 0;
                while (i < n) : (i += 1) {
                    const l = std.fmt.bufPrint(&line, "x-{d}: {d}\r\n", .{ i, i }) catch unreachable;
                    try p.sendRaw(l);
                }
                try p.sendRaw("\r\n");
            }
        };
    };
}

const Credential = enum { good, bad, none };
const NoCredential = enum { bad, none };

const WebAny = tardis.peer.Peer(WebProtocol(Credential));
const WebNoToken = tardis.peer.Peer(WebProtocol(NoCredential));

/// A browser with the token: its socket opens (101) and takes a message.
fn honestBrowser(env: *Env) !void {
    var c: web.Client = undefined;
    var attempts: u32 = 0;
    while (true) : (attempts += 1) {
        const status = try c.open(env.io, env.address(1, web_port), "/ws?token=" ++ web_token, web_origin);
        if (status == 101) break;
        c.close();
        // Sessions the attack opened end when their sockets close; the
        // server may not have seen that yet.
        if (status != 503 or attempts == 20) return error.Refused;
        try env.io.sleep(.fromMilliseconds(20), .awake);
    }
    defer c.close();
    try c.send(.binary, "hello");
}

const web_bounds: tardis.peer.Bounds = .{ .heap_growth_bytes_max = 2 * 1024 * 1024 };

/// The random campaign over any credential, on several connections at
/// once (to reach `max_sessions`).
fn webCampaign(env: *Env) !void {
    try env.spawnOn(1, webServer, .{ env.io, env.nodeAllocator(1) });
    var peers: [3]WebAny = undefined;
    for (&peers, 0..) |*p, i| {
        errdefer for (peers[0..i]) |*q| q.finish();
        try p.connect(env, 1, web_port, .{ .close_wait_ns = 700 * std.time.ns_per_ms });
    }
    defer for (&peers) |*p| p.finish();
    for (&peers) |*p| p.attack() catch |err| switch (err) {
        error.PeerGone => {},
        else => return err,
    };
    for (&peers) |*p| p.finish();
    for (&peers) |*p| {
        try p.expectClosedAfterViolation(.{ .within_ns = 700 * std.time.ns_per_ms });
        try p.expectQuietAfterTerminal();
    }
    try peers[0].expectBounded(web_bounds);
    try tardis.peer.expectServes(env, "an honest browser gets a session after the attack", 3 * std.time.ns_per_s, honestBrowser, .{env});
}

/// Without the token, nothing: not one socket opened, whatever is sent.
fn webWithoutToken(env: *Env) !void {
    try env.spawnOn(1, webServer, .{ env.io, env.nodeAllocator(1) });
    var p: WebNoToken = undefined;
    try p.connect(env, 1, web_port, .{ .close_wait_ns = 700 * std.time.ns_per_ms });
    defer p.finish();
    try p.attack();
    p.finish();
    try env.always("no socket opens without the token", p.applicationReplies() == 0);
    try p.expectBounded(web_bounds);
}

const web_options: tardis.Options = .{ .nodes = 2, .limits = .{ .fiber_stack_bytes = 1024 * 1024, .tasks_max = 256 }, .iterations = 60, .swarm = false };

test "termancy web: no socket opens without the token, whatever the peer sends" {
    try tardis.check(gpa, webWithoutToken, web_options);
}

/// termancy's fix for spurious wakeups (`sys.event.waitSet`, branch
/// `fix/spurious-wakeups`). Before it, the server waited for a request's
/// head with `Io.Event.waitTimeout`, which also returns on a spurious
/// wakeup, and took that for its head timeout: a browser's connection was
/// dropped before its request was read, at random. The campaign found it
/// (the honest browser's `open` got `EndOfStream`).
const termancy_has_wakeup_fix = @hasDecl(sys, "event");

test "termancy web: the server survives a hostile campaign and still serves" {
    if (termancy_has_wakeup_fix) return tardis.check(gpa, webCampaign, web_options);
    // The pinned termancy predates the fix: the campaign must still find
    // the dropped connection, until the pin moves past it.
    var o = web_options;
    o.report = false;
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, webCampaign, o));
}

// ---------------------------------------------------------------------------
// sys.ssh.Server under a hostile peer, before authentication
//
// termancy's SSH server on node 1 at 10.0.0.2:2222. The peer speaks the
// version exchange and unencrypted binary packets (RFC 4253 §6), what
// anyone may send before a key exchange: generated, mutated and flooded
// packets, version lines, and packet headers that claim a length and then
// stall. The properties: what the server holds for connections that have
// not logged in stays bounded by what they sent, and an honest client
// still logs in and runs a command after the attack.

const ssh = sys.ssh;
const ssh_port = 2222;

fn sshHandler(_: ?*anyopaque, s: *ssh.Server.Session) anyerror!void {
    s.write("ok\n") catch {};
}

fn sshServer(io: Io, gpa_node: std.mem.Allocator) !void {
    const config: ssh.Server.Config = .{
        .host_key = .fromSeed(@splat(7)),
        .handler = sshHandler,
        .anyone = true,
        .login_timeout = .fromSeconds(1),
    };
    const any: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = ssh_port } };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    try ssh.Server.serve(gpa_node, io, &listener, &config);
}

const SshPre = struct {
    pub const Message = union(enum) {
        /// A binary packet before any key exchange: length, padding length,
        /// a message type and payload, and padding to a multiple of 8.
        packet: struct { kind: u8, payload: [24]u8, len: u5 },
        /// A packet header that claims `claim` bytes and sends none of them.
        stalled_header: struct { claim: enum { max, over, small, zero } },
        version: struct { good: bool, extra: u8 },
        raw: struct { bytes: [16]u8, len: u4 },
    };

    pub const preface: []const u8 = "SSH-2.0-tardis\r\n";
    pub const length_fields: []const tardis.peer.LengthField = &.{.{ .offset = 0, .bytes = 4 }};

    pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
        switch (msg) {
            .packet => |p| {
                const body = p.payload[0..@min(p.len, p.payload.len)];
                const plen: usize = 1 + body.len;
                var padding: usize = 8 - (5 + plen) % 8;
                if (padding < 4) padding += 8;
                try w.writeInt(u32, @intCast(1 + plen + padding), .big);
                try w.writeByte(@intCast(padding));
                try w.writeByte(p.kind);
                try w.writeAll(body);
                try w.splatByteAll(0, padding);
            },
            .stalled_header => |h| try w.writeInt(u32, switch (h.claim) {
                .max => 256 * 1024,
                .over => 256 * 1024 + 1,
                .small => 12,
                .zero => 0,
            }, .big),
            .version => |v| {
                try w.writeAll(if (v.good) "SSH-2.0-again" else "SSH-1.5-old");
                try w.splatByteAll('x', v.extra);
                try w.writeAll("\r\n");
            },
            .raw => |r| try w.writeAll(r.bytes[0..@min(r.len, r.bytes.len)]),
        }
    }

    /// The server's version line, then its packets (unencrypted until a key
    /// exchange this peer never finishes).
    pub fn replyLength(b: []const u8) ?usize {
        if (std.mem.startsWith(u8, b, "SSH-")) {
            const end = std.mem.indexOf(u8, b, "\r\n") orelse return null;
            return end + 2;
        }
        if (b.len < 4) return null;
        const n = std.mem.readInt(u32, b[0..4], .big);
        return if (n == 0 or n > 1 << 20) 0 else 4 + @as(usize, n);
    }

    pub fn classify(frame: []const u8) tardis.peer.Reply {
        // SSH_MSG_DISCONNECT ends the connection.
        if (frame.len > 5 and !std.mem.startsWith(u8, frame, "SSH-") and frame[5] == 1) return .{ .kind = .terminal };
        return .{};
    }

    pub const attacks = struct {
        /// A header that claims the largest packet and then stalls: what
        /// does the server set aside for 4 bytes?
        pub fn stalled_maximum(p: anytype) !void {
            try p.send(.{ .stalled_header = .{ .claim = .max } });
        }
    };
};

const SshPeer = tardis.peer.Peer(SshPre);

fn acceptAnyHostKey(_: ?*anyopaque, _: ssh.keys.PublicKey) bool {
    return true;
}

/// An honest client logs in and runs a command.
fn honestSsh(env: *Env) !void {
    const io = env.io;
    const gpa_client = env.allocator;
    const stream = try env.address(1, ssh_port).connect(io, .{ .mode = .stream });
    const client = ssh.Client.connect(gpa_client, io, stream, .{ .user = "honest", .verify_host_key = acceptAnyHostKey }) catch |err| {
        stream.close(io);
        return err;
    };
    defer client.close();
    const result = try client.run(gpa_client, "hello");
    defer result.deinit(gpa_client);
}

/// Connections that have not logged in, each with a header claiming the
/// largest packet (256 KiB) and nothing after it: the server may hold its
/// fixed cost per connection and a piece of the packet, not the packet.
/// Before termancy's fix (`fix/spurious-wakeups`, `transport.readPacket`)
/// it set aside the whole claimed length: four connections that had sent
/// 80 bytes made it hold 1.5 MB; with the default 256 connections, about
/// 100 MB for 20 KB sent, before any login. Now about 25 KB each.
const ssh_stalled_bytes_max = 32 * 1024;

fn sshStalled(env: *Env) !void {
    try env.spawnOn(1, sshServer, .{ env.io, env.nodeAllocator(1) });
    var peers: [4]SshPeer = undefined;
    for (&peers, 0..) |*p, i| {
        errdefer for (peers[0..i]) |*q| q.finish();
        try p.connect(env, 1, ssh_port, .{ .close_wait_ns = 10 * std.time.ns_per_ms });
    }
    defer for (&peers) |*p| p.finish();
    for (&peers) |*p| SshPre.attacks.stalled_maximum(p) catch {};
    // Long enough for every header to arrive, short of the login timeout.
    try env.io.sleep(.fromMilliseconds(100), .awake);
    const growth = peers[0].heapGrowth();
    if (termancy_has_wakeup_fix) {
        try env.always("a connection that stalls before login holds at most 32 KiB", growth <= peers.len * ssh_stalled_bytes_max);
    } else {
        // The pinned termancy predates the fix: each claimed packet is held.
        try env.always("the pinned termancy still holds each claimed packet", growth > peers.len * 256 * 1024);
    }
}

fn sshCampaign(env: *Env) !void {
    try env.spawnOn(1, sshServer, .{ env.io, env.nodeAllocator(1) });
    var p: SshPeer = undefined;
    try p.connect(env, 1, ssh_port, .{ .close_wait_ns = 50 * std.time.ns_per_ms });
    defer p.finish();
    try p.attack();
    p.finish();
    try p.expectQuietAfterTerminal();
    try tardis.peer.expectServes(env, "an honest client logs in after the attack", 3 * std.time.ns_per_s, honestSsh, .{env});
}

const ssh_options: tardis.Options = .{ .nodes = 2, .limits = .{ .fiber_stack_bytes = 1024 * 1024, .tasks_max = 128 }, .iterations = 30, .swarm = false };

test "termancy ssh: connections that stall before login hold little" {
    try tardis.check(gpa, sshStalled, ssh_options);
}

test "termancy ssh: the server survives a hostile peer before login and still serves" {
    try tardis.check(gpa, sshCampaign, ssh_options);
}
