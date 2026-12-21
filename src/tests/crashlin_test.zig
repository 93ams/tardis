//! plan4.md M1 (revision 193): crash refinement. A store's history across
//! power losses, checked against a model whose crash may keep the synced
//! entries plus any prefix of the rest (`lin.Log`).

const std = @import("std");
const tardis = @import("../root.zig");
const lin = tardis.lin;
const Log = lin.Log;
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

/// One record per sector: a power loss keeps or loses each on its own.
const record_bytes = 512;
const appends_max = 20;

const Recovery = enum {
    /// Stops at the first record whose checksum fails and cuts the file
    /// there: what it keeps is a prefix.
    stops_at_first_bad,
    /// Skips a bad record and reads on (bug: a lost record in the middle
    /// leaves a later one without it).
    skips_bad,
};

fn checksum(v: u64) u64 {
    return std.hash.Wyhash.hash(0x7265636f7264, std.mem.asBytes(&v));
}

const Store = struct {
    file: Io.File,
    values: [Log.capacity]u64 = undefined,
    len: usize = 0,
    end: u64 = 0,
    /// Entries known durable: after a sync that succeeded, or a recovery.
    synced: usize = 0,

    /// Recovers the log, retrying a recovery an injected error stopped.
    fn open(env: *Env, recovery: Recovery) !Store {
        var attempts: u32 = 0;
        while (true) : (attempts += 1) {
            return openOnce(env, recovery) catch |err| {
                if (attempts == 100) return err;
                continue;
            };
        }
    }

    fn openOnce(env: *Env, recovery: Recovery) !Store {
        const io = env.io;
        var s: Store = .{ .file = try env.dir.createFile(io, "log", .{ .read = true, .truncate = false }) };
        errdefer s.file.close(io);
        var buf: [record_bytes]u8 = undefined;
        var off: u64 = 0;
        while (s.len < appends_max) {
            const n = try s.file.readPositionalAll(io, &buf, off);
            if (n < record_bytes) break;
            const v = std.mem.readInt(u64, buf[0..8], .little);
            off += record_bytes;
            if (std.mem.readInt(u64, buf[8..16], .little) != checksum(v)) switch (recovery) {
                .stops_at_first_bad => {
                    off -= record_bytes;
                    break;
                },
                .skips_bad => continue,
            };
            s.values[s.len] = v;
            s.len += 1;
        }
        s.end = off;
        s.synced = s.len;
        if (recovery == .stops_at_first_bad) {
            // A stale record after the cut must not come back later.
            try s.file.setLength(io, off);
            try s.file.sync(io);
        }
        return s;
    }

    fn append(s: *Store, io: Io, v: u64) !void {
        var buf: [record_bytes]u8 = @splat(0);
        std.mem.writeInt(u64, buf[0..8], v, .little);
        std.mem.writeInt(u64, buf[8..16], checksum(v), .little);
        try s.file.writePositionalAll(io, &buf, s.end);
        s.end += record_bytes;
        s.values[s.len] = v;
        s.len += 1;
    }

    fn contents(s: *const Store) Log.Output {
        return .{ .contents = .{ .len = s.len, .digest = Log.digest(s.values[0..s.len]) } };
    }
};

fn read(h: *lin.History(Log), s: *const Store) !void {
    h.ok(try h.invoke(0, .read), s.contents());
}

/// A crash (or, after an I/O error, a restart) and the recovery after it.
fn restart(env: *Env, h: *lin.History(Log), s: *Store, recovery: Recovery, mode: tardis.CrashMode, survived: *bool) !void {
    const synced = s.synced;
    try h.crash(0);
    try env.crashAndReboot(mode);
    s.* = try Store.open(env, recovery);
    if (s.len > synced) survived.* = true;
    try read(h, s);
}

fn run(env: *Env, recovery: Recovery) !void {
    const io = env.io;
    var h = lin.History(Log).init(gpa);
    defer h.deinit();
    // The file is there before the run, so a power loss cannot take its
    // name away.
    try env.seedFile("log", "");
    var s = try Store.open(env, recovery);
    var next: u64 = 1;
    // An entry no sync had made durable was there after a crash.
    var survived = false;
    for (0..32) |_| {
        switch ((try env.fuzz(u8)) % 8) {
            0...3 => if (next <= appends_max) {
                const id = try h.invoke(0, .{ .append = next });
                next += 1;
                if (s.append(io, next - 1)) h.ok(id, .ok) else |_| {
                    // The record may still reach the disk: the append is
                    // left pending, and the store restarts rather than
                    // write over it.
                    try restart(env, &h, &s, recovery, .process_crash, &survived);
                }
            },
            4 => {
                const id = try h.invoke(0, .sync);
                if (s.file.sync(io)) {
                    h.ok(id, .ok);
                    s.synced = s.len;
                } else |_| try restart(env, &h, &s, recovery, .process_crash, &survived);
            },
            5 => try restart(env, &h, &s, recovery, .power_loss, &survived),
            else => try read(&h, &s),
        }
    }
    try restart(env, &h, &s, recovery, .power_loss, &survived);
    defer s.file.close(io);
    // The bug's test expects the violation; print only the other's.
    try lin.expectLinearizable(gpa, Log, &h, recovery == .stops_at_first_bad);
    env.sometimes("an unsynced append survived a crash", survived);
}

test "crash refinement: a log cut at its first bad record keeps a prefix (revision 193)" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try run(env, .stops_at_first_bad);
        }
    }.body, .{
        .iterations = 100,
        .personas = &.{ .linux_ext4, .linux_xfs, .posix_strict },
        // Failed writes and syncs: the store restarts, and the operation
        // that failed stays pending.
        .faults = .{ .io_error_ppm = 20_000 },
    });
}

test "crash refinement: a log that skips a bad record is found (revision 193)" {
    const r = tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try run(env, .skips_bad);
        }
    }.body, .{ .iterations = 200, .personas = &.{.linux_ext4}, .report = false });
    try testing.expectError(error.NotLinearizable, r);
}
