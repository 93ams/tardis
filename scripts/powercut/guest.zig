//! The only program of a small virtual machine (`vm.py`): process 1 of a
//! real Linux kernel. It has two jobs, by `mode=` on the kernel's command
//! line.
//!
//! `record`: mounts the disk, does the steps of the script (`ops.zig`) and
//! writes a mark past the end of the filesystem after each. QEMU logs every
//! write and flush of that disk in order (its `blklogwrites` driver, in the
//! format of the kernel's dm-log-writes).
//!
//! `check`: goes through that log. After each write it is a moment the power
//! may fail: what was written before the last flush is on the disk, and of
//! what came after it any part. Each such disk is made in memory and mounted
//! by the same kernel, which replays its journal, and what is there is
//! printed: `S <program> <steps done> <files>`, and for each step when it
//! began: `T <program> <step> <microseconds since the program's first>`.

const std = @import("std");
const linux = std.os.linux;
const ops = @import("ops.zig");
const sys = ops.sys;

const mark_magic: u64 = 0x54_41_52_44_49_53_4D_4B;
const sector = 512;

var line_buf: [1 << 16]u8 = undefined;

fn say(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.bufPrint(&line_buf, fmt ++ "\n", args) catch "?? too long\n";
    var at: usize = 0;
    while (at < text.len) {
        const n = sys(.write, 1, @intFromPtr(text.ptr) + at, text.len - at, 0);
        if (n <= 0) return;
        at += @intCast(n);
    }
}

pub fn panic(msg: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    say("GUEST PANIC {s}", .{msg});
    off();
}

fn off() noreturn {
    _ = sys(.sync, 0, 0, 0, 0);
    _ = linux.reboot(.MAGIC1, .MAGIC2, .POWER_OFF, null);
    while (true) _ = sys(.pause, 0, 0, 0, 0);
}

fn must(rc: isize, what: []const u8) usize {
    if (rc < 0) {
        say("GUEST FAILED {s}: {d}", .{ what, -rc });
        off();
    }
    return @intCast(rc);
}

fn mount(dev: [*:0]const u8, at: [*:0]const u8, kind: [*:0]const u8) isize {
    return @bitCast(linux.syscall5(.mount, @intFromPtr(dev), @intFromPtr(at), @intFromPtr(kind), 0, 0));
}

fn openPath(path: [*:0]const u8, flags: usize) usize {
    return must(sys(.openat, ops.cwd, @intFromPtr(path), flags, 0o644), std.mem.span(path));
}

fn mkdir(path: [*:0]const u8) void {
    _ = sys(.mkdirat, ops.cwd, @intFromPtr(path), 0o755, 0);
}

fn nap(ms: usize) void {
    const t = [2]usize{ ms / 1000, ms % 1000 * 1_000_000 };
    _ = sys(.nanosleep, @intFromPtr(&t), 0, 0, 0);
}

fn readAt(fd: usize, buf: []u8, offset: u64) void {
    var at: usize = 0;
    while (at < buf.len) {
        const n = must(sys(.pread64, fd, @intFromPtr(buf.ptr) + at, buf.len - at, offset + at), "read");
        if (n == 0) {
            say("GUEST FAILED short read at {d}", .{offset + at});
            off();
        }
        at += n;
    }
}

fn writeAt(fd: usize, buf: []const u8, offset: u64) void {
    var at: usize = 0;
    while (at < buf.len) at += must(sys(.pwrite64, fd, @intFromPtr(buf.ptr) + at, buf.len - at, offset + at), "write");
}

var cmdline: [4096]u8 = undefined;
var kind_buf: [16:0]u8 = @splat(0);

fn option(name: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(&cmdline, 0), " \n");
    while (it.next()) |w| {
        const eq = std.mem.indexOfScalar(u8, w, '=') orelse continue;
        if (std.mem.eql(u8, w[0..eq], name)) return w[eq + 1 ..];
    }
    return null;
}

fn number(name: []const u8) u64 {
    return std.fmt.parseInt(u64, option(name) orelse "0", 10) catch 0;
}

pub fn main() void {
    mkdir("/dev");
    mkdir("/proc");
    mkdir("/m");
    mkdir("/t");
    _ = mount("dev", "/dev", "devtmpfs");
    _ = mount("proc", "/proc", "proc");
    const console = openPath("/dev/ttyS0", ops.o_rdwr);
    for (0..3) |fd| _ = sys(.dup2, console, fd, 0, 0);
    const c = openPath("/proc/cmdline", 0);
    _ = sys(.read, c, @intFromPtr(&cmdline), cmdline.len - 1, 0);
    for ([_][*:0]const u8{ "/raid6_pq.ko", "/xor.ko", "/btrfs.ko" }) |m| {
        const fd = sys(.openat, ops.cwd, @intFromPtr(m), 0, 0);
        if (fd < 0) continue;
        _ = must(sys(.finit_module, @intCast(fd), @intFromPtr(""), 0, 0), "module");
    }
    const kind = option("fs") orelse "ext4";
    @memcpy(kind_buf[0..kind.len], kind);
    const mode = option("mode") orelse "";
    if (std.mem.eql(u8, mode, "record")) record() else check();
    say("GUEST DONE", .{});
    off();
}

// --- record -----------------------------------------------------------------

const Mark = extern struct { magic: u64 = mark_magic, program: u64, step: u64, at_us: u64, rest: [sector - 32]u8 = @splat(0) };

fn now() u64 {
    var t: [2]u64 = undefined;
    _ = sys(.clock_gettime, 1, @intFromPtr(&t), 0, 0);
    return t[0] * 1_000_000 + t[1] / 1000;
}

/// `at_us`: when the step just done began.
fn mark(disk: usize, program: usize, step: usize, at_us: u64) void {
    const m: Mark align(sector) = .{ .program = program, .step = step, .at_us = at_us };
    writeAt(disk, std.mem.asBytes(&m), number("mark"));
}

fn record() void {
    // The mark goes to the disk itself, past the filesystem.
    const o_direct = 0o40000;
    const disk = openPath("/dev/vda", ops.o_wronly | o_direct);
    const script = openPath("/dev/vdb", 0);
    const len: usize = @intCast(number("script"));
    const pages = must(@bitCast(linux.syscall6(.mmap, 0, (len + 8191) / 4096 * 4096, 3, 0x22, std.math.maxInt(usize), 0)), "memory");
    const text = @as([*]u8, @ptrFromInt(pages))[0..len];
    // Whole sectors.
    readAt(script, text, 0);
    _ = must(mount("/dev/vda", "/m", &kind_buf), "mount");

    var program: usize = 0;
    var steps: usize = 0;
    var began: u64 = 0;
    var dir: ?usize = null;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line[0] == 'p') {
            if (dir) |d| ops.close(d);
            // What follows is no program's.
            mark(disk, 0, 0, 0);
            program = std.fmt.parseInt(usize, line[2..], 10) catch 0;
            var path_buf: [32]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/m/{d}", .{program}, 0) catch unreachable;
            mkdir(path);
            dir = openPath(path, ops.o_directory);
            // Whatever came before is out of the way, and nothing waits.
            _ = sys(.sync, 0, 0, 0, 0);
            nap(20);
            _ = sys(.sync, 0, 0, 0, 0);
            steps = 0;
            began = now();
            mark(disk, program, 0, 0);
            continue;
        }
        const at = now() - began;
        if (line[0] == 'z') {
            nap(std.fmt.parseInt(usize, line[2..], 10) catch 0);
        } else ops.step(dir.?, line) catch |err| {
            say("GUEST FAILED program {d}, {s}: {t}", .{ program, line, err });
            off();
        };
        steps += 1;
        mark(disk, program, steps, at);
    }
    mark(disk, 0, 0, 0);
}

// --- check ------------------------------------------------------------------

const log_magic: u64 = 0x6a736677736872;
const flag_flush = 1;
const flag_fua = 2;
const flag_discard = 4;

const Write = struct { sector: u64, len: u64, data: u64 };
var pending: [4096]Write = undefined;
var pending_len: usize = 0;
var copy: [1 << 20]u8 align(4096) = undefined;
var seen: [1 << 16]u64 = @splat(0);

/// True the first time.
fn fresh(hash: u64) bool {
    const h = hash | 1;
    var i: usize = @intCast(h % seen.len);
    while (seen[i] != 0) : (i = (i + 1) % seen.len) if (seen[i] == h) return false;
    seen[i] = h;
    return true;
}

/// The parts of `from` that hold something, to a file that holds nothing.
fn copyDisk(from: usize, to: usize, size: u64) void {
    _ = must(sys(.ftruncate, to, 0, 0, 0), "empty");
    _ = must(sys(.ftruncate, to, @intCast(size), 0, 0), "extend");
    var at: u64 = 0;
    while (at < size) {
        const data = sys(.lseek, from, @intCast(at), 3, 0); // SEEK_DATA
        const start: u64 = if (data == -6) return else if (data < 0) at else @intCast(data);
        const hole = sys(.lseek, from, @intCast(start), 4, 0);
        const end: u64 = if (hole <= 0) size else @min(@as(u64, @intCast(hole)), size);
        at = start;
        while (at < end) {
            const n: usize = @intCast(@min(copy.len, end - at));
            readAt(from, copy[0..n], at);
            if (!std.mem.allEqual(u8, copy[0..n], 0)) writeAt(to, copy[0..n], at);
            at += n;
        }
    }
}

fn apply(log: usize, to: usize, w: Write) void {
    var at: u64 = 0;
    while (at < w.len) {
        const n: usize = @intCast(@min(copy.len, w.len - at));
        readAt(log, copy[0..n], w.data + at);
        writeAt(to, copy[0..n], w.sector * sector + at);
        at += n;
    }
}

fn check() void {
    _ = must(mount("t", "/t", "tmpfs"), "tmpfs");
    const base = openPath("/dev/vda", 0);
    const log = openPath("/dev/vdb", 0);
    const size = number("size");
    const live = openPath("/t/live", ops.o_rdwr | ops.o_creat);
    const crash = openPath("/t/crash", ops.o_rdwr | ops.o_creat);
    copyDisk(base, live, size);

    var super: [4096]u8 = undefined;
    readAt(log, &super, 0);
    if (std.mem.readInt(u64, super[0..8], .little) != log_magic) {
        say("GUEST FAILED: no log", .{});
        off();
    }
    const entries = std.mem.readInt(u64, super[16..24], .little);
    const unit = std.mem.readInt(u32, super[24..28], .little);
    var prng: std.Random.DefaultPrng = .init(number("seed"));
    const random = prng.random();
    const parts = number("parts");

    var at: u64 = unit;
    var program: u64 = 0;
    var steps: u64 = 0;
    var tried: u64 = 0;
    var i: u64 = 0;
    while (i < entries) : (i += 1) {
        var head: [32]u8 = undefined;
        readAt(log, &head, at);
        const first = std.mem.readInt(u64, head[0..8], .little);
        const count = std.mem.readInt(u64, head[8..16], .little);
        const flags = std.mem.readInt(u64, head[16..24], .little);
        const data = at + unit;
        const discard = flags & flag_discard != 0;
        const len = if (discard) 0 else count * unit;
        at = data + len;
        if (flags & flag_flush != 0) {
            for (pending[0..pending_len]) |w| apply(log, live, w);
            pending_len = 0;
        }
        if (discard) {
            say("GUEST FAILED: a discard, which this does not know", .{});
            off();
        }
        const byte = first * unit;
        if (len > 0 and byte == number("mark")) {
            var m: Mark = undefined;
            readAt(log, std.mem.asBytes(&m), data);
            program = m.program;
            steps = m.step;
            if (steps > 0) say("T {d} {d} {d}", .{ program, steps, m.at_us });
        } else if (len > 0) {
            const w: Write = .{ .sector = byte / sector, .len = len, .data = data };
            if (flags & flag_fua != 0) apply(log, live, w) else {
                if (pending_len == pending.len) {
                    say("GUEST FAILED: too many writes without a flush", .{});
                    off();
                }
                pending[pending_len] = w;
                pending_len += 1;
            }
        }
        if (program == 0) continue;
        // The power fails now. All of what waits is there, or nothing, or
        // some of it.
        const n = pending_len;
        var part: usize = 0;
        while (part < 2 + parts) : (part += 1) {
            if (part > 0 and n == 0) break;
            if (part > 1 and n == 1) break;
            copyDisk(live, crash, size);
            for (pending[0..n]) |w| {
                if (part == 0 or (part == 1 or random.boolean())) {
                    if (part == 0) continue;
                    apply(log, crash, w);
                }
            }
            tried += 1;
            look(crash, program, steps);
        }
    }
    say("GUEST TRIED {d} disks, {d} log entries", .{ tried, entries });
}

const loop_set_fd = 0x4C00;
const loop_clr_fd = 0x4C01;

fn look(crash: usize, program: u64, steps: u64) void {
    // The kernel lets go of the last disk only when nobody has it open.
    const loop = while (true) {
        const fd = openPath("/dev/loop0", ops.o_rdwr);
        const rc = sys(.ioctl, fd, loop_set_fd, crash, 0);
        if (rc >= 0) break fd;
        if (rc != -16) _ = must(rc, "loop");
        ops.close(fd);
        nap(1);
    };
    defer {
        _ = sys(.ioctl, loop, loop_clr_fd, 0, 0);
        ops.close(loop);
    }
    const rc = mount("/dev/loop0", "/m", &kind_buf);
    var text_buf: [4096]u8 = undefined;
    var text: std.Io.Writer = .fixed(&text_buf);
    if (rc < 0) {
        text.print(" NO MOUNT {d}", .{-rc}) catch {};
    } else {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/m/{d}", .{program}, 0) catch unreachable;
        const dir = sys(.openat, ops.cwd, @intFromPtr(path.ptr), ops.o_directory, 0);
        if (dir < 0) {
            text.print(" NO DIRECTORY", .{}) catch {};
        } else {
            ops.dump(@intCast(dir), &text) catch |err| text.print(" UNREADABLE {t}", .{err}) catch {};
            ops.close(@intCast(dir));
        }
        while (sys(.umount2, @intFromPtr("/m"), 0, 0, 0) < 0) nap(1);
    }
    const what = text.buffered();
    if (fresh(std.hash.Wyhash.hash(program << 16 | steps, what))) say("S {d} {d}{s}", .{ program, steps, what });
}
