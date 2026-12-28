//! Fork server primitives (plan §9 M5): process-level copy-on-write
//! snapshots of a warmed-up simulation.
//!
//! Two backends with the same behaviour. On Linux without libc: raw
//! syscalls. With libc, on Linux, macOS and the BSDs: `fork`, `pipe`,
//! `read`, `write`, `waitpid` and `_exit` from libc. Elsewhere `supported`
//! is false and `check` runs the same iterations in-process, which produces
//! identical results: forking is purely an optimization.

const std = @import("std");
const builtin = @import("builtin");

const Backend = enum { none, linux, libc };

pub const backend: Backend = switch (builtin.os.tag) {
    .linux => if (builtin.link_libc) .libc else .linux,
    .macos, .ios, .freebsd, .netbsd, .openbsd, .dragonfly => if (builtin.link_libc) .libc else .none,
    else => .none,
};

pub const supported = backend != .none;

const linux = if (backend == .linux) std.os.linux else struct {};

const c = struct {
    extern "c" fn fork() c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn waitpid(pid: c_int, status: ?*c_int, options: c_int) c_int;
    extern "c" fn _exit(code: c_int) noreturn;
    extern "c" fn poll(fds: [*]std.posix.pollfd, n: std.c.nfds_t, ms: c_int) c_int;
    extern "c" fn nanosleep(time: *const std.c.timespec, left: ?*std.c.timespec) c_int;
    extern "c" fn fflush(file: *anyopaque) c_int;
    extern "c" fn ftrylockfile(file: *anyopaque) c_int;
    extern "c" fn funlockfile(file: *anyopaque) void;
    extern "c" var stdout: *anyopaque;

    fn interrupted() bool {
        return std.c._errno().* == @backingInt(std.c.E.INTR);
    }
};

pub const Fd = i32;

pub const Fork = union(enum) {
    /// In the child: the write end of the result pipe.
    child: Fd,
    /// In the parent: the child's pid and the read end of its pipe.
    parent: struct { pid: i32, fd: Fd },
};

/// Zeroed memory that children forked later share with this process.
pub fn sharedMemory(len: usize) ![]align(std.heap.page_size_min) u8 {
    const posix = std.posix;
    return posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0) catch error.SystemResources;
}

pub fn unshare(bytes: []align(std.heap.page_size_min) u8) void {
    if (comptime !supported) return;
    std.posix.munmap(bytes);
}

pub fn fork() !Fork {
    var fds: [2]i32 = undefined;
    const pid: i32 = switch (backend) {
        .none => return error.ForkUnsupported,
        .linux => blk: {
            if (linux.errno(linux.pipe(&fds)) != .SUCCESS) return error.SystemResources;
            const rc = linux.fork();
            if (linux.errno(rc) != .SUCCESS) {
                close(fds[0]);
                close(fds[1]);
                return error.SystemResources;
            }
            break :blk @intCast(rc);
        },
        .libc => blk: {
            if (c.pipe(&fds) != 0) return error.SystemResources;
            const rc = c.fork();
            if (rc < 0) {
                close(fds[0]);
                close(fds[1]);
                return error.SystemResources;
            }
            break :blk rc;
        },
    };
    if (pid == 0) {
        close(fds[0]);
        return .{ .child = fds[1] };
    }
    close(fds[1]);
    return .{ .parent = .{ .pid = pid, .fd = fds[0] } };
}

/// One `write`: the bytes written, 0 to retry (interrupted), or null on
/// an error.
fn writeSome(fd: Fd, bytes: []const u8) ?usize {
    switch (backend) {
        .none => return null,
        .linux => {
            const rc = linux.write(fd, bytes.ptr, bytes.len);
            return switch (linux.errno(rc)) {
                .SUCCESS => rc,
                .INTR => 0,
                else => null,
            };
        },
        .libc => {
            const rc = c.write(fd, bytes.ptr, bytes.len);
            if (rc >= 0) return @intCast(rc);
            return if (c.interrupted()) 0 else null;
        },
    }
}

const ReadResult = union(enum) { bytes: usize, retry, end };

fn readSome(fd: Fd, buf: []u8) ReadResult {
    switch (backend) {
        .none => return .end,
        .linux => {
            const rc = linux.read(fd, buf.ptr, buf.len);
            return switch (linux.errno(rc)) {
                .SUCCESS => if (rc == 0) .end else .{ .bytes = rc },
                .INTR => .retry,
                else => .end,
            };
        },
        .libc => {
            const rc = c.read(fd, buf.ptr, buf.len);
            if (rc > 0) return .{ .bytes = @intCast(rc) };
            if (rc == 0) return .end;
            return if (c.interrupted()) .retry else .end;
        },
    }
}

pub fn writeAll(fd: Fd, bytes: []const u8) void {
    var done: usize = 0;
    while (done < bytes.len) done += writeSome(fd, bytes[done..]) orelse return;
}

/// Reads until EOF or `buf` is full; returns the bytes read.
pub fn readAll(fd: Fd, buf: []u8) usize {
    var done: usize = 0;
    while (done < buf.len) switch (readSome(fd, buf[done..])) {
        .bytes => |n| done += n,
        .retry => {},
        .end => break,
    };
    return done;
}

pub fn close(fd: Fd) void {
    switch (backend) {
        .none => {},
        .linux => _ = linux.close(fd),
        .libc => _ = c.close(fd),
    }
}

/// The raw wait status of child `pid` if it has ended; does not wait. One
/// that is not there to be asked about has ended too, with status 0: a
/// process that ignores SIGCHLD has its children cleared away, and other
/// code in it may have waited for this one.
pub fn ended(pid: i32) ?u32 {
    var status: i32 = 0;
    const no_hang = 1;
    const running = switch (backend) {
        .none => false,
        .linux => blk: {
            const rc = linux.waitpid(pid, &status, no_hang);
            break :blk rc == 0 or linux.errno(rc) == .INTR;
        },
        .libc => blk: {
            const rc = c.waitpid(pid, &status, no_hang);
            break :blk rc == 0 or (rc < 0 and c.interrupted());
        },
    };
    return if (running) null else @bitCast(status);
}

/// Waits until one of `fds` has bytes or its other end is closed, and
/// returns which. One below 0 is passed over; there has to be another.
pub fn firstReady(fds: []const Fd) usize {
    while (true) {
        var start: usize = 0;
        while (start < fds.len) : (start += 64) {
            var asked: [64]std.posix.pollfd = undefined;
            const some = fds[start..@min(fds.len, start + 64)];
            for (some, asked[0..some.len]) |fd, *a| a.* = .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 };
            // More than one group: each in turn.
            const ms: i32 = if (fds.len > 64) 1 else -1;
            const ready = switch (backend) {
                .none => return 0,
                .linux => blk: {
                    const rc = linux.poll(&asked, @intCast(some.len), ms);
                    break :blk linux.errno(rc) == .SUCCESS and rc > 0;
                },
                .libc => c.poll(&asked, @intCast(some.len), ms) > 0,
            };
            if (!ready) continue;
            for (asked[0..some.len], start..) |a, i| if (a.fd >= 0 and a.revents != 0) return i;
        }
    }
}

/// A short sleep between two looks at something.
pub fn nap() void {
    const ns = 20 * std.time.ns_per_us;
    switch (backend) {
        .none => {},
        .linux => _ = linux.nanosleep(&.{ .sec = 0, .nsec = ns }, null),
        .libc => _ = c.nanosleep(&.{ .sec = 0, .nsec = ns }, null),
    }
}

/// Writes out what C code printed and the library still holds. Not if a
/// run that was given up holds its lock.
pub fn flushStdout() void {
    if (comptime backend != .libc or builtin.os.tag != .linux) return;
    if (c.ftrylockfile(c.stdout) != 0) return;
    defer c.funlockfile(c.stdout);
    _ = c.fflush(c.stdout);
}

/// Waits for `pid`; returns its raw wait status.
pub fn wait(pid: i32) u32 {
    var status: i32 = 0;
    switch (backend) {
        .none => {},
        .linux => while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {},
        .libc => while (c.waitpid(pid, &status, 0) < 0 and c.interrupted()) {},
    }
    return @bitCast(status);
}

/// Exits the child immediately: no `defer`s, no atexit handlers, no test
/// runner teardown in a process that is a copy of the parent.
pub fn exitNow(code: u8) noreturn {
    switch (backend) {
        .none => unreachable,
        .linux => linux.exit_group(code),
        .libc => c._exit(code),
    }
}
