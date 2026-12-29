//! What `guest.zig` does to a real filesystem and `model.zig` to the
//! simulated one: the same system calls, from the same script.
//!
//! A script is lines. `p N` begins program N, in a directory of its own;
//! each line after it is one step:
//!
//!   c F        create F            w F AT LEN CH  write LEN times CH at AT
//!   o F LEN CH open F with O_TRUNC, write LEN times CH, close
//!   s F SIZE LEN CH  open F, set the length, write LEN times CH at 0, close
//!   t F SIZE   set the length      u F            unlink
//!   r F G      rename F to G       l F G          link F as G
//!   f F        fsync F             y F            fdatasync F
//!   d          fsync the directory
//!   e          fsync the directory above, which has not changed

const std = @import("std");
const linux = std.os.linux;

pub const cwd: usize = @bitCast(@as(isize, -100));
pub const o_wronly = 0o1;
pub const o_rdwr = 0o2;
pub const o_creat = 0o100;
pub const o_excl = 0o200;
pub const o_trunc = 0o1000;
pub const o_directory = 0o200000;

pub fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, d));
}

fn done(rc: isize) !usize {
    if (rc < 0) return error.StepFailed;
    return @intCast(rc);
}

pub fn open(dir: usize, path: [*:0]const u8, flags: usize) !usize {
    return done(sys(.openat, dir, @intFromPtr(path), flags, 0o644));
}

pub fn close(fd: usize) void {
    _ = sys(.close, fd, 0, 0, 0);
}

const Words = struct {
    it: std.mem.TokenIterator(u8, .scalar),

    fn name(w: *Words) ![2]u8 {
        const x = w.it.next() orelse return error.BadScript;
        if (x.len != 1) return error.BadScript;
        return .{ x[0], 0 };
    }
    fn number(w: *Words) !usize {
        return std.fmt.parseInt(usize, w.it.next() orelse return error.BadScript, 10) catch error.BadScript;
    }
};

/// One step in the directory `dir`.
pub fn step(dir: usize, line: []const u8) !void {
    var w: Words = .{ .it = std.mem.tokenizeScalar(u8, line, ' ') };
    const what = w.it.next() orelse return error.BadScript;
    if (what[0] == 'd') return void_(try done(sys(.fsync, dir, 0, 0, 0)));
    if (what[0] == 'e') {
        const up = try open(dir, "..", o_directory);
        defer close(up);
        return void_(try done(sys(.fsync, up, 0, 0, 0)));
    }
    const f = try w.name();
    switch (what[0]) {
        'c' => close(try open(dir, @ptrCast(&f), o_wronly | o_creat | o_excl)),
        'u' => _ = try done(sys(.unlinkat, dir, @intFromPtr(&f), 0, 0)),
        'r' => {
            const g = try w.name();
            _ = try done(sys(.renameat, dir, @intFromPtr(&f), dir, @intFromPtr(&g)));
        },
        'l' => {
            const g = try w.name();
            _ = try done(@bitCast(linux.syscall5(.linkat, dir, @intFromPtr(&f), dir, @intFromPtr(&g), 0)));
        },
        'o' => {
            const fd = try open(dir, @ptrCast(&f), o_wronly | o_trunc);
            defer close(fd);
            const len = try w.number();
            const ch = (try w.name())[0];
            var buf: [16384]u8 = undefined;
            if (len > buf.len) return error.BadScript;
            @memset(buf[0..len], ch);
            if (try done(sys(.write, fd, @intFromPtr(&buf), len, 0)) != len) return error.StepFailed;
        },
        's' => {
            const fd = try open(dir, @ptrCast(&f), o_wronly);
            defer close(fd);
            _ = try done(sys(.ftruncate, fd, try w.number(), 0, 0));
            const len = try w.number();
            const ch = (try w.name())[0];
            var buf: [16384]u8 = undefined;
            if (len > buf.len) return error.BadScript;
            @memset(buf[0..len], ch);
            if (try done(sys(.pwrite64, fd, @intFromPtr(&buf), len, 0)) != len) return error.StepFailed;
        },
        'w', 't', 'f', 'y' => {
            const fd = try open(dir, @ptrCast(&f), o_wronly);
            defer close(fd);
            switch (what[0]) {
                'w' => {
                    const at = try w.number();
                    const len = try w.number();
                    const ch = (try w.name())[0];
                    var buf: [16384]u8 = undefined;
                    if (len > buf.len) return error.BadScript;
                    @memset(buf[0..len], ch);
                    if (try done(sys(.pwrite64, fd, @intFromPtr(&buf), len, at)) != len) return error.StepFailed;
                },
                't' => _ = try done(sys(.ftruncate, fd, try w.number(), 0, 0)),
                'f' => _ = try done(sys(.fsync, fd, 0, 0, 0)),
                'y' => _ = try done(sys(.fdatasync, fd, 0, 0, 0)),
                else => unreachable,
            }
        },
        else => return error.BadScript,
    }
}

fn void_(_: usize) void {}

/// The files of `dir`, by the names scripts use: `a:SIZE:`, then for each
/// run of equal bytes the byte (`.` for zero) and how many.
pub fn dump(dir: usize, out: *std.Io.Writer) !void {
    for ("abcdefgh") |ch| {
        const name = [2]u8{ ch, 0 };
        const fd = open(dir, @ptrCast(&name), 0) catch continue;
        defer close(fd);
        const size = try done(sys(.lseek, fd, 0, 2, 0));
        try out.print(" {c}:{d}:", .{ ch, size });
        var at: usize = 0;
        var last: ?u8 = null;
        var run: usize = 0;
        while (at < size) {
            var buf: [4096]u8 = undefined;
            const n = try done(sys(.pread64, fd, @intFromPtr(&buf), buf.len, at));
            if (n == 0) return error.ShortFile;
            for (buf[0..n]) |x| {
                if (last != null and last.? == x) {
                    run += 1;
                    continue;
                }
                if (last) |l| try put(out, l, run);
                last = x;
                run = 1;
            }
            at += n;
        }
        if (last) |l| try put(out, l, run);
    }
}

fn put(out: *std.Io.Writer, byte: u8, run: usize) !void {
    try out.print("{c}{d}", .{ if (byte == 0) '.' else if (std.ascii.isAlphanumeric(byte)) byte else '?', run });
}
