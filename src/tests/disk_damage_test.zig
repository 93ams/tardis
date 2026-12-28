//! What a disk does without saying so (`FaultOptions.disk_lost_ppm`,
//! `disk_misplaced_ppm`, `disk_flip_ppm`, `read_flip_ppm`, `Calls.damage`,
//! `Calls.flip`; revision 205).

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const testing = std.testing;
const Env = tardis.Env;
const page = 4096;

/// No other fault: what is read back is what the disk made of it.
const calm: tardis.FaultOptions = .{ .short_io_ppm = 0 };

fn pages(file: Io.File, io: Io, out: []u8) !void {
    try testing.expectEqual(out.len, try file.readPositionalAll(io, out, 0));
}

/// A file of three pages, 'a', 'b' and 'c', synced, then its middle page
/// written 'x' and synced under `how`.
fn rewritten(env: *Env, how: tardis.DiskDamage, out: *[3 * page]u8) !Io.File {
    const io = env.io;
    const before = env.calls();
    const f = blk: {
        const f = try Io.Dir.cwd().createFile(io, "db", .{ .read = true });
        for ("abc", 0..) |c, i| try f.writePositionalAll(io, &@as([page]u8, @splat(c)), i * page);
        try f.sync(io);
        f.close(io);
        before.damage(.{ .path = "db" }, how, .{ .times = 1 });
        break :blk try Io.Dir.cwd().openFile(io, "db", .{ .mode = .read_write });
    };
    try f.sync(io); // nothing to write: not counted
    try f.writePositionalAll(io, &@as([page]u8, @splat('x')), page);
    try f.sync(io);
    try pages(f, io, out);
    return f;
}

fn kinds(out: *const [3 * page]u8) [3]u8 {
    return .{ out[0], out[page], out[2 * page] };
}

test "a lost page keeps what the disk held, for reads now and after a crash" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var out: [3 * page]u8 = undefined;
            const f = try rewritten(env, .lost, &out);
            try testing.expectEqualStrings("abc", &kinds(&out));
            // The rule acted once: the next write arrives.
            try f.writePositionalAll(env.io, &@as([page]u8, @splat('y')), page);
            try f.sync(env.io);
            f.close(env.io);
            try env.crashAndReboot(.power_loss);
            const g = try Io.Dir.cwd().openFile(env.io, "db", .{});
            defer g.close(env.io);
            try pages(g, env.io, &out);
            try testing.expectEqualStrings("ayc", &kinds(&out));
        }
    }.run, .{ .iterations = 50, .faults = calm });
}

var onto_first = false;
var onto_last = false;

test "a misplaced page lands on another page, and its own keeps what the disk held" {
    onto_first = false;
    onto_last = false;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var out: [3 * page]u8 = undefined;
            const f = try rewritten(env, .misplaced, &out);
            f.close(env.io);
            const k = kinds(&out);
            if (std.mem.eql(u8, &k, "xbc")) onto_first = true else {
                try testing.expectEqualStrings("abx", &k);
                onto_last = true;
            }
            for (0..3) |i| try testing.expect(std.mem.allEqual(u8, out[i * page ..][0..page], k[i]));
        }
    }.run, .{ .iterations = 50, .faults = calm });
    try testing.expect(onto_first and onto_last);
}

fn bitsApart(a: []const u8, b: []const u8) usize {
    var n: usize = 0;
    for (a, b) |x, y| n += @popCount(x ^ y);
    return n;
}

test "a flipped page differs in one bit, for good; a flipped read once" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            var out: [3 * page]u8 = undefined;
            const f = try rewritten(env, .flipped, &out);
            defer f.close(env.io);
            var want: [3 * page]u8 = undefined;
            for ("axc", 0..) |c, i| @memset(want[i * page ..][0..page], c);
            try testing.expectEqual(1, bitsApart(&out, &want));
            try testing.expectEqual(0, bitsApart(out[0..page], want[0..page]));
            var again: [3 * page]u8 = undefined;
            try pages(f, env.io, &again);
            try testing.expectEqualSlices(u8, &out, &again);

            env.calls().flip(.{}, .{ .times = 1 });
            try pages(f, env.io, &again);
            try testing.expectEqual(1, bitsApart(&out, &again));
            try pages(f, env.io, &again);
            try testing.expectEqualSlices(u8, &out, &again);
        }
    }.run, .{ .iterations = 50, .faults = calm });
}

test "a flipped read into several buffers reaches each of them" {
    reached = @splat(false);
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const f = try Io.Dir.cwd().createFile(env.io, "db", .{ .read = true });
            defer f.close(env.io);
            try f.writePositionalAll(env.io, &@as([24]u8, @splat('o')), 0);
            env.calls().flip(.{}, .{ .times = 1 });
            var bufs: [3][8]u8 = undefined;
            try testing.expectEqual(24, try f.readPositional(env.io, &.{ &bufs[0], &bufs[1], &bufs[2] }, 0));
            const want: [8]u8 = @splat('o');
            var changed: usize = 0;
            for (&bufs, 0..) |*b, i| {
                const bits = bitsApart(b, &want);
                changed += bits;
                if (bits != 0) reached[i] = true;
            }
            try testing.expectEqual(1, changed);
        }
    }.run, .{ .iterations = 50, .faults = calm });
    try testing.expectEqual([3]bool{ true, true, true }, reached);
}

var reached: [3]bool = @splat(false);

test "a flipped streaming read" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            try env.dir.writeFile(env.io, .{ .sub_path = "db", .data = &@as([24]u8, @splat('o')) });
            const f = try env.dir.openFile(env.io, "db", .{});
            defer f.close(env.io);
            env.calls().flip(.{}, .{ .times = 1 });
            var out: [24]u8 = undefined;
            const n = try f.readStreaming(env.io, &.{&out});
            try testing.expectEqual(24, n);
            try testing.expectEqual(1, bitsApart(&out, &@as([24]u8, @splat('o'))));
        }
    }.run, .{ .iterations = 20, .faults = calm });
}

test "damage at the end of a file: lengths hold, and nothing is left past them" {
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            const how = try env.fuzz(tardis.DiskDamage);
            const f = try Io.Dir.cwd().createFile(io, "db", .{ .read = true });
            defer f.close(io);
            const long = @as(usize, try env.fuzz(u13)) + 1;
            const short = 1 + @as(usize, try env.fuzz(u13)) % long;
            var bytes: [2 * page]u8 = @splat('o');
            try f.writePositionalAll(io, bytes[0..long], 0);
            try f.sync(io);
            env.calls().damage(.{}, how, .{});
            try f.setLength(io, short);
            @memset(&bytes, 'n');
            try f.writePositionalAll(io, bytes[0 .. short / 2 + 1], 0);
            try f.sync(io);
            try testing.expectEqual(short, try f.length(io));
            // Grown again, what was past the end reads as zeros.
            try f.setLength(io, long);
            var out: [2 * page]u8 = undefined;
            try pages(f, io, out[0..long]);
            try testing.expect(std.mem.allEqual(u8, out[short..long], 0));
            try env.sim.vfs.checkPageConservation();
        }
    }.run, .{ .iterations = 1000, .faults = calm });
}

// --- a store of fixed records, with and without checksums -------------------

const Store = struct {
    const records = 6;
    /// Fills its page; the value is all its words, xored.
    const Record = extern struct { sum: u64, key: u32, words: [1021]u32 };
    comptime {
        std.debug.assert(@sizeOf(Record) == page);
    }

    fn sum(slot: usize, r: *const Record) u64 {
        return std.hash.Wyhash.hash(slot, std.mem.asBytes(r)[@sizeOf(u64)..]);
    }
    fn put(io: Io, f: Io.File, slot: usize, value: u32) !void {
        var r: Record = .{ .sum = 0, .key = @intCast(slot), .words = @splat(value) };
        r.sum = sum(slot, &r);
        try f.writePositionalAll(io, std.mem.asBytes(&r), slot * page);
    }
    /// The value, or null: known to be damaged.
    fn get(io: Io, f: Io.File, slot: usize, checked: bool) !?u32 {
        var r: Record = undefined;
        if (try f.readPositionalAll(io, std.mem.asBytes(&r), slot * page) != page) return error.Short;
        if (checked and (r.key != slot or r.sum != sum(slot, &r))) return null;
        var value: u32 = 0;
        for (r.words) |w| value ^= w;
        return value;
    }

    /// Two copies in files of their own: one damaged page leaves the other.
    fn body(comptime checked: bool) fn (*Env) anyerror!void {
        return struct {
            fn run(env: *Env) !void {
                const io = env.io;
                const copies = [_][]const u8{ "one", "two" };
                for (copies) |name| {
                    const f = try Io.Dir.cwd().createFile(io, name, .{});
                    defer f.close(io);
                    for (0..records) |slot| try put(io, f, slot, @intCast(100 + slot));
                    try f.sync(io);
                }
                for (0..records) |slot| {
                    const value = for (copies) |name| {
                        const f = try Io.Dir.cwd().openFile(io, name, .{});
                        defer f.close(io);
                        if (try get(io, f, slot, checked)) |v| break v;
                    } else continue; // both damaged, and known to be
                    if (value != 100 + slot) return error.WrongValue;
                }
            }
        }.run;
    }
};

test "a store without checksums returns what the disk made up; with them it does not" {
    const base: tardis.Options = .{ .iterations = 200, .report = false, .faults = calm };
    inline for (.{ "disk_lost_ppm", "disk_misplaced_ppm", "disk_flip_ppm", "read_flip_ppm" }) |rate| {
        var o = base;
        @field(o.faults, rate) = 100_000;
        try testing.expectError(error.WrongValue, tardis.check(testing.allocator, Store.body(false), o));
        try tardis.check(testing.allocator, Store.body(true), o);
    }
    try tardis.check(testing.allocator, Store.body(false), base);
}

test "a damaged page is one decision after shrinking, and its token replays" {
    var report: tardis.ShrinkReport = .{};
    var o: tardis.Options = .{ .iterations = 2_000, .report = false };
    o.faults.disk_misplaced_ppm = 50_000;
    o.shrink_report = &report;
    try testing.expectError(error.WrongValue, tardis.check(testing.allocator, Store.body(false), o));
    try testing.expect(report.shrunk and report.after <= 2);
    o.replay = report.token();
    o.shrink_report = null;
    try testing.expectError(error.WrongValue, tardis.check(testing.allocator, Store.body(false), o));
}

// --- in system-call mode ----------------------------------------------------

test "system-call mode: a mapping sees the page the disk lost" {
    if (!tardis.syscall_mode_supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const linux = std.os.linux;
    try tardis.check(testing.allocator, struct {
        fn run(env: *Env) !void {
            env.calls().damage(.{ .path = "m" }, .lost, .{ .skip = 1, .times = 1 });
            const fd: i32 = @intCast(linux.openat(linux.AT.FDCWD, "/m", .{ .ACCMODE = .RDWR, .CREAT = true }, 0o644));
            defer _ = linux.close(fd);
            var bytes: [2 * page]u8 = @splat('a');
            try testing.expectEqual(bytes.len, linux.pwrite(fd, &bytes, bytes.len, 0));
            try testing.expectEqual(0, linux.fsync(fd));
            const at = linux.mmap(null, bytes.len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
            const map = @as([*]volatile u8, @ptrFromInt(at))[0..bytes.len];
            defer _ = linux.munmap(@ptrFromInt(at), bytes.len);
            map[page + 1] = 'b';
            try testing.expectEqual(0, linux.fsync(fd));
            try testing.expectEqual('a', map[page + 1]);
            var out: [2 * page]u8 = undefined;
            try testing.expectEqual(out.len, linux.pread(fd, &out, out.len, 0));
            try testing.expectEqualSlices(u8, &bytes, &out);
        }
    }.run, .{ .iterations = 20, .mode = .syscalls, .faults = calm });
}
