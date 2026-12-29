//! The crash model held to what real filesystems leave after a power cut:
//! `scripts/powercut/vm.py` does the steps of random programs on a real
//! kernel, cuts the power at every write the disk gets, and notes what is
//! there after the next mount. Each of those outcomes has to be one the
//! model can give at the same place. An outcome it cannot give is
//! something a program may lose on a real machine and never in simulation.

const std = @import("std");
const vfs = @import("../model/vfs.zig");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const decide = @import("../sim/decide.zig");
const testing = std.testing;
const root = vfs.root_inode;

const steps_max = 32;
const file_max = 32768;

const Words = std.mem.TokenIterator(u8, .scalar);

fn number(w: *Words) !u64 {
    return std.fmt.parseInt(u64, w.next() orelse return error.BadData, 10);
}

/// A directory in which nothing changes.
const above = "above";

/// One line of a program: `scripts/powercut/ops.zig` says what they mean.
fn step(v: *vfs.Vfs, line: []const u8) !void {
    var w = std.mem.tokenizeScalar(u8, line, ' ');
    const at = std.mem.indexOfScalar(u8, line, '@') orelse return error.BadData;
    v.now_ns = 1000 * try std.fmt.parseInt(u64, line[at + 1 ..], 10);
    const what = w.next().?[0];
    if (what == 'z') return;
    if (what == 'd') return v.sync(root);
    if (what == 'e') return v.sync(try v.lookup(root, above));
    const f = w.next().?;
    switch (what) {
        'c' => _ = try v.createFile(root, f, .{ .exclusive = true }),
        'u' => try v.deleteFile(root, f),
        'r' => try v.rename(root, f, root, w.next().?),
        'l' => try v.hardLink(try v.lookup(root, f), root, w.next().?),
        't' => {
            const ino = try v.lookup(root, f);
            const h = try v.openHandle(ino, false, true);
            try v.setLength(ino, try number(&w));
            v.closeHandle(h);
        },
        // The length set, then written from its start and closed.
        's' => {
            const ino = try v.lookup(root, f);
            const h = try v.openHandle(ino, false, true);
            try v.setLength(ino, try number(&w));
            const len: usize = @intCast(try number(&w));
            var bytes: [file_max]u8 = undefined;
            @memset(bytes[0..len], w.next().?[0]);
            _ = try v.write(ino, 0, bytes[0..len]);
            v.closeHandle(h);
        },
        'f' => v.sync(try v.lookup(root, f)),
        'y' => v.dataSync(try v.lookup(root, f)),
        // Opened with `O_TRUNC`, written and closed.
        'o' => {
            const ino = try v.lookup(root, f);
            const len: usize = @intCast(try number(&w));
            var bytes: [file_max]u8 = undefined;
            @memset(bytes[0..len], w.next().?[0]);
            const h = try v.openHandle(ino, false, true);
            try v.setLength(ino, 0);
            _ = try v.write(ino, 0, bytes[0..len]);
            v.closeHandle(h);
        },
        'w' => {
            const offset = try number(&w);
            const len: usize = @intCast(try number(&w));
            var bytes: [file_max]u8 = undefined;
            @memset(bytes[0..len], w.next().?[0]);
            const ino = try v.lookup(root, f);
            const h = try v.openHandle(ino, false, true);
            _ = try v.write(ino, offset, bytes[0..len]);
            v.closeHandle(h);
        },
        else => return error.BadData,
    }
}

/// What a crash left, or what a line of data says one left: by name.
const Files = struct {
    const names = "abcdefghk";
    size: [names.len]?usize = @splat(null),
    ino: [names.len]vfs.InodeId = undefined,
    bytes: [names.len][file_max]u8 = undefined,

    fn of(f: *Files, v: *vfs.Vfs) void {
        for (names, 0..) |name, i| {
            f.size[i] = null;
            const ino = v.lookup(root, &.{name}) catch continue;
            f.ino[i] = ino;
            f.size[i] = @intCast(v.inode(ino).cur_len_bytes);
            @memset(&f.bytes[i], 0);
            _ = v.read(ino, 0, f.bytes[i][0..f.size[i].?]);
        }
    }

    /// `a:300:A100.200 b:0:`: name, size, then the bytes and how many of
    /// each (`.` is zero).
    fn parse(f: *Files, text: []const u8) !void {
        f.size = @splat(null);
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |file| {
            if (file.len < 4 or file[1] != ':') return error.BadData;
            const i = std.mem.indexOfScalar(u8, names, file[0]) orelse return error.BadData;
            const colon = std.mem.indexOfScalarPos(u8, file, 2, ':') orelse return error.BadData;
            const size = try std.fmt.parseInt(usize, file[2..colon], 10);
            @memset(&f.bytes[i], 0);
            var at: usize = 0;
            var k = colon + 1;
            while (k < file.len) {
                const byte = file[k];
                k += 1;
                const from = k;
                while (k < file.len and std.ascii.isDigit(file[k])) k += 1;
                const n = try std.fmt.parseInt(usize, file[from..k], 10);
                @memset(f.bytes[i][at..][0..n], if (byte == '.') 0 else byte);
                at += n;
            }
            if (at != size) return error.BadData;
            f.size[i] = size;
        }
    }

    /// Whether a crash that settled the names as in both can leave `f`,
    /// where one that keeps all data leaves `new`: each sector is that, or
    /// what the last sync left, or zeros where a truncation came since, and
    /// each length the new one or an older one (`v` is just before the
    /// crash).
    fn between(f: *const Files, new: *const Files, v: *vfs.Vfs, torn: bool) bool {
        for (0..names.len) |i| {
            if ((f.size[i] == null) != (new.size[i] == null)) return false;
            const size = f.size[i] orelse continue;
            if (size != new.size[i].?) {
                var k: usize = 0;
                while (v.olderLength(new.ino[i], k)) |len| : (k += 1) {
                    if (len == size) break;
                } else return false;
            }
            var old: [file_max]u8 = @splat(0);
            _ = v.readSynced(new.ino[i], &old);
            var cut = old;
            if (v.cutAt(new.ino[i])) |len| @memset(cut[@intCast(len)..], 0);
            const unit: usize = if (torn) 512 else file_max;
            var at: usize = 0;
            while (at < size) : (at += unit) {
                const n = @min(unit, size - at);
                const x = f.bytes[i][at..][0..n];
                if (std.mem.eql(u8, x, new.bytes[i][at..][0..n]) or std.mem.eql(u8, x, old[at..][0..n]) or std.mem.eql(u8, x, cut[at..][0..n])) continue;
                var k: usize = 0;
                var started: [file_max]u8 = undefined;
                while (v.readStarted(new.ino[i], k, &started)) : (k += 1) {
                    if (std.mem.eql(u8, x, started[at..][0..n])) break;
                } else return false;
            }
        }
        return true;
    }
};

const Result = struct { programs: u32 = 0, outcomes: u32 = 0, refused: u32 = 0 };

/// Tries every outcome in `data`; says which the model cannot give.
fn hold(data: []const u8, persona: vfs.Persona, say: bool) !Result {
    var v = try vfs.Vfs.init(testing.allocator, .{ .pages_max = 256, .file_pages_max = 8, .inodes_max = 32, .dentries_max = 64, .journal_max = 64, .handles_max = 8 }, persona);
    defer v.deinit();
    const files = try testing.allocator.alloc(Files, 2);
    defer testing.allocator.free(files);
    var result: Result = .{};
    var parts = std.mem.splitSequence(u8, data, "p ");
    while (parts.next()) |part| {
        if (part.len == 0) continue;
        result.programs += 1;
        var lines = std.mem.tokenizeAny(u8, part, "\r\n");
        const name = lines.next().?;
        var steps: [steps_max][]const u8 = undefined;
        var steps_len: usize = 0;
        while (lines.next()) |line| {
            if (line[0] != 'S') {
                steps[steps_len] = line;
                steps_len += 1;
                continue;
            }
            result.outcomes += 1;
            var w = std.mem.tokenizeScalar(u8, line[1..], ' ');
            const done: usize = @intCast(try number(&w));
            try files[0].parse(w.rest());
            if (try canLeave(&v, persona, steps[0..steps_len], done, files)) continue;
            result.refused += 1;
            if (say) std.debug.print("{t}: program {s}, after {d} steps: {s}\n", .{ persona, name, done, w.rest() });
        }
    }
    return result;
}

/// Whether a power cut after `done` steps, or while the next is under way,
/// can leave `files[0]`: tries every choice the model has.
fn canLeave(v: *vfs.Vfs, persona: vfs.Persona, steps: []const []const u8, done: usize, files: []Files) !bool {
    const ordered = persona.journalPrefixOnCrash();
    for (done..@min(done + 1, steps.len) + 1) |n| {
        // How many changes to names are kept, or which are not.
        var kept: u32 = 0;
        while (true) : (kept += 1) {
            var pending: u32 = 0;
            for ([_]?vfs.Keep{ .data, null }, 1..) |keep, i| {
                v.reset(persona);
                _ = try v.makeDir(root, above);
                v.sync(root);
                for (steps[0..n]) |line| try step(v, line);
                pending = v.journalPending();
                if (ordered) v.commitJournal(kept) else v.commitSome(~@as(u64, kept));
                var d = decide.Decider.init(0);
                _ = v.crashKeeping(.power_loss, &d, true, true, keep orelse break);
                files[i].of(v);
            }
            if (files[0].between(&files[1], v, !persona.atomicWrites())) return true;
            if (kept == if (ordered) pending else (@as(u32, 1) << @intCast(pending)) - 1) break;
        }
    }
    return false;
}

test "power cut: whatever a real ext4 left, the model can leave" {
    const r = try hold(@embedFile("powercut_ext4.txt"), .linux_ext4, true);
    try testing.expect(r.programs > 0 and r.outcomes > 0);
    try testing.expectEqual(@as(u32, 0), r.refused);
}

test "power cut: whatever a real XFS left, the model can leave" {
    const r = try hold(@embedFile("powercut_xfs.txt"), .linux_xfs, true);
    try testing.expect(r.programs > 0 and r.outcomes > 0);
    try testing.expectEqual(@as(u32, 0), r.refused);
}

test "power cut: whatever a real btrfs left, posix_strict can leave, and no ordered journal can" {
    const data = @embedFile("powercut_btrfs.txt");
    try testing.expectEqual(@as(u32, 0), (try hold(data, .posix_strict, true)).refused);
    try testing.expect((try hold(data, .linux_ext4, false)).refused > 0);
    try testing.expect((try hold(data, .linux_xfs, false)).refused > 0);
}

/// XFS begins to write a file out when its length changes, or at the close
/// after it was cut short, and not when it is renamed over another.
const resized =
    \\p 1
    \\c b @1
    \\w b 0 6000 A @2
    \\t b 3000 @3
    \\w b 0 3000 B @60000
    \\d @60001
    \\S 5 b:3000:A3000
    \\p 2
    \\c b @1
    \\w b 0 6000 A @2
    \\f b @3
    \\s b 1000 6000 B @4
    \\w b 0 6000 C @60000
    \\c c @60001
    \\d @60002
    \\S 7 b:6000:B6000 c:0:
;
// A new file has nothing to be cut short of.
const new_file =
    \\p 1
    \\c b @1
    \\s b 0 3000 A @2
    \\w b 0 3000 B @60000
    \\d @60001
    \\S 4 b:3000:A3000
;
const renamed =
    \\p 1
    \\c a @1
    \\c b @2
    \\w b 0 3000 A @3
    \\r b a @4
    \\w a 0 3000 B @60000
    \\d @60001
    \\S 6 a:3000:A3000
;

/// The `fdatasync` has committed the rename and `d`, so the `fsync` of `d`
/// has nothing to commit, and `c` is lost.
const committed =
    \\p 1
    \\c b @1
    \\f b @2
    \\r b a @40000
    \\c d @50000
    \\y a @60000
    \\c c @70000
    \\f d @80000
    \\S 7 a:0: d:0:
;

test "power cut: an fdatasync on XFS may have committed a rename" {
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 0 }, try hold(committed, .linux_xfs, true));
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 1 }, try hold(committed, .linux_ext4, false));
}

test "power cut: what XFS writes out by itself, and what it does not" {
    try testing.expectEqual(Result{ .programs = 2, .outcomes = 2, .refused = 0 }, try hold(resized, .linux_xfs, true));
    try testing.expectEqual(Result{ .programs = 2, .outcomes = 2, .refused = 2 }, try hold(resized, .linux_ext4, false));
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 1 }, try hold(new_file, .linux_xfs, false));
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 0 }, try hold(new_file, .linux_ext4, true));
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 1 }, try hold(renamed, .linux_xfs, false));
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 1, .refused = 0 }, try hold(renamed, .linux_ext4, true));
}

/// What was synced is there, on the persona that loses the most.
const synced =
    \\p 1
    \\c a @1
    \\w a 0 3000 A @2
    \\f a @3
    \\d @4
    \\S 4
    \\S 4 a:0:
    \\S 4 a:3000:.3000
;

test "power cut: a length the file had and has no more is told as a loss" {
    for (std.enums.values(vfs.Persona)) |persona| {
        var longer: usize = 0;
        for (0..100) |seed| {
            var v = try small(persona);
            defer v.deinit();
            const a = try v.createFile(root, "a", .{});
            _ = try v.write(a, 0, "AAA");
            v.sync(a);
            v.sync(root);
            try v.setLength(a, 9);
            try v.setLength(a, 3);
            var d = decide.Decider.init(seed);
            const report = v.crash(.power_loss, &d, true, true);
            if (v.inode(a).cur_len_bytes == 3) continue;
            longer += 1;
            try testing.expect(report.data_lost > 0);
        }
        try testing.expect((longer > 0) == !persona.atomicWrites());
    }
}

test "power cut: posix_strict keeps what was synced" {
    try testing.expectEqual(Result{ .programs = 1, .outcomes = 3, .refused = 3 }, try hold(synced, .posix_strict, false));
}

/// Outcomes nobody has measured, that the way ext4 works allows: a review
/// of the model found them refused.
const allowed =
    // Emptied after a sync and written again, then renamed over a file:
    // the length is kept, and what was synced before is gone.
    \\p 1
    \\c g @1
    \\c f @2
    \\w f 0 3000 A @3
    \\f f @4
    \\t f 0 @5
    \\w f 0 3000 B @6
    \\r f g @7
    \\d @8
    \\S 8 g:3000:.3000
    \\S 8 g:3000:B3000
    // An `fdatasync` in place may have committed `h`, and then the `fsync`
    // had nothing left to do; or it did not, and the `fsync` did.
    \\p 2
    \\c g @1
    \\w g 0 3000 A @2
    \\f g @3
    \\c h @20000
    \\w g 0 3000 B @40000
    \\y g @60000
    \\f g @80000
    \\S 7 g:3000:B3000 h:0:
    // The rename began to write what the file held then.
    \\p 3
    \\c g @1
    \\c f @2
    \\w f 0 3000 A @3
    \\r f g @4
    \\w g 0 3000 B @50000
    \\d @60000
    \\S 6 g:3000:A3000
;

/// And some it does not, whatever the choices.
const refused =
    \\p 1
    \\c g @1
    \\w g 0 3000 A @2
    \\f g @3
    \\c h @20000
    \\w g 0 3000 B @40000
    \\y g @60000
    \\f g @80000
    \\S 7 g:3000:B3000
    \\p 2
    \\c f @1
    \\w f 0 3000 A @2
    \\f f @3
    \\S 3
    \\S 3 f:3000:Z3000
    \\S 3 f:2999:A2999
    \\S 3 f:3000:.3000
    \\p 3
    \\c g @1
    \\c f @2
    \\w f 0 3000 A @3
    \\f f @4
    \\t f 1000 @5
    \\r f g @6
    \\d @7
    \\S 7 g:1000:.1000
    // After the periodic commit, `y a` may commit or not; if not, `f h` does.
    \\p 4
    \\c a @1
    \\w a 0 3000 A @2
    \\c h @6020000
    \\y a @6020100
    \\f h @6020200
    \\S 5 a:3000:A3000
    // Written in place, there is nothing to commit in `y g`: `k` waits
    // with `h`.
    \\p 5
    \\c g @1
    \\w g 0 3000 A @2
    \\f g @3
    \\c h @6020000
    \\w g 0 3000 B @6020100
    \\y g @6020200
    \\c k @6020300
    \\f h @6020400
    \\S 8 g:3000:B3000 h:0:
    // What was synced is not lost to what was there before it.
    \\p 6
    \\c f @1
    \\o f 3000 A @2
    \\o f 3000 B @3
    \\f f @4
    \\w f 0 3000 C @5
    \\S 5 f:3000:A3000
;

test "power cut: what ext4 may leave though it was not seen, and what it may not" {
    try testing.expectEqual(Result{ .programs = 3, .outcomes = 4, .refused = 0 }, try hold(allowed, .linux_ext4, true));
    try testing.expectEqual(Result{ .programs = 6, .outcomes = 9, .refused = 9 }, try hold(refused, .linux_ext4, false));
}

fn small(persona: vfs.Persona) !vfs.Vfs {
    return vfs.Vfs.init(testing.allocator, .{ .pages_max = 64, .file_pages_max = 8, .inodes_max = 8, .dentries_max = 16, .journal_max = 16, .handles_max = 4 }, persona);
}

test "power cut: what a truncation cut off does not come back when the file grows again" {
    const bytes: [3000]u8 = @splat('A');
    for (std.enums.values(vfs.Persona)) |persona| for ([_]?vfs.Keep{ .nothing, .data, .names, null }) |keep| for (0..64) |seed| {
        for ([_]bool{ false, true }) |before| {
            var v = try small(persona);
            defer v.deinit();
            _ = try v.createFile(root, "b", .{});
            const a = try v.createFile(root, "a", .{});
            _ = try v.write(a, 0, &bytes);
            v.sync(a);
            try v.setLength(a, 1000);
            try v.rename(root, "a", root, "b");
            v.sync(root);
            if (before) try v.setLength(a, 3000);
            var d = decide.Decider.init(seed);
            _ = v.crashKeeping(.power_loss, &d, seed % 2 == 0, true, keep orelse .drawn);
            const f = try v.lookup(root, "b");
            const len = v.inode(f).cur_len_bytes;
            // Where a rename keeps nothing, the synced file is a whole one.
            if (persona.renameFlushesLength() or persona.renameFlushesData()) {
                try v.setLength(f, 3000);
                var buf: [3000]u8 = undefined;
                _ = v.read(f, 0, &buf);
                try testing.expect(std.mem.allEqual(u8, buf[1000..], 0));
            } else try testing.expect(len == 1000 or len == 3000);
            try v.checkPageConservation();
        }
    };
}

test "power cut: a file emptied and written again as it was is at risk, on every persona" {
    const bytes: [3000]u8 = @splat('A');
    for (std.enums.values(vfs.Persona)) |persona| {
        var empty: usize = 0;
        for (0..64) |seed| {
            var v = try small(persona);
            defer v.deinit();
            const a = try v.createFile(root, "a", .{});
            _ = try v.write(a, 0, &bytes);
            v.sync(a);
            v.sync(root);
            try v.setLength(a, 0);
            _ = try v.write(a, 0, &bytes);
            const risk = v.atRisk(true);
            try testing.expect(risk.data_names_lost and risk.data_names_kept);
            var d = decide.Decider.init(seed);
            const report = v.crash(.power_loss, &d, !persona.atomicWrites(), true);
            if (v.inode(a).cur_len_bytes == bytes.len) continue;
            empty += 1;
            try testing.expect(report.survival(.power_loss) != .clean);
        }
        try testing.expect(empty > 0);
        // And told to lose it, it does.
        var v = try small(persona);
        defer v.deinit();
        const a = try v.createFile(root, "a", .{});
        _ = try v.write(a, 0, &bytes);
        v.sync(a);
        v.sync(root);
        try v.setLength(a, 0);
        _ = try v.write(a, 0, &bytes);
        var d = decide.Decider.init(0);
        _ = v.crashKeeping(.power_loss, &d, true, true, .nothing);
        try testing.expectEqual(@as(u64, 0), v.inode(a).cur_len_bytes);
    }
}

const sec = std.time.ns_per_s;

fn syncNames(env: *Env) !void {
    var d = try env.dir.openFile(env.io, ".", .{});
    defer d.close(env.io);
    try d.sync(env.io);
}

/// Sixteen other files are synced between a rename and the directory's
/// `fsync`, which has to keep the rename all the same.
fn published(env: *Env) !void {
    const io = env.io;
    var name: [2]u8 = undefined;
    var others: [16]std.Io.File = undefined;
    for (&others, 0..) |*f, i| f.* = try env.dir.createFile(io, try std.fmt.bufPrint(&name, "{c}", .{'A' + @as(u8, @intCast(i))}), .{});
    try env.dir.writeFile(io, .{ .sub_path = "conf", .data = "old" });
    try syncNames(env);
    for (others) |f| try f.writePositionalAll(io, "a line", 0);
    try io.sleep(.fromSeconds(31), .awake);
    {
        const t = try env.dir.createFile(io, "tmp", .{});
        defer t.close(io);
        try t.writePositionalAll(io, "new", 0);
        try t.sync(io);
    }
    for (others) |f| try f.writePositionalAll(io, "more", 100);
    try io.sleep(.fromSeconds(31), .awake);
    try env.dir.rename("tmp", env.dir, "conf", io);
    for (others, 0..) |f, i| {
        try f.sync(io);
        // A change between them, so that no two of them say the same.
        if (changes) try env.dir.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&name, "{c}", .{'a' + @as(u8, @intCast(i))}), .data = "" });
    }
    try syncNames(env);
    for (others) |f| f.close(io);
    try env.crashAndReboot(.power_loss);
    var buf: [8]u8 = undefined;
    const f = try env.dir.openFile(env.io, "conf", .{});
    defer f.close(env.io);
    try testing.expectEqualStrings("new", buf[0..try f.readPositionalAll(env.io, &buf, 0)]);
}
var changes = false;

test "power cut: a rename is kept by the directory's fsync, however many files were synced in between" {
    for ([_]bool{ false, true }) |c| {
        changes = c;
        try tardis.check(testing.allocator, published, .{ .iterations = 60, .personas = std.enums.values(tardis.Persona) });
    }
}

fn syncedAfterReboot(env: *Env) !void {
    const io = env.io;
    const f = try env.dir.createFile(io, "f", .{});
    const g = try env.dir.createFile(io, "g", .{});
    try g.sync(io);
    try syncNames(env);
    try f.writePositionalAll(io, "a record", 0);
    try io.sleep(.fromSeconds(6), .awake);
    try g.writePositionalAll(io, "a record", 0);
    (try env.dir.createFile(io, "h", .{})).close(io);
    try f.sync(io);
    try env.crashAndReboot(.power_loss);
    // What `f`'s sync may have kept is settled: it says nothing of this one.
    const again = try env.dir.openFile(env.io, "g", .{ .mode = .read_write });
    defer again.close(env.io);
    try again.sync(env.io);
}

test "power cut: a sync after the reboot commits nothing of before it" {
    try tardis.check(testing.allocator, syncedAfterReboot, .{ .iterations = 200, .personas = &.{ .linux_ext4, .linux_xfs } });
}

const three_pages: [12288]u8 = @splat('A');

test "power cut: no page is left past the length of a file cut back" {
    for (0..200) |seed| {
        var v = try small(.linux_ext4);
        defer v.deinit();
        const a = try v.createFile(root, "a", .{});
        v.sync(root);
        const h = try v.openHandle(a, false, true);
        try v.setLength(a, 0);
        _ = try v.write(a, 0, &three_pages);
        v.closeHandle(h);
        try v.setLength(a, 1000);
        var d = decide.Decider.init(seed);
        _ = v.crash(.power_loss, &d, false, true);
        // Made longer, synced, and read after another crash: zeros.
        try v.setLength(a, three_pages.len);
        v.sync(a);
        _ = v.crashKeeping(.power_loss, &d, false, true, .nothing);
        var buf: [three_pages.len]u8 = undefined;
        try testing.expectEqual(buf.len, v.read(a, 0, &buf));
        try testing.expect(std.mem.allEqual(u8, buf[1000..], 0));
    }
}

test "power cut: nor when no page is free to cut it in" {
    var cut: usize = 0;
    for (0..64) |seed| {
        // One file can take the whole pool.
        var v = try vfs.Vfs.init(testing.allocator, .{ .pages_max = 16, .file_pages_max = 16, .inodes_max = 8, .dentries_max = 16, .journal_max = 32, .handles_max = 8 }, .linux_ext4);
        defer v.deinit();
        const a = try v.createFile(root, "a", .{});
        const other = try v.createFile(root, "other", .{});
        _ = try v.write(a, 0, three_pages[0..4096]);
        v.sync(a);
        v.sync(root);
        try v.setLength(a, 1000);
        try v.setLength(a, 0);
        var at: u64 = 0;
        while (true) : (at += 4096) _ = v.write(other, at, three_pages[0..4096]) catch break;
        v.sync(other);
        var d = decide.Decider.init(seed);
        _ = v.crashKeeping(.power_loss, &d, false, false, .drawn);
        const len: usize = @intCast(v.inode(a).cur_len_bytes);
        if (len >= 4096) continue;
        cut += @intFromBool(len > 0);
        try v.setLength(a, 4096);
        var buf: [4096]u8 = undefined;
        try testing.expectEqual(buf.len, v.read(a, 0, &buf));
        try testing.expect(std.mem.allEqual(u8, buf[len..], 0));
    }
    try testing.expect(cut > 0);
}

test "power cut: a file emptied before a reboot is not closed as one after it" {
    for (0..200) |seed| {
        var v = try small(.linux_ext4);
        defer v.deinit();
        const a = try v.createFile(root, "a", .{});
        _ = try v.write(a, 0, "ZZZ");
        v.sync(a);
        _ = try v.openHandle(a, false, true);
        try v.setLength(a, 0);
        var d = decide.Decider.init(seed);
        _ = v.crashKeeping(.power_loss, &d, true, true, .all);
        const h = try v.openHandle(a, false, true);
        _ = try v.write(a, 0, "AAA");
        v.closeHandle(h);
        _ = try v.write(a, 0, "BBB");
        _ = v.crash(.power_loss, &d, true, true);
        var buf: [3]u8 = @splat(0);
        _ = v.read(a, 0, &buf);
        try testing.expect(!std.mem.eql(u8, &buf, "AAA"));
    }
}

test "power cut: an fsync that commits nothing takes nothing from the next one" {
    var v = try small(.linux_ext4);
    defer v.deinit();
    const g = try v.createFile(root, "g", .{});
    const f = try v.createFile(root, "f", .{});
    v.sync(root);
    v.now_ns = sec;
    _ = try v.write(g, 0, "AAA");
    v.sync(f);
    _ = try v.createFile(root, "h", .{});
    v.sync(g);
    var d = decide.Decider.init(0);
    _ = v.crashKeeping(.power_loss, &d, true, true, .nothing);
    _ = try v.lookup(root, "h");
}

// `TARDIS_POWERCUT=linux_xfs=FILE,FILE`: holds a persona to files `vm.py`
// has written.
test "power cut: outcomes named by TARDIS_POWERCUT" {
    const gpa = testing.allocator;
    const names = testing.environ.getAlloc(gpa, "TARDIS_POWERCUT") catch return error.SkipZigTest;
    defer gpa.free(names);
    const eq = std.mem.indexOfScalar(u8, names, '=') orelse return error.BadData;
    const persona = std.meta.stringToEnum(vfs.Persona, names[0..eq]) orelse return error.BadData;
    var it = std.mem.tokenizeScalar(u8, names[eq + 1 ..], ',');
    var refused_all: u32 = 0;
    while (it.next()) |file| {
        const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, gpa, .unlimited);
        defer gpa.free(data);
        const r = try hold(data, persona, true);
        std.debug.print("{s}: {d} programs, {d} outcomes, {d} refused\n", .{ file, r.programs, r.outcomes, r.refused });
        refused_all += r.refused;
    }
    try testing.expectEqual(@as(u32, 0), refused_all);
}
