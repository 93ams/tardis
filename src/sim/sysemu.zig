//! System-call mode (plan §9.2, `plan3.md` D9): the code under test makes
//! system calls, and the simulator answers them.
//!
//! Linux on x86_64. `syscalls.zig` traps every system call of a run; the
//! ones that are not the harness's own come here. Each call on the list
//! below is translated into the matching operation on the simulator's own
//! `std.Io`, so a write made by system call draws the same faults, leaves
//! the same trace events and meets a crash exactly as one made through
//! `env.dir`. A call that is not on the list, or that names a descriptor
//! the simulator did not issue, is declined, and `syscalls.zig` counts it
//! as stray.
//!
//! The program's descriptor numbers are given as Linux gives them, the
//! lowest free, from a table per node ("numbers", below; revision 156),
//! which maps each to the simulator's own descriptor. A file's is the VFS
//! handle value with bit 30 set (`0x4000_0000` to `0x7FFF_FFFF`).
//! `AT_FDCWD` and absolute paths are the root of the calling task's node.
//! `dup2`, `dup3` and `close_range` are answered there.
//!
//! Emulated: `open`, `openat`, `creat`, `close`, `read`, `write`, `readv`,
//! `writev`, `pread64`, `pwrite64`, `preadv`, `pwritev`, `lseek`, `fsync`,
//! `fdatasync`, `ftruncate`, `truncate`, `rename`, `renameat`, `renameat2`,
//! `unlink`, `unlinkat`, `rmdir`, `mkdir`, `mkdirat`, `stat`, `lstat`,
//! `fstat`, `newfstatat`, `statx`, `access`, `faccessat`, `faccessat2`,
//! `link`, `linkat`,
//! `getdents64`, `getcwd`, `fcntl` (descriptor flags, record locks and
//! open-file-description locks), `flock`,
//! `ioctl` (only to say that a file is not a terminal),
//! `chmod`, `fchmod`, `fchmodat`, `chown` and its relatives, `umask`,
//! `getuid` and its three relatives, `clock_gettime`,
//! `clock_getres`, `gettimeofday`, `time`, `nanosleep`, `clock_nanosleep`,
//! `select` and `pselect6` (a sleep with no descriptor, a wait on them with some; below),
//! `sysinfo` (below), `getrandom`, and `futex` (waits and wakes, below).
//!
//! Without `Options.permissions` (revision 212) owners and permission bits
//! are answered as a single-user, single-process system would: every file
//! is 0644 and every directory 0755, owned by user 1000; `chmod`, `fchmod`
//! and `fchown` succeed and change nothing, and `umask`, `chown` and
//! `fchmodat` are not the simulation's.
//!
//! POSIX record locks (`F_SETLK`, `F_SETLKW`, `F_GETLK`, revision 164)
//! are recorded, held by the process that took them (the node's own, or
//! one `Sim.spawnProcess` started, revision 170): one process's never
//! conflict with one another, another process's do, and so do
//! open-file-description locks, both ways, as on Linux. `F_GETLK` reports
//! the holder: its pid for a POSIX lock, -1 for an open file's. A
//! process's locks on a file go when it closes any descriptor of that
//! file, as POSIX has it, when it is killed (`Sim.killProcess`), or with
//! its node's crash.
//!
//! Processes (revision 170): each has its own table of numbers, its own
//! `getpid` (the test's own in a node's own process, `pidOf`), and its own
//! POSIX lock owner; the node's files, page cache, network and heap are
//! shared. `SO_PEERCRED` still reports the test's pid.
//!
//! Open flags (revision 163): `O_NOFOLLOW` refuses a symbolic link as the
//! last component (`ELOOP`; with `O_CREAT|O_EXCL`, `EEXIST` comes first);
//! `O_SYNC` and `O_DSYNC` make every write a write and an `fsync` (or
//! `fdatasync`), through the simulator's own sync, so a crash keeps what a
//! write returned, and a sync's failure is the write's; `O_DIRECT` asks
//! that a transfer's buffer, length and offset be aligned to 512 bytes
//! (`EINVAL`), and changes nothing else (the bytes are no more durable
//! for it: the device's cache still needs a sync); `O_PATH` gives a
//! descriptor that names the file, to be `fstat`ed, closed and been
//! relative to, and refuses reading and writing (`EBADF`). `F_GETFL`
//! shows them; `F_SETFL` changes `O_APPEND` and `O_DIRECT` only, as
//! Linux's. An `O_PATH` descriptor takes `close`, `fstat`, `dup` and
//! `fcntl`'s descriptor calls, and is a directory to be relative to; any
//! other call on it is `EBADF`. `O_NOFOLLOW` looks the last component up
//! in the file system itself, so it draws nothing and adds no scheduling
//! point. Divergences: an `O_SYNC` write syncs the whole file, where
//! Linux's syncs the range written (an earlier unsynced write elsewhere
//! in the file is kept by the crash too); an `O_DIRECT` read into a hole
//! is checked for alignment, where Linux's is not. Not done (stray): `O_PATH`
//! with `O_NOFOLLOW` of a symbolic link (a descriptor of the link
//! itself), and `O_PATH` of a `/proc` file or the random device.
//!
//! Open-file-description locks (`F_OFD_SETLK`, `F_OFD_SETLKW`,
//! `F_OFD_GETLK`, revision 122) are modelled: they belong to the open
//! file, so two `open`s of one file in one process do conflict, and a
//! `dup` shares its original's. A byte range locked for writing
//! conflicts with any other lock over it, one locked for reading with a
//! write lock; `F_OFD_SETLKW` waits, in virtual time, until the range is
//! free; a lock goes with the last descriptor of its open file, and with
//! its node's crash. A run in which every task waits for a lock fails as
//! a deadlock, where Linux would wait forever (it does not detect one
//! among these locks either). Divergence: a run has at most `ofd_max`
//! locked ranges over all its nodes, POSIX and open-file-description
//! together, and `waiters_max` tasks waiting for one (`ENOLCK` past them).
//!
//! `flock` (revision 139, which `std.Io.File.lock` makes) is modelled the
//! same way: a lock of the whole file, shared or exclusive, held by the
//! open file, gone with its last descriptor or its node's crash; `LOCK_NB`
//! fails with `EWOULDBLOCK` where it would wait; a change between shared
//! and exclusive gives up the lock first, as Linux's does; `LOCK_MAND` is
//! ignored, as Linux ignores it. As on Linux, a `flock` lock and a
//! byte-range lock are never in each other's way. The limits above hold
//! for both together. `flock` of a pipe, a socket, an eventfd, a timerfd
//! or an epoll set (revision 155) is `sysfd.zig`'s. Of the root
//! descriptor (`root_fd`) it locks the root directory, as a file's locks
//! its file: in the way of an `open` of `/`, and given up by `close`. Of
//! an IPv4 socket or the random device it always succeeds: a socket's
//! inode is its own, and the random device is one open file here however
//! often it is opened (two `open`s of `/dev/urandom` are two on Linux,
//! and could conflict).
//!
//! `O_TRUNC`
//! without `O_CREAT` is an open and then a truncation, two steps another
//! task can come between. A sleep that is canceled returns `EINTR` and the
//! cancellation is spent. `dup`, and `fcntl` with `F_DUPFD` or
//! `F_DUPFD_CLOEXEC`, give a file or a directory a second descriptor with
//! the same position and flags (`dups`, below), as they do a socket
//! (`sysnet.zig`) and a pipe, an eventfd, a timerfd or an epoll set (`sysfd.zig`).
//! `mmap` of a simulated file, shared or private, is emulated (below,
//! "file mappings"). `O_TMPFILE` is not emulated: it is stray, as is `dup` of the root descriptor
//! or of the random device, any
//! path under `/proc`, `/sys` or `/dev` (but `/dev/urandom`, and five
//! files a runtime reads to learn about the machine, which are answered
//! as missing: `libcProbe`; the `/proc` files of `procText`, answered
//! from the simulation, revision 160; and `readlink` of `/proc/self/exe`,
//! which names `self_exe`) and any call
//! relative to a directory descriptor the simulator did not issue. The
//! root descriptor (`root_fd`) serves as a directory to be relative to,
//! and can be stat-ed, synced and closed, not listed.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const vfs_mod = @import("../model/vfs.zig");
const pipe_mod = @import("../model/pipe.zig");
const sysnet = @import("sysnet.zig");
const sysnotify = @import("sysnotify.zig");
const sysfd = @import("sysfd.zig");
const syscalls = @import("syscalls.zig");
const systhread = @import("systhread.zig");
const sysuring = @import("sysuring.zig");
const syssignal = @import("syssignal.zig");
const sysproc = @import("sysproc.zig");

/// Set in every simulated descriptor.
pub const fd_bit: u32 = 0x4000_0000;

/// The root directory as a descriptor.
pub const root_fd: i32 = @bitCast(vfs_mod.root_handle_value | fd_bit);

/// `/dev/urandom` and `/dev/random`, opened for reading: one descriptor,
/// with no state, whose bytes are the decider's, as `getrandom`'s are.
/// A C library that seeds itself from the device follows the seed. No
/// other device exists.
pub const random_fd: i32 = root_fd - 1;

fn isRandomDevice(path: []const u8) bool {
    return std.mem.eql(u8, path, "/dev/urandom") or std.mem.eql(u8, path, "/dev/random");
}

const E = linux.E;

const at_fdcwd: i32 = -100;
const at_symlink_nofollow = 0x100;
const at_removedir = 0x200;
const at_empty_path = 0x1000;

const o_accmode = 0o3;
const o_wronly = 0o1;
const o_creat = 0o100;
const o_excl = 0o200;
const o_trunc = 0o1000;
const o_append = 0o2000;
const o_directory = 0o200000;
const o_nofollow = 0o400000;
const o_dsync = 0o10000;
const o_sync = 0o4010000; // __O_SYNC | O_DSYNC
const o_direct = 0o40000;
const o_path = 0o10000000;
/// The logical block size an `O_DIRECT` transfer must be aligned to.
const direct_align = 512;
const o_tmpfile = 0o20000000;

/// The largest count one `read` or `write` transfers, as in the kernel.
const rw_bytes_max = 0x7fff_f000;
const iovecs_max = 16;

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

/// The errno for an error a simulated operation returned, by name.
pub fn errnoOf(err: anyerror) E {
    return switch (err) {
        error.FileNotFound => .NOENT,
        error.PathAlreadyExists => .EXIST,
        error.NotDir => .NOTDIR,
        error.IsDir => .ISDIR,
        error.DirNotEmpty => .NOTEMPTY,
        error.NoSpaceLeft => .NOSPC,
        error.DiskQuota => .DQUOT,
        error.FileTooBig => .FBIG,
        error.NameTooLong => .NAMETOOLONG,
        error.BadPathName => .INVAL,
        error.FileBusy, error.DeviceBusy => .BUSY,
        error.SystemResources => .NOMEM,
        error.ProcessFdQuotaExceeded => .MFILE,
        error.SystemFdQuotaExceeded => .NFILE,
        error.NotOpenForReading, error.NotOpenForWriting => .BADF,
        // A handle the filesystem no longer knows: closed, or from before
        // a crash.
        error.Unexpected => .BADF,
        error.SymLinkLoop => .LOOP,
        error.NotLink => .INVAL,
        error.PermissionDenied => .PERM,
        error.AccessDenied => .ACCES,
        error.ReadOnlyFileSystem => .ROFS,
        error.CrossDevice => .XDEV,
        error.OperationUnsupported => .OPNOTSUPP,
        error.LinkQuotaExceeded => .MLINK,
        error.Unseekable => .SPIPE,
        error.LockViolation, error.WouldBlock => .AGAIN,
        error.Canceled => .INTR,
        error.InputOutput => .IO,
        else => .IO,
    };
}

fn fdOf(x: u64) i32 {
    return @bitCast(@as(u32, @truncate(x)));
}

fn simulated(fd: i32) bool {
    return fd > 0 and (@as(u32, @bitCast(fd)) & fd_bit) != 0;
}

fn valueOf(fd: i32) u32 {
    return @as(u32, @bitCast(fd)) & (fd_bit - 1);
}

fn fileOf(fd: i32) Io.File {
    return .{ .handle = @intCast(valueOf(fd)), .flags = .{ .nonblocking = false } };
}

fn fdFromHandle(h: Io.File.Handle) u64 {
    return @as(u32, @bitCast(@as(i32, h))) | fd_bit;
}

fn handleOf(s: *Sim, fd: i32) ?*vfs_mod.Handle {
    return s.vfs.handle(valueOf(fd)) catch null;
}

// --- duplicates ---------------------------------------------------------------

/// The first descriptor `dup` gives for a file: between the sockets'
/// numbers and the files'.
pub const dup_base: i32 = 0x3000_0000;
pub const dups_max = 64;

/// A handle of a node's file system.
const Held = struct {
    used: bool = false,
    node: u16 = 0,
    value: u32 = 0,

    /// False once the handle is closed, or its node has crashed.
    fn live(h: Held, s: *Sim) bool {
        if (!h.used) return false;
        _ = s.nodes[h.node].vfs.handle(h.value) catch return false;
        return true;
    }
};

/// `dups[i]` is the handle that descriptor `dup_base + i` is a second
/// number for. The position and the flags are the handle's, so the two
/// share them, as two descriptors of one open file description do.
threadlocal var dups: [dups_max]Held = @splat(.{});
/// The handles whose own descriptor was closed while a duplicate was
/// open: that number is no longer a descriptor, and the handle lives.
threadlocal var orphans: [dups_max]Held = @splat(.{});

/// A descriptor number that is in the simulated range and never open.
const dead_fd: i32 = @bitCast(fd_bit);

fn isDupFd(fd: i32) bool {
    return fd >= dup_base and fd < dup_base + dups_max;
}

fn holds(s: *Sim, table: *[dups_max]Held, node: u16, value: u32) ?*Held {
    for (table) |*h| if (h.node == node and h.value == value and h.live(s)) return h;
    return null;
}

/// The descriptor a call names, as the handle's own number: a duplicate
/// becomes the number it duplicates, and a number that was closed while
/// its duplicate lives becomes one that is not open.
fn resolve(s: *Sim, fd: i32) i32 {
    if (isDupFd(fd)) {
        const d = dups[@intCast(fd - dup_base)];
        return if (d.used and d.node == s.currentNode()) @bitCast(d.value | fd_bit) else dead_fd;
    }
    if (!simulated(fd) or fd == root_fd or fd == random_fd) return fd;
    return if (holds(s, &orphans, s.currentNode(), valueOf(fd)) != null) dead_fd else fd;
}

/// A node crashed (null: every node): its duplicates are gone with its
/// handles.
pub fn dropNode(node: ?u16) void {
    // The node's file system is gone, and these handles with it.
    for (&temps) |*t| {
        if (node == null or t.node == node.?) t.* = .{};
    }
    for ([_]*[dups_max]Held{ &dups, &orphans }) |table| {
        for (table) |*h| {
            if (node == null or h.node == node.?) h.* = .{};
        }
    }
    for (&ranges) |*r| {
        if (node == null or r.node == node.?) r.* = .{};
    }
    for (&waiters) |*w| {
        if (node == null or w.node == node.?) w.* = .{};
    }
    for (&pi_waiters) |*w| {
        if (node == null or w.node == node.?) w.* = .{};
    }
    for (&boot_ids, 0..) |*b, n| if (node == null or node.? == n) {
        b.* = null;
    };
    dropBackings(node);
    for (&tables, 0..) |t, n| if (t) |table| if (node == null or node.? == n / Sim.procs_per_node) table.crashed();
}

/// `dup` of a file or a directory.
fn duplicate(s: *Sim, fd: i32) ?u64 {
    if (fd == root_fd or fd == random_fd) return null;
    if (handleOf(s, fd) == null) return fail(.BADF);
    for (&dups, 0..) |*d, i| {
        if (d.live(s)) continue;
        d.* = .{ .used = true, .node = s.currentNode(), .value = valueOf(fd) };
        return @intCast(dup_base + @as(i32, @intCast(i)));
    }
    s.limitHit(.sys_duplicates, s.currentNode());
    return fail(.MFILE);
}

fn cstr(ptr: u64) ?[]const u8 {
    if (ptr == 0) return null;
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(ptr)));
}

const DirOf = union(enum) {
    dir: Io.Dir,
    /// A simulated descriptor that is not open: `EBADF`.
    closed,
    /// Not the simulator's to answer: the call is stray.
    foreign,
};

/// The host's own trees. The simulated filesystem has none of them, and
/// what asks for them is the harness (a crash report reading
/// `/proc/self/exe`) or code that wants the real machine.
fn hostPath(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "/proc/") or std.mem.startsWith(u8, path, "/sys/") or
        (std.mem.startsWith(u8, path, "/dev/") and !isRandomDevice(path));
}

/// The directory a path is relative to.
fn dirOf(s: *Sim, dirfd: i32, path: []const u8) DirOf {
    if (hostPath(path)) return .foreign;
    if (path.len > 0 and path[0] == '/') return .{ .dir = Sim.rootDir() };
    if (dirfd == at_fdcwd) return .{ .dir = .{ .handle = @bitCast(s.programDir() orelse vfs_mod.root_handle_value) } };
    if (!simulated(dirfd)) return .foreign;
    if (dirfd == root_fd) return .{ .dir = Sim.rootDir() };
    if (handleOf(s, dirfd) == null) return .closed;
    return .{ .dir = .{ .handle = @intCast(valueOf(dirfd)) } };
}

// --- numbers ---------------------------------------------------------------------

/// The descriptor numbers a program sees (revision 156). Inside a run
/// every call that names a descriptor comes to the emulator, so the
/// numbers are the simulation's to give, and it gives them as Linux
/// does: each node's process has a table, and a new descriptor takes the
/// lowest number free. 0, 1 and 2 are the test's own standard descriptors
/// (writes to 1 and 2 are its output) until the program closes one or
/// puts another in its place with `dup2`; from then on, for the rest of
/// the run, the number is the program's. The table maps a number to the
/// simulator's own descriptor ("internal": a file's VFS handle with
/// `fd_bit`, a socket's, a pipe's, a duplicate's, each from `0x1000_0000`
/// up), which the rest of this file, `sysnet.zig` and `sysfd.zig` deal
/// in. A number from 3 up that the run never gave is not open (`EBADF`),
/// as on Linux; one outside the table (a real descriptor numbered past it,
/// one the test opened before the run) is passed on as it is, and is a
/// stray as before. Standard error is the test's for the whole run
/// (`stderr_number`): closing it or replacing it is a stray. A call the
/// emulator does not answer on a standard descriptor the program has
/// replaced is refused (`syscalls.refused`), never made on the test's.
///
/// A process may have `numbers_max` open, as many as Linux's default
/// `RLIMIT_NOFILE`, which is `FD_SETSIZE`: every number fits in a
/// `select` set, and in the tables libraries such as libuv and libevent
/// keep by number.
pub const numbers_max = 1024;

const Number = struct {
    /// The table's `gen` when the number was given; any other: never given
    /// in this run.
    gen: u32 = 0,
    /// Given, then closed: `EBADF`, and free to be given again.
    closed: bool = false,
    /// Closed by `execve` (`O_CLOEXEC`, `FD_CLOEXEC`).
    cloexec: bool = false,
    internal: i32 = 0,
};

const Table = struct {
    gen: u32 = 1,
    /// The highest number given in this run: how far Linux's table would
    /// have grown (`maxFds`).
    high: u32 = 0,
    entries: [numbers_max]Number = @splat(.{}),
    /// Which of 0, 1 and 2, where nothing else was put there, are
    /// close-on-exec.
    std_cloexec: [3]bool = @splat(false),

    fn newRun(t: *Table) void {
        t.gen +%= 1;
        if (t.gen == 0) t.gen = 1;
        t.high = 0;
        t.std_cloexec = @splat(false);
    }

    /// The node crashed: its process is gone. What it had open is closed
    /// (a number kept across the crash is `EBADF`), and the standard
    /// descriptors are the test's again, as a new process's are.
    fn crashed(t: *Table) void {
        for (&t.entries, 0..) |*e, n| {
            if (e.gen != t.gen) continue;
            if (n <= 2) e.gen = 0 else e.closed = true;
        }
        t.high = 0;
    }
};

/// How many descriptors Linux's table for the process would have room
/// for (`fdt->max_fds`): 64 at first, then, as a higher number is given,
/// the next power of two above it, 128 at least (`expand_files`).
fn maxFds(s: *Sim) usize {
    const t = tableOf(s, false) orelse return 64;
    if (t.high < 64) return 64;
    return @min(numbers_max, @max(128, std.math.ceilPowerOfTwoAssert(usize, @as(usize, t.high) + 1)));
}

/// One per process of each node (`Sim.spawnProcess`; the node's own is
/// process 0), made when the process is first given a number, and kept
/// from run to run.
threadlocal var tables: [@import("../model/net.zig").nodes_limit * Sim.procs_per_node]?*Table = @splat(null);

fn tableOf(s: *Sim, make: bool) ?*Table {
    const slot = &tables[@as(usize, s.currentNode()) * Sim.procs_per_node + s.currentProc()];
    if (slot.* == null and make) {
        const t = std.heap.page_allocator.create(Table) catch return null;
        t.* = .{};
        slot.* = t;
    }
    return slot.*;
}

const Lookup = union(enum) { internal: i32, closed, unknown };

fn lookup(s: *Sim, n: i32) Lookup {
    if (n < 0 or n >= numbers_max) return .unknown;
    // From 3 up every number is the simulation's: one never given is not
    // open, as on Linux (a daemon's loop closing every number up to its
    // limit is answered `EBADF`, not a stray).
    const never: Lookup = if (n > 2) .closed else .unknown;
    const t = tableOf(s, false) orelse return never;
    const e = t.entries[@intCast(n)];
    if (e.gen != t.gen) return never;
    return if (e.closed) .closed else .{ .internal = e.internal };
}

/// Standard error is the test's for the whole run: where its failures,
/// a panic's message and the simulator's own notes are written from
/// inside a run, by the same `write` a program makes. A program that
/// closes it or puts another descriptor in its place is a stray.
///
/// In a process of its own (`fork`) it is that process's to give away,
/// what the simulator itself would say there included.
const stderr_number = 2;

fn stderrKept(s: *Sim) bool {
    return s.currentProc() == 0;
}

/// The simulator's descriptor for a number the program gave: a closed
/// one is `dead_fd` (never open), and one the run never gave stays as it
/// is (a real descriptor, or one of the simulator's own).
pub fn internalOf(s: *Sim, n: i32) i32 {
    return switch (lookup(s, n)) {
        .internal => |x| x,
        .closed => dead_fd,
        .unknown => n,
    };
}

fn setNumber(s: *Sim, n: usize, entry: Number) void {
    const t = tableOf(s, false).?;
    var e = entry;
    e.gen = t.gen;
    t.entries[n] = e;
    if (n <= 2) t.std_cloexec[n] = false;
    if (!e.closed and n > t.high) t.high = @intCast(n);
}

/// What passing a descriptor through a Unix-domain socket needs
/// (`sysfd.zig`, `SCM_RIGHTS`, revision 158): a second descriptor of the
/// simulator's own for a number the program names, kept in the message
/// with no number of its own, ...
pub const Passed = union(enum) { fd: i32, err: E, stray };

pub fn passDescriptor(s: *Sim, n: i32) Passed {
    if (n < 0) return .{ .err = .BADF };
    const internal = internalOf(s, n);
    const rc = inner(s, 32, &.{ @as(u32, @bitCast(internal)), 0, 0, 0, 0, 0 }) orelse return .stray;
    if (@as(i64, @bitCast(rc)) < 0) return .{ .err = @fromBackingInt(@intCast(-@as(i64, @bitCast(rc)))) };
    return .{ .fd = @bitCast(@as(u32, @truncate(rc))) };
}

/// A call that makes a descriptor, which is given no number: the
/// simulator's own, for a ring's table. A directory in `a` is the
/// program's number.
pub fn unnumbered(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    var b = a.*;
    if (number == 257) b[0] = @as(u32, @bitCast(internalOf(s, fdOf(a[0]))));
    return inner(s, number, &b);
}

pub fn closeInternal(s: *Sim, internal: i32) void {
    _ = inner(s, 3, &.{ @as(u32, @bitCast(internal)), 0, 0, 0, 0, 0 });
}

/// `sysfd.activityOf`, of any descriptor.
pub fn activityOf(fd: i32) u64 {
    return sysfd.activityOf(fd);
}

/// ... given a number when it is received (null: none free, `EMFILE`,
/// or the test's limit of open files reached),
pub fn receiveDescriptor(s: *Sim, internal: i32, cloexec: bool) ?u32 {
    s.vfs.openFilesFree(1) catch return null;
    const n = freeNumber(s, 0) orelse return null;
    setNumber(s, n, .{ .internal = internal, .cloexec = cloexec });
    return @intCast(n);
}

/// Process `proc` of `node` begins with the numbers of `from`, each for
/// the same open file: one descriptor of the simulator's, which is closed
/// with the last process that has a number for it.
pub fn forked(s: *Sim, node: u16, from: u8, proc: u8) void {
    const base = @as(usize, node) * Sim.procs_per_node;
    const mine = tables[base + from] orelse return;
    if (tables[base + proc] == null) {
        const t = std.heap.page_allocator.create(Table) catch @panic("tardis: out of memory");
        t.* = .{};
        tables[base + proc] = t;
    }
    tables[base + proc].?.* = mine.*;
    _ = s;
}

/// The running task's process runs another program: its close-on-exec
/// numbers are closed, and its standard streams are what it has at 0, 1
/// and 2, where that is no longer what it began with.
pub fn execed(s: *Sim, stdio: *[3]u32) void {
    if (!syscalls.supported) return;
    const t = tableOf(s, false) orelse return;
    for (0..@as(usize, t.high) + 1) |n| {
        const e = t.entries[n];
        if (e.gen == t.gen and !e.closed and e.cloexec) _ = closeNumber(s, @intCast(n), .{ .internal = e.internal });
    }
    for (t.std_cloexec, 0..) |yes, n| if (yes) setNumber(s, n, .{ .closed = true });
    for (stdio, 0..) |*v, n| switch (lookup(s, @intCast(n))) {
        .internal => v.* = pipe_mod.number_base + @as(u32, @intCast(n)),
        .closed => v.* = pipe_mod.closed_value,
        .unknown => {},
    };
}

/// The limits a process has, by Linux's defaults; none can be set.
fn limitOf(pid: i32, resource: u32, new: u64, old: u64) ?u64 {
    if (pid != 0 or new != 0) return null;
    if (resource >= 16) return fail(.INVAL);
    const none = std.math.maxInt(u64);
    if (old != 0) @as(*align(1) [2]u64, @ptrFromInt(old)).* = switch (resource) {
        3 => .{ 8 << 20, none }, // RLIMIT_STACK
        4 => .{ 0, none }, // RLIMIT_CORE
        7 => .{ numbers_max, numbers_max }, // RLIMIT_NOFILE
        else => .{ none, none },
    };
    return 0;
}

/// Whether standard descriptor `n`, one nothing was put in place of, is
/// close-on-exec; from now on, if `set` says so.
fn stdFlag(s: *Sim, n: usize, set: ?bool) u64 {
    const t = tableOf(s, set != null) orelse return if (set == null) 0 else fail(.NOMEM);
    if (set) |x| {
        t.std_cloexec[n] = x;
        return 0;
    }
    return @intFromBool(t.std_cloexec[n]);
}

/// The file that number `n` of the running task's process leads to.
pub fn inodeOfNumber(s: *Sim, n: u8) ?vfs_mod.InodeId {
    if (!syscalls.supported) return null;
    const h = switch (lookup(s, n)) {
        .internal => |x| handleOf(s, resolve(s, x)) orelse return null,
        else => return null,
    };
    return h.inode;
}

/// Process `proc` of `node`, which is about to begin, has at `to` what the
/// running task's has at `n`.
pub fn handNumber(s: *Sim, n: u8, node: u16, proc: u8, to: usize) bool {
    if (!syscalls.supported) return false;
    const internal = switch (lookup(s, n)) {
        .internal => |x| x,
        else => return false,
    };
    const slot = &tables[@as(usize, node) * Sim.procs_per_node + proc];
    if (slot.* == null) {
        slot.* = std.heap.page_allocator.create(Table) catch return false;
        slot.*.?.* = .{};
    }
    const t = slot.*.?;
    t.entries[to] = .{ .gen = t.gen, .internal = internal };
    t.high = @max(t.high, @as(u32, @intCast(to)));
    return true;
}

/// Whether another process of the running task's node has a number for
/// `internal` too.
fn sharedNumber(s: *Sim, internal: i32) bool {
    // A request of a ring keeps it open.
    if (sysuring.holds(s.currentNode(), internal)) return true;
    if (Sim.programOf(s.currentProc()) == null and !s.hasPrograms()) return false;
    const base = @as(usize, s.currentNode()) * Sim.procs_per_node;
    for (tables[base..][0..Sim.procs_per_node], 0..) |slot, proc| {
        if (proc == s.currentProc()) continue;
        const t = slot orelse continue;
        for (t.entries[0 .. @as(usize, t.high) + 1]) |*e| {
            if (e.gen == t.gen and !e.closed and e.internal == internal) return true;
        }
    }
    return false;
}

/// The running task's process closes its number for a descriptor others
/// have too: its POSIX locks on the file go all the same.
fn letGo(s: *Sim, internal: i32) void {
    const fd = resolve(s, internal);
    if (!simulated(fd) or fd == root_fd or fd == random_fd) return;
    const h = handleOf(s, fd) orelse return;
    if (dropPosixLocks(s.currentNode(), posixOwner(s.currentProc()), h.inode)) s.wakeNetwork();
    for (&waiters) |*w| if (w.used and w.node == s.currentNode() and w.proc == s.currentProc() and w.number == internal) {
        w.number_closed = true;
    };
}

/// What `std.Io` does with a standard stream of a program `execve`
/// started: the system call on its number.
/// Null while it would wait, which is `std.Io`'s to do.
pub fn readStream(s: *Sim, n: u8, data: []const []u8) !?usize {
    if (!syscalls.supported) return error.Unexpected;
    for (data) |d| {
        if (d.len == 0) continue;
        const got = try streamCall(s, 0, n, @intFromPtr(d.ptr), d.len) orelse return null;
        return if (got == 0) error.EndOfStream else got;
    }
    return 0;
}

pub fn writeStream(s: *Sim, n: u8, header: []const u8, data: []const []const u8, splat: usize) !?usize {
    if (!syscalls.supported) return error.Unexpected;
    if (header.len != 0) return streamCall(s, 1, n, @intFromPtr(header.ptr), header.len);
    for (data, 0..) |d, i| {
        if (d.len == 0 or (i == data.len - 1 and splat == 0)) continue;
        return streamCall(s, 1, n, @intFromPtr(d.ptr), d.len);
    }
    return 0;
}

fn streamCall(s: *Sim, number: u64, n: u8, ptr: u64, len: usize) !?usize {
    const own = switch (lookup(s, n)) {
        .internal => |x| sysfd.nonblocking(x) or sysnet.nonblocking(x),
        else => false,
    };
    const rc = blk: {
        const was = s.neverWait(true);
        defer _ = s.neverWait(was);
        break :blk emulate(number, &.{ n, ptr, len, 0, 0, 0 }) orelse return error.Unexpected;
    };
    if (@as(i64, @bitCast(rc)) >= 0 and rc != syscalls.refused) return rc;
    return switch (@as(E, @fromBackingInt(@intCast(-@as(i64, @bitCast(rc)))))) {
        .PIPE => error.BrokenPipe,
        .CONNRESET => error.ConnectionResetByPeer,
        .AGAIN => if (own) error.WouldBlock else null,
        .INTR => null,
        .NOSPC => error.NoSpaceLeft,
        .IO => error.InputOutput,
        .BADF => if (number == 0) error.NotOpenForReading else error.NotOpenForWriting,
        else => error.Unexpected,
    };
}

pub fn closeStream(s: *Sim, n: u8) void {
    if (!syscalls.supported) return;
    _ = closeNumber(s, n, lookup(s, n));
}

/// `fchdir` of a program: null in any other process.
pub fn changeDirTo(s: *Sim, n: u64) ?u64 {
    if (Sim.programOf(s.currentProc()) == null) return null;
    s.yieldPoint();
    const fd = switch (lookup(s, fdOf(n))) {
        .internal => |x| resolve(s, x),
        .closed => return fail(.BADF),
        .unknown => return fail(.NOTDIR),
    };
    if (fd == root_fd) return s.changeDirTo(vfs_mod.root_inode);
    if (!simulated(fd)) return fail(.NOTDIR);
    const h = handleOf(s, fd) orelse return fail(if (fd == random_fd) .NOTDIR else .BADF);
    return s.changeDirTo(h.inode) orelse fail(.NOTDIR);
}

/// Whether a number of one of `node`'s processes names `internal`: a
/// descriptor the program holds, and not one on its way in a message,
/// which has no number.
pub fn hasNumber(node: u16, internal: i32) bool {
    const base = @as(usize, node) * Sim.procs_per_node;
    for (tables[base..][0..Sim.procs_per_node]) |slot| {
        const t = slot orelse continue;
        // None open past `high` (`newRun`, `crashed` lower it).
        for (t.entries[0 .. @as(usize, t.high) + 1]) |*e| {
            if (e.gen == t.gen and !e.closed and e.internal == internal) return true;
        }
    }
    return false;
}

/// What an open file, a socket or a pipe end that is counted once adds to
/// that, with `numbers` numbers: the numbers past the first. One with
/// none is the test's own, or a call's that has not given it one yet, and
/// stays counted, unless a message on its way (`in_flight`) is all that
/// keeps it: then it is not the node's open file at all.
pub fn extraOf(numbers: u32, in_flight: bool) i64 {
    if (numbers == 0 and !in_flight) return 0;
    return @as(i64, numbers) - 1;
}

/// The numbers past the first that name one of `node`'s files, for the
/// test's limit of open files (`ResourceLimits.open_files`): the file
/// system counts the file once, and Linux counts every number (`dup`,
/// `F_DUPFD`, `dup2`, one received in a message). One on its way in a
/// message has no number and is not counted; when it is all that is
/// left of the file, the file is not either (one less: `extraOf`).
pub fn extraNumbersOn(s: *Sim, node: u16) i64 {
    var n: i64 = 0;
    for (&dups, 0..) |*d, i| {
        if (!d.used or d.node != node or !d.live(s)) continue;
        // The handle's first live duplicate counts its numbers.
        const first = for (dups[0..i]) |*o| {
            if (o.used and o.node == node and o.value == d.value and o.live(s)) break false;
        } else true;
        if (!first) continue;
        // Its own number; an orphan's is closed (`orphans`).
        var numbers: u32 = @intFromBool(hasNumber(node, @bitCast(d.value | fd_bit)));
        var in_flight = false;
        for (dups[i..], i..) |*o, j| {
            if (!o.used or o.node != node or o.value != d.value or !o.live(s)) continue;
            const fd = dup_base + @as(i32, @intCast(j));
            numbers += @intFromBool(hasNumber(node, fd));
            in_flight = in_flight or sysfd.inFlight(fd);
        }
        n += extraOf(numbers, in_flight);
    }
    return n;
}

/// ... and closed if it never is.
pub fn dropDescriptor(s: *Sim, internal: i32) void {
    // Not the process's close of a descriptor (Linux's `fput` of a file
    // in flight never reaches `filp_flush`): its POSIX locks stay.
    if ((simulated(internal) or isDupFd(internal)) and internal != root_fd and internal != random_fd) {
        _ = closeFile(s, internal, false);
        return;
    }
    _ = inner(s, 3, &.{ @as(u32, @bitCast(internal)), 0, 0, 0, 0, 0 });
}

/// The lowest number from `min` up that is free: never given (but the
/// standard three, which are the test's), or closed.
fn freeNumber(s: *Sim, min: usize) ?usize {
    const t = tableOf(s, true) orelse return null;
    for (min..numbers_max) |n| {
        const e = t.entries[n];
        if (e.gen == t.gen) {
            if (e.closed) return n;
        } else if (n > 2) return n;
    }
    return null;
}

/// Gives `internal` the lowest free number from `min` up. `numbered`
/// has made sure of one before the call; with none (a table that could
/// not be made) it is closed again and the call fails with `EMFILE`.
fn give(s: *Sim, internal: i32, min: usize, cloexec: bool) u64 {
    const n = freeNumber(s, min) orelse {
        _ = inner(s, 3, &.{ @as(u32, @bitCast(internal)), 0, 0, 0, 0, 0 });
        return fail(.MFILE);
    };
    setNumber(s, n, .{ .internal = internal, .cloexec = cloexec });
    return n;
}

/// Which arguments of a call name a descriptor, a bit for each: the
/// descriptor a call is on, the directory a path is relative to, the
/// descriptor an `epoll` set is told of, the file `mmap` maps.
fn descriptorArgs(number: u64) u8 {
    return switch (number) {
        0, 1, 3, 5, 8, 16, 17, 18, 19, 20, 32, 72, 73, 74, 75, 77, 91, 93, 217, 295, 296 => 0b1,
        42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 54, 55, 288, 299, 307 => 0b1,
        232, 281, 441, 286, 287, 282, 289, 254, 255 => 0b1,
        233 => 0b101, // epoll_ctl
        426, 427 => 0b1, // io_uring_enter, io_uring_register
        257, 262, 263, 258, 267, 269, 439, 332, 260, 268, 452 => 0b1, // relative to a directory
        264, 316, 265 => 0b101, // renameat, renameat2, linkat
        9 => 0b10000, // mmap
        else => 0,
    };
}

/// Calls whose first argument is a directory a path is relative to: one
/// closed is looked at only for a relative path.
fn relative(number: u64) bool {
    return switch (number) {
        257, 262, 263, 258, 267, 269, 439, 332, 264, 316, 265, 260, 268, 452 => true,
        else => false,
    };
}

const o_cloexec = 0o2000000;

/// Entry point with the program's numbers: they are put in place of the
/// simulator's descriptors, the call is made, and a descriptor it made is
/// given a number.
fn numbered(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    switch (number) {
        33 => return dup2(s, a[0], a[1], 0, false),
        292 => return dup2(s, a[0], a[1], @truncate(a[2]), true),
        436 => return closeRange(s, @truncate(a[0]), @truncate(a[1]), @truncate(a[2])),
        else => {},
    }
    var b = a.*;
    const mask = descriptorArgs(number);
    const first = fdOf(a[0]);
    const first_look = if (mask & 1 != 0) lookup(s, first) else Lookup.unknown;
    for (0..6) |i| {
        if (mask & (@as(u8, 1) << @intCast(i)) == 0) continue;
        const n = fdOf(a[i]);
        switch (lookup(s, n)) {
            .internal => |x| b[i] = @as(u32, @bitCast(x)),
            .closed => {
                // A call on a closed descriptor is `EBADF` before anything
                // else, as Linux's `fdget`; but `flock` checks its
                // operation first, and a directory is looked at only for
                // a relative path. A scheduling point all the same, as
                // the call on an open one is.
                if (i == 0 and number != 73 and number != 254 and !relative(number)) {
                    s.yieldPoint();
                    return fail(.BADF);
                }
                b[i] = @as(u32, @bitCast(dead_fd));
            },
            .unknown => {
                // A number below zero is no descriptor (`AT_FDCWD` is a
                // directory to be relative to, and -1 a mapping's "none").
                if (i == 0 and n < 0 and !relative(number) and number != 282 and number != 289) return fail(.BADF);
            },
        }
    }
    const cmd: u32 = @truncate(a[1]);
    // `ioctl(fd, FICLONE, src)`: the third argument is a descriptor too.
    if (number == 16 and cmd == ficlone) switch (lookup(s, fdOf(a[2]))) {
        .internal => |x| b[2] = @as(u32, @bitCast(x)),
        .closed => b[2] = @as(u32, @bitCast(dead_fd)),
        // A number the program has nothing open at; its standard streams
        // are real, and on another device.
        .unknown => if (fdOf(a[2]) < 0 or fdOf(a[2]) > 2) return fail(.BADF),
    };
    const dupfd = number == 72 and (cmd == 0 or cmd == 1030);
    // The flag of a standard descriptor of a program's own.
    if (first_look == .unknown and first >= 0 and first <= 2 and Sim.programOf(s.currentProc()) != null) {
        const set: ?bool = if (number == 72 and cmd == 2) a[2] & 1 != 0 else if (number == 16 and (cmd == 0x5451 or cmd == 0x5450)) cmd == 0x5451 else null;
        if (set != null or number == 72 and cmd == 1) {
            s.yieldPoint();
            return stdFlag(s, @intCast(first), set);
        }
    }
    switch (number) {
        3 => return closeNumber(s, first, first_look),
        72 => if (dupfd and first_look == .internal and a[2] >= numbers_max) return fail(.INVAL), // F_DUPFD's minimum
        else => {},
    }
    // A new descriptor's number is found before the call, as Linux's
    // `get_unused_fd_flags` comes first: with none free the call fails
    // with `EMFILE` and has done nothing (an `accept` leaves the
    // connection queued, an `open` creates nothing). A duplicate's source
    // is looked at before its number, as Linux's `dup` does.
    const makes: u2 = switch (number) {
        2, 85, 257, 41, 43, 288, 284, 290, 283, 213, 291, 425, 253, 294 => 1,
        282, 289 => if (fdOf(a[0]) == -1) 1 else 0,
        32 => if (first_look == .internal) 1 else 0,
        72 => if (dupfd and first_look == .internal) 1 else 0,
        22, 293, 53 => 2,
        else => 0,
    };
    if (makes > 0) {
        const min: usize = if (number == 72) @intCast(a[2]) else 0;
        const one = freeNumber(s, min);
        const room = if (makes == 2) (if (one) |x| freeNumber(s, x + 1) != null else false) else one != null;
        if (!room) {
            return fail(.MFILE);
        }
        // A duplicate is one more open file (`extraNumbersOn`); every
        // other call that makes one asks the limit itself. (`dup2` and
        // `dup3` do not: Linux's refuse a number past the limit, `EBADF`,
        // never `EMFILE`.)
        if (number == 32 or number == 72) s.vfs.openFilesFree(1) catch return fail(.MFILE);
    }
    if (number == 16 and first_look == .internal and (cmd == 0x5451 or cmd == 0x5450)) { // FIOCLEX, FIONCLEX
        s.yieldPoint();
        tableOf(s, false).?.entries[@intCast(first)].cloexec = cmd == 0x5451;
        return 0;
    }
    const rc = inner(s, number, &b) orelse {
        // On a standard descriptor the program put another in place of:
        // not the test's to answer.
        if (first_look == .internal and first >= 0 and first <= 2) return syscalls.refused;
        return null;
    };
    if (@as(i64, @bitCast(rc)) < 0) return rc;
    // Each call's flag is `O_CLOEXEC`'s bit.
    const asked: u64 = switch (number) {
        2, 41, 53, 283, 290, 293 => a[1],
        257 => a[2],
        288, 289 => a[3],
        291, 294 => a[0],
        425 => o_cloexec, // always
        72 => if (cmd == 1030) o_cloexec else 0,
        else => 0,
    };
    const cloexec = asked & o_cloexec != 0;
    return switch (number) {
        282, 289 => if (fdOf(a[0]) == -1) give(s, @bitCast(@as(u32, @truncate(rc))), 0, cloexec) else a[0],
        2, 85, 257, 41, 43, 288, 32, 284, 290, 283, 213, 291, 425, 253, 294 => give(s, @bitCast(@as(u32, @truncate(rc))), 0, cloexec),
        72 => if (dupfd)
            give(s, @bitCast(@as(u32, @truncate(rc))), @intCast(a[2]), cloexec)
        else if (first_look == .internal and (cmd == 1 or cmd == 2)) blk: { // F_GETFD, F_SETFD
            const e = &tableOf(s, false).?.entries[@intCast(first)];
            if (cmd == 1) break :blk @intFromBool(e.cloexec);
            e.cloexec = a[2] & 1 != 0;
            break :blk 0;
        } else rc,
        22, 293 => givePair(s, a[0], rc, cloexec),
        53 => givePair(s, a[3], rc, cloexec),
        else => rc,
    };
}

/// A pipe's or a pair's two descriptors, written where `out_ptr` says:
/// each given a number in its place.
fn givePair(s: *Sim, out_ptr: u64, rc: u64, cloexec: bool) u64 {
    // `numbered` found room for both first; this cannot fail.
    const out: *align(1) [2]i32 = @ptrFromInt(out_ptr);
    const internal = out.*;
    const one = give(s, internal[0], 0, cloexec);
    const two = give(s, internal[1], 0, cloexec);
    out.* = .{ @intCast(one), @intCast(two) };
    return rc;
}

/// `close`. The number is free once the call is made, whatever it
/// returns (but `EBADF`), as on Linux. Standard input or output the
/// program closes is closed for it, the test's own staying open; standard
/// error is a stray (`stderr_number`).
fn closeNumber(s: *Sim, n: i32, look: Lookup) ?u64 {
    switch (look) {
        .closed => return fail(.BADF),
        .unknown => {
            if (n < 0 or n > 2) return inner(s, 3, &.{ @as(u32, @bitCast(n)), 0, 0, 0, 0, 0 });
            if (n == stderr_number and stderrKept(s)) return null;
            _ = tableOf(s, true) orelse return fail(.NOMEM);
            setNumber(s, @intCast(n), .{ .closed = true });
            return 0;
        },
        .internal => |x| {
            if (sharedNumber(s, x)) {
                s.yieldPoint();
                // Not if the others closed theirs meanwhile.
                if (sharedNumber(s, x)) {
                    letGo(s, x);
                    setNumber(s, @intCast(n), .{ .closed = true });
                    return 0;
                }
            }
            // The number is free first, as Linux's: a `fork` meanwhile is of
            // a process that no longer has it.
            const was = tableOf(s, false).?.entries[@intCast(n)];
            setNumber(s, @intCast(n), .{ .closed = true });
            return inner(s, 3, &.{ @as(u32, @bitCast(x)), 0, 0, 0, 0, 0 }) orelse {
                if (lookup(s, n) == .closed) setNumber(s, @intCast(n), was);
                return null;
            };
        },
    }
}

/// `dup2` and `dup3`: a second descriptor for `old`'s open file, at the
/// number `new`, which is closed first if open, as one step. As Linux's
/// (`ksys_dup3`): `dup3` takes `O_CLOEXEC` only and refuses `old` equal
/// to `new` (`EINVAL`), `dup2` gives that number back if it is open; a
/// number past `numbers_max` is `EBADF`. Stray: a duplicate of a standard
/// descriptor that is still the test's (it would be a second number for
/// the test's own output), and one put in place of standard error
/// (`stderr_number`).
fn dup2(s: *Sim, old_arg: u64, new_arg: u64, flags: u32, three: bool) ?u64 {
    if (three and flags & ~@as(u32, o_cloexec) != 0) return fail(.INVAL);
    const old: u32 = @truncate(old_arg);
    const new: u32 = @truncate(new_arg);
    const look = lookup(s, @bitCast(old));
    if (old == new) {
        if (three) return fail(.INVAL);
        return switch (look) {
            .internal => new,
            .closed => fail(.BADF),
            .unknown => null,
        };
    }
    if (new >= numbers_max) return fail(.BADF);
    if (new == stderr_number and stderrKept(s)) return null;
    // A free number at the test's limit of open files: Linux's is past
    // `RLIMIT_NOFILE` then, every one below it taken, and `EBADF`.
    if (lookup(s, @intCast(new)) != .internal) s.vfs.openFilesFree(1) catch return fail(.BADF);
    const internal = switch (look) {
        .internal => |x| x,
        .closed => return fail(.BADF),
        .unknown => return null,
    };
    const d = inner(s, 32, &.{ @as(u32, @bitCast(internal)), 0, 0, 0, 0, 0 }) orelse return null;
    if (@as(i64, @bitCast(d)) < 0) return d;
    _ = tableOf(s, true) orelse {
        _ = inner(s, 3, &.{ d, 0, 0, 0, 0, 0 });
        return fail(.NOMEM);
    };
    const taken = lookup(s, @intCast(new));
    setNumber(s, new, .{ .internal = @bitCast(@as(u32, @truncate(d))), .cloexec = flags & o_cloexec != 0 });
    // What had the number is closed, silently, as Linux's: after the
    // other is in its place, which is one step.
    switch (taken) {
        .internal => |x| if (sharedNumber(s, x)) letGo(s, x) else {
            _ = inner(s, 3, &.{ @as(u32, @bitCast(x)), 0, 0, 0, 0, 0 });
        },
        else => {},
    }
    return new;
}

const close_range_unshare = 2;
const close_range_cloexec = 4;

/// `close_range`: every open number from `first` to `last`. As Linux's:
/// `EINVAL` for another flag or a range that ends before it begins;
/// `CLOSE_RANGE_CLOEXEC` only marks them; standard input or output in the range that is
/// still the test's is closed for the program, as `close` closes it; a
/// range over standard error is a stray (`stderr_number`).
fn closeRange(s: *Sim, first: u32, last: u32, flags: u32) ?u64 {
    if (flags & ~@as(u32, close_range_unshare | close_range_cloexec) != 0) return fail(.INVAL);
    if (first > last) return fail(.INVAL);
    if (flags & close_range_cloexec != 0) {
        if (first >= numbers_max) return 0;
        if (first <= 2) for (first..@min(last, 2) + 1) |n| {
            if (lookup(s, @intCast(n)) == .unknown) _ = stdFlag(s, @intCast(n), true);
        };
        const t = tableOf(s, false) orelse return 0;
        for (first..@as(usize, @min(last, numbers_max - 1)) + 1) |n| t.entries[n].cloexec = true;
        return 0;
    }
    if (first <= stderr_number and last >= stderr_number and stderrKept(s)) return null;
    if (first >= numbers_max) return 0;
    const end = @min(last, numbers_max - 1);
    var n = first;
    while (n <= end) : (n += 1) {
        const look = lookup(s, @intCast(n));
        if (look == .internal or (look == .unknown and n <= 2)) _ = closeNumber(s, @intCast(n), look);
    }
    return 0;
}

// --- poll ------------------------------------------------------------------------

const PollFd = extern struct { fd: i32, events: i16, revents: i16 };

fn pollDeadline(s: *Sim, timeout_ms: u64) ?u64 {
    const ms: i32 = @bitCast(@as(u32, @truncate(timeout_ms)));
    if (ms < 0) return null;
    return sysfd.after(s, @as(u64, @intCast(ms)) * std.time.ns_per_ms);
}

fn ppoll(s: *Sim, fds_ptr: u64, nfds: u64, ts_ptr: u64, mask_ptr: u64, mask_bytes: u64) ?u64 {
    if (ts_ptr == 0) return syssignal.under(s, mask_ptr, mask_bytes) orelse poll(s, fds_ptr, nfds, null);
    const ts: *align(1) const [2]i64 = @ptrFromInt(ts_ptr);
    if (ts[0] < 0 or ts[1] < 0 or ts[1] >= std.time.ns_per_s) return fail(.INVAL);
    const ns = @as(u64, @intCast(ts[0])) *| std.time.ns_per_s +| @as(u64, @intCast(ts[1]));
    return syssignal.under(s, mask_ptr, mask_bytes) orelse poll(s, fds_ptr, nfds, sysfd.after(s, ns));
}

/// `poll` over simulated descriptors: sockets (`sysnet.pollMask`) and
/// simulated files (always ready, as regular files are). A real
/// descriptor among them makes the call a stray. Waits in virtual time,
/// for the network to change or the deadline to pass.
fn poll(s: *Sim, fds_ptr: u64, nfds: u64, deadline: ?u64) ?u64 {
    if (nfds > 4096) return fail(.INVAL);
    if (nfds > 0 and fds_ptr == 0) return fail(.FAULT);
    const fds: []align(1) PollFd = if (nfds == 0) &.{} else @as([*]align(1) PollFd, @ptrFromInt(fds_ptr))[0..nfds];
    // A real descriptor, or an epoll set (not emulated inside a `poll`).
    for (fds) |p| if (p.fd >= 0 and (descriptorKind(s, p.fd) == .real or sysfd.isEpoll(internalOf(s, p.fd)))) return null;
    s.yieldPoint();
    while (true) {
        var ready: u64 = 0;
        for (fds) |*p| {
            p.revents = 0;
            if (p.fd < 0) continue;
            const mask: u16 = descriptorMask(s, p.fd);
            const want: u16 = @as(u16, @bitCast(p.events)) | sysnet.pollerr | sysnet.pollhup | sysnet.pollnval;
            p.revents = @bitCast(mask & want);
            if (p.revents != 0) ready += 1;
        }
        if (ready > 0) return ready;
        if (syssignal.interrupts(s)) {
            s.setSignaled();
            return fail(.INTR);
        }
        if (deadline) |d| if (s.now_ns >= d) return 0;
        // Wake for the next network event too, a delivery due later, and
        // for the next timer to expire.
        var until = deadline;
        if (s.net.nextEventAfter(s.now_ns)) |t| until = if (until) |d| @min(d, t) else t;
        if (sysfd.nextTimerAfter(s)) |t| until = if (until) |d| @min(d, t) else t;
        s.waitNetwork(until) catch return fail(.INTR);
    }
}

/// Whether call `number` on the program's descriptor `raw` ends by itself
/// after a time (`SO_RCVTIMEO`, `SO_SNDTIMEO`): one a signal interrupts is
/// then not made again.
pub fn hasTimeout(s: *Sim, number: u64, raw: i32) bool {
    const direction: sysfd.Direction = switch (number) {
        1, 20, 42, 44, 46, 307 => .send,
        else => .recv,
    };
    const fd = internalOf(s, raw);
    if (sysnet.isSocketFd(fd)) return sysnet.hasTimeout(fd, direction);
    return sysfd.isFd(fd) and sysfd.hasTimeout(fd, direction);
}

/// What a descriptor number is, for the calls that take a set of them
/// (`poll`, `epoll_ctl`).
pub const DescriptorKind = enum {
    /// Not one the simulator issued.
    real,
    /// In a simulated range, and not open.
    closed,
    /// A simulated file or directory: always ready.
    file,
    /// A socket, a pipe, an eventfd, a timerfd or an epoll set.
    pollable,
};

pub fn descriptorKind(s: *Sim, raw: i32) DescriptorKind {
    const fd = resolve(s, internalOf(s, raw));
    if (sysnet.isSocketFd(fd)) return if (sysnet.pollMask(s, fd) == sysnet.pollnval) .closed else .pollable;
    if (sysfd.isFd(fd)) return if (sysfd.pollMask(s, fd) == sysfd.poll_nval and !sysfd.isEpoll(fd)) .closed else .pollable;
    if (!simulated(fd)) return .real;
    return if (fd == root_fd or fd == random_fd or handleOf(s, fd) != null) .file else .closed;
}

/// The events a simulated descriptor has now, as `poll` names them.
pub fn descriptorMask(s: *Sim, raw: i32) u16 {
    const fd = resolve(s, internalOf(s, raw));
    if (sysnet.isSocketFd(fd)) return sysnet.pollMask(s, fd);
    if (sysfd.isFd(fd)) return sysfd.pollMask(s, fd);
    if (fd == root_fd or fd == random_fd or (simulated(fd) and handleOf(s, fd) != null))
        return sysnet.pollin | sysnet.pollout | 0x40 | 0x100;
    return sysnet.pollnval;
}

/// A run begins: no socket, pipe, eventfd, timerfd or epoll set is open.
pub fn resetRun() void {
    sysnet.reset();
    sysfd.reset();
    systhread.reset();
    syssignal.reset();
    sysproc.reset();
    dups = @splat(.{});
    orphans = @splat(.{});
    ranges = @splat(.{});
    waiters = @splat(.{});
    pi_waiters = @splat(.{});
    temps = @splat(.{});
    boot_ids = @splat(null);
    dropBackings(null);
    for (&tables) |t| if (t) |table| table.newRun();
    syscalls.setProcessCalls(false);
}

/// A process was started (`Sim.spawnProcess`): from now on in the run,
/// `getpid` is the emulator's to answer.
pub fn processStarted() void {
    syscalls.setProcessCalls(true);
}

/// The tasks of process `proc` of `node` are being dropped (`Sim.killProcess`):
/// the lock waits they were in end, before any lock a thread of it held
/// is handed over (`piThreadExit`), which must not pick one of them.
pub fn dropProcessWaits(node: u16, proc: u8) void {
    for (&waiters) |*w| if (w.used and w.node == node and w.proc == proc) {
        w.* = .{};
    };
    for (&pi_waiters) |*w| if (w.used and w.node == node and w.proc == proc) {
        w.* = .{};
    };
}

/// `getpid`: a process's own (`pidOf`); in a node's own process the
/// test's, made for real.
fn getpid(s: *Sim) ?u64 {
    if (s.currentProc() == 0) return null;
    return @intCast(pidOf(s.currentNode(), s.currentProc()));
}

/// The running task is the exit of its process (`Sim.startReaper`): the
/// process was killed or its last task returned. What it had open is
/// closed as its `close` calls would have closed it, one number after
/// another, so its POSIX locks go, its last descriptor of a file takes
/// that file's other locks, and its sockets and pipes close for their
/// peers.
pub fn reapProcess(s: *Sim) void {
    const node = s.currentNode();
    const proc = s.currentProc();
    if (tableOf(s, false)) |table| {
        for (0..numbers_max) |n| {
            const e = table.entries[n];
            if (e.gen != table.gen or e.closed) continue;
            _ = closeNumber(s, @intCast(n), lookup(s, @intCast(n)));
        }
        table.crashed();
    }
    // A handle a call of it had open for itself, with no number yet, when
    // its task was dropped (`holdTemp`).
    for (&temps) |*t| if (t.used and t.node == node and t.proc == proc) {
        const file = t.file;
        t.* = .{};
        file.close(s.io());
    };
    // A lock no number of it still names (taken through a descriptor it
    // passed away, say) is the process's all the same.
    for (&ranges) |*r| if (r.live() and r.node == node and r.value == posixOwner(proc) and !r.flock) {
        r.* = .{};
    };
    s.wakeNetwork();
}

/// Entry point for `syscalls.zig`: the value for `rax`, or null for a
/// call that is not emulated.
pub fn emulate(number: u64, a: *const [6]u64) ?u64 {
    const s = Sim.activeOrNull() orelse return null;
    if (!s.config.emulate_syscalls) return null;
    // What the call opens is the descriptor table's (`Sim.opener`). The
    // task is the same one after the call, or the call does not return.
    const depth = s.emulating();
    if (depth.* == 0) syssignal.callBegins(s);
    depth.* += 1;
    defer depth.* -= 1;
    const rc = numbered(s, number, a);
    if (rc == fail(.PIPE) and switch (number) {
        1, 18, 20, 40, 296 => true,
        44, 307 => a[3] & msg_nosignal == 0, // sendto, sendmmsg
        46 => a[2] & msg_nosignal == 0, // sendmsg
        else => false,
    }) syssignal.brokenPipe(s);
    return rc;
}

/// A call whose descriptors are the simulator's own: `numbered` has put
/// them in place of the program's numbers.
fn inner(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    const raw = fdOf(a[0]);
    // A file's duplicate is the file's own number from here on.
    const fd = resolve(s, raw);
    // Several messages at once, each as `recvmsg` or `sendmsg` has it.
    if (number == 299 or number == 307) return messages(s, number, a, fd);
    // Sockets, and any call on a socket descriptor (`sysnet.zig`).
    if ((number >= 41 and number <= 55) or number == 288) {
        // A pair of sockets is two pipes (`sysfd.zig`).
        if (number == 53) return sysfd.emulate(s, number, a);
        if (number != 41 and sysfd.isFd(fd)) {
            sysfd.touched(fd);
            return sysfd.emulate(s, number, a);
        }
        if (number != 41) sysfd.touched(fd);
        return sysnet.emulate(s, number, a);
    }
    if (number == 39) return getpid(s);
    // Threads, and what a thread asks of the kernel (`systhread.zig`).
    switch (number) {
        56, 435, 334, 273, 24, 60, 186, 218, 11 => return systhread.emulate(s, number, a),
        else => {},
    }
    if (number >= 425 and number <= 427) return sysuring.emulate(s, number, a);
    if (sysproc.handles(number)) return sysproc.emulate(s, number, a);
    if (syssignal.handles(number)) return syssignal.emulate(s, number, a);
    // Pipes, eventfds, timerfds, signalfds and epoll sets (`sysfd.zig`).
    switch (number) {
        282, 289, 22, 293, 284, 290, 213, 291, 232, 233, 281, 441, 283, 286, 287, 253, 254, 255, 294 => return sysfd.emulate(s, number, a),
        else => {},
    }
    // Only a call whose first argument is a descriptor: in another, it is
    // a pointer or a number that may happen to fall in the range.
    const on_descriptor = switch (number) {
        0, 1, 3, 5, 8, 16, 17, 18, 19, 20, 32, 72, 74, 75, 77, 91, 93, 217, 295, 296 => true,
        else => false,
    };
    if (on_descriptor and sysnet.isSocketFd(fd)) {
        sysfd.touched(fd);
        return sysnet.emulate(s, number, a);
    }
    // `flock` of what is not a file: checked here, locked there.
    if (number == 73 and (sysnet.isSocketFd(fd) or sysfd.isFd(fd) or fd == random_fd)) {
        if (flockOp(a[1])) |rc| return rc;
        return switch (descriptorKind(s, fd)) {
            .closed => fail(.BADF),
            .real => unreachable,
            // One open file: the random device is one descriptor however
            // often opened. An IPv4 socket's inode is its own.
            .file => 0,
            .pollable => if (sysfd.isFd(fd)) blk: {
                sysfd.touched(fd);
                break :blk sysfd.emulate(s, number, a);
            } else 0,
        };
    }
    if (on_descriptor and sysfd.isFd(fd)) {
        sysfd.touched(fd);
        return sysfd.emulate(s, number, a);
    }
    return switch (number) {
        9 => mapFile(s, a),
        26 => msync(s, a[0], a[1], @truncate(a[2])),
        7 => poll(s, a[0], a[1], pollDeadline(s, a[2])),
        271 => ppoll(s, a[0], a[1], a[2], a[3], a[4]),
        2 => open(s, at_fdcwd, a[0], @truncate(a[1]), @truncate(a[2])),
        85 => open(s, at_fdcwd, a[0], o_creat | o_wronly | o_trunc, @truncate(a[1])), // creat
        257 => open(s, fd, a[1], @truncate(a[2]), @truncate(a[3])),
        86 => link(s, at_fdcwd, a[0], at_fdcwd, a[1], 0),
        265 => link(s, fd, a[1], resolve(s, fdOf(a[2])), a[3], @truncate(a[4])),
        89 => readlink(s, at_fdcwd, a[0], a[1], a[2]),
        267 => readlink(s, fd, a[1], a[2], a[3]),
        // Calls on a descriptor: only on one of ours.
        0, 1, 3, 5, 8, 16, 17, 18, 19, 20, 32, 72, 73, 74, 75, 77, 91, 93, 217, 295, 296 => {
            if (!simulated(fd)) return null;
            // An `O_PATH` descriptor: `close`, `fstat`, `dup` and `fcntl`'s
            // descriptor calls; any other call is `EBADF`, as Linux's
            // `fdget` refuses it.
            if (handleOf(s, fd)) |h| if (h.path_only) switch (number) {
                3, 5, 32 => {},
                72 => switch (@as(u32, @truncate(a[1]))) {
                    0, 1, 2, 3, 1030 => {},
                    else => return fail(.BADF),
                },
                else => return fail(.BADF),
            };
            if (number == 16) return ioctl(s, fd, @truncate(a[1]), a[2]);
            // A duplicate of the random device is not emulated.
            const dups_it = number == 32 or (number == 72 and (@as(u32, @truncate(a[1])) == 0 or @as(u32, @truncate(a[1])) == 1030));
            if (fd == random_fd) return if (dups_it) null else randomDevice(s, number, a);
            return switch (number) {
                0 => read(s, fd, a[1], a[2], null),
                1 => write(s, fd, a[1], a[2], null),
                3 => closeFile(s, raw, true),
                32 => duplicate(s, fd),
                5 => fstat(s, fd, a[1]),
                8 => lseek(s, fd, @bitCast(a[1]), @truncate(a[2])),
                17 => read(s, fd, a[1], a[2], a[3]),
                18 => write(s, fd, a[1], a[2], a[3]),
                19 => vectors(s, fd, a[1], a[2], null, .read),
                20 => vectors(s, fd, a[1], a[2], null, .write),
                72 => fcntl(s, fd, raw, @truncate(a[1]), a[2]),
                73 => flock(s, fd, a[1]),
                74 => fsync(s, fd, false),
                75 => fsync(s, fd, true),
                77 => ftruncate(s, fd, a[1]),
                91 => changeOpen(s, fd, .{ .mode = @truncate(a[1]) }), // fchmod
                93 => changeOpen(s, fd, .{ .owner = .{ @truncate(a[1]), @truncate(a[2]) } }), // fchown
                217 => getdents(s, fd, a[1], a[2]),
                295 => vectors(s, fd, a[1], a[2], a[3], .read),
                296 => vectors(s, fd, a[1], a[2], a[3], .write),
                else => unreachable,
            };
        },
        76 => truncate(s, a[0], a[1]),
        82 => rename(s, at_fdcwd, a[0], at_fdcwd, a[1], 0),
        264 => rename(s, fd, a[1], resolve(s, fdOf(a[2])), a[3], 0),
        316 => rename(s, fd, a[1], resolve(s, fdOf(a[2])), a[3], @truncate(a[4])),
        87 => unlink(s, at_fdcwd, a[0], 0),
        84 => unlink(s, at_fdcwd, a[0], at_removedir),
        263 => unlink(s, fd, a[1], @truncate(a[2])),
        83 => mkdir(s, at_fdcwd, a[0], @truncate(a[1])),
        258 => mkdir(s, fd, a[1], @truncate(a[2])),
        4 => statPath(s, at_fdcwd, a[0], a[1], 0, .old),
        6 => statPath(s, at_fdcwd, a[0], a[1], at_symlink_nofollow, .old),
        262 => statPath(s, fd, a[1], a[2], @truncate(a[3]), .old),
        332 => statPath(s, fd, a[1], a[4], @truncate(a[2]), .x),
        21 => access(s, at_fdcwd, a[0], @truncate(a[1])),
        269, 439 => access(s, fd, a[1], @truncate(a[2])),
        90 => changePath(s, at_fdcwd, a[0], 0, .{ .mode = @truncate(a[1]) }), // chmod
        268 => changePath(s, fd, a[1], 0, .{ .mode = @truncate(a[2]) }), // fchmodat
        452 => changePath(s, fd, a[1], @truncate(a[3]), .{ .mode = @truncate(a[2]) }), // fchmodat2
        92 => changePath(s, at_fdcwd, a[0], 0, .{ .owner = .{ @truncate(a[1]), @truncate(a[2]) } }), // chown
        94 => changePath(s, at_fdcwd, a[0], at_symlink_nofollow, .{ .owner = .{ @truncate(a[1]), @truncate(a[2]) } }), // lchown
        260 => changePath(s, fd, a[1], @truncate(a[4]), .{ .owner = .{ @truncate(a[2]), @truncate(a[3]) } }), // fchownat
        95 => umask(s, @truncate(a[0])),
        79 => getcwd(s, a[0], a[1]),
        63 => uname(a[0]),
        302 => limitOf(@bitCast(@as(u32, @truncate(a[0]))), @truncate(a[1]), a[2], a[3]), // prlimit64
        97 => limitOf(0, @truncate(a[0]), 0, a[1]), // getrlimit
        102, 107 => s.currentUser().uid, // getuid, geteuid
        104, 108 => s.currentUser().gid, // getgid, getegid
        228 => clockGettime(s, @truncate(a[0]), a[1]),
        229 => if (clockOf(@truncate(a[0])) == null) fail(.INVAL) else clockGetres(a[1]),
        96 => gettimeofday(s, a[0]),
        201 => time(s, a[0]),
        204 => schedGetaffinity(s, a[1], a[2]),
        202 => futex(s, a),
        35 => sleep(s, 1, 0, a[0], a[1]),
        23 => selectSleep(s, a[0], .{ a[1], a[2], a[3] }, a[4], .timeval, 0),
        270 => selectSleep(s, a[0], .{ a[1], a[2], a[3] }, a[4], .timespec, a[5]),
        99 => sysinfo(s, a[0]),
        230 => sleep(s, @truncate(a[0]), @truncate(a[1]), a[2], a[3]),
        318 => getrandom(s, a[0], a[1]),
        else => null,
    };
}

// --- several messages ------------------------------------------------------------

const msg_dontwait = 0x40;
const msg_nosignal = 0x4000;
const msg_waitforone = 0x10000;
const clock_monotonic = 1;
/// `UIO_MAXIOV`: the most messages one call takes.
const messages_max = 1024;
/// `struct mmsghdr`: a `struct msghdr` (56 bytes), then `msg_len`.
const mmsghdr_bytes = 64;

/// `recvmmsg` and `sendmmsg` on a simulated socket (a sysnet one, or one
/// of a pair or a Unix-domain one): `recvmsg` or `sendmsg` over each
/// message in turn, its length into `msg_len`. How many were done, or the
/// error of the first. As on Linux: a later message's error ends the call
/// with the count; `sendmmsg` loses it, `recvmmsg` keeps it for the
/// socket's next call (`keepErrorOf`), and on a pair begins with one kept,
/// before any data; `MSG_WAITFORONE` stops waiting after the first message;
/// `recvmmsg`'s timeout is looked at only after each message (the first
/// can wait forever), on the node's monotonic clock, and what is left of
/// it is written back. Not emulated: a message the single call would not
/// emulate, wherever it is in the list.
fn messages(s: *Sim, number: u64, a: *const [6]u64, fd: i32) ?u64 {
    const pair = sysfd.isFd(fd);
    if (!pair and !sysnet.isSocketFd(fd)) return if (simulated(fd)) fail(.NOTSOCK) else null;
    sysfd.touched(fd);
    const receiving = number == 299;
    var flags: u32 = @truncate(a[3]);
    const once = receiving and flags & msg_waitforone != 0;
    flags &= ~@as(u32, msg_waitforone); // `sendmmsg` ignores it
    var deadline: ?i128 = null;
    if (receiving and a[4] != 0) {
        const t = @as(*align(1) const Timespec, @ptrFromInt(a[4])).*;
        if (t.sec < 0 or t.nsec < 0 or t.nsec >= std.time.ns_per_s) return fail(.INVAL);
        deadline = clockNs(s, clock_monotonic).? +| (@as(i128, t.sec) * std.time.ns_per_s + t.nsec);
    }
    const count = @min(@as(u32, @truncate(a[2])), messages_max);
    if (count > 0 and a[1] == 0) return fail(.FAULT);
    if (receiving and pair) if (sysfd.takeErrorOf(fd)) |e| return e;
    var done: u32 = 0;
    while (done < count) {
        const header = a[1] + @as(u64, done) * mmsghdr_bytes;
        const one = [6]u64{ a[0], header, if (once and done > 0) flags | msg_dontwait else flags, 0, 0, 0 };
        const call: u64 = if (receiving) 47 else 46;
        const rc = (if (pair) sysfd.emulate(s, call, &one) else sysnet.emulate(s, call, &one)) orelse return null;
        if (@as(i64, @bitCast(rc)) < 0) {
            if (done == 0) return rc;
            if (receiving) if (pair) sysfd.keepErrorOf(fd, rc) else sysnet.keepErrorOf(fd, rc);
            break;
        }
        @as(*align(1) u32, @ptrFromInt(header + 56)).* = @truncate(rc);
        done += 1;
        if (deadline) |d| if (clockNs(s, clock_monotonic).? >= d) break;
    }
    if (deadline) |d| {
        const left: i128 = @max(0, d - clockNs(s, clock_monotonic).?);
        @as(*align(1) Timespec, @ptrFromInt(a[4])).* = .{
            .sec = @intCast(@divFloor(left, std.time.ns_per_s)),
            .nsec = @intCast(@mod(left, std.time.ns_per_s)),
        };
    }
    return done;
}

// --- files -------------------------------------------------------------------

/// `ioctl` on a file, a directory or the random device: the requests
/// that ask whether it is a terminal (`TCGETS` and `TCGETS2`, which are
/// `isatty`, and `TIOCGWINSZ`, which musl's `fopen` makes to choose its
/// buffering), and it is not; and `FICLONE` (revision 187), which makes
/// the file a clone of the one `arg` names. Any other is not emulated.
fn ioctl(s: *Sim, fd: i32, request: u32, arg: u64) ?u64 {
    if (fd != root_fd and fd != random_fd and handleOf(s, fd) == null) return fail(.BADF);
    return switch (request) {
        0x5401, 0x802C542A, 0x5413 => fail(.NOTTY),
        ficlone => ficloneFrom(s, fd, arg),
        else => null,
    };
}

const ficlone = 0x40049409;

/// `ioctl(fd, FICLONE, src_fd)`. Linux refuses a destination not open for
/// writing or a source not open for reading with `EBADF`, two mounts with
/// `EXDEV`, a filesystem without reflinks with `EOPNOTSUPP` and a
/// directory with `EISDIR`.
fn ficloneFrom(s: *Sim, fd: i32, arg: u64) ?u64 {
    // The source may be a duplicate (`dup`): the file it names.
    const src_fd: i32 = resolve(s, fdOf(arg));
    if (fd == root_fd or fd == random_fd) return fail(.BADF);
    // A source that is not one of the simulated filesystem's files (a
    // pipe, a socket, a real file) is on another device at best.
    if (src_fd == dead_fd) return fail(.BADF);
    if (!simulated(src_fd) or src_fd == root_fd or src_fd == random_fd) return fail(.XDEV);
    if (handleOf(s, src_fd) == null) return fail(.BADF);
    const same = handleOf(s, src_fd).?.inode == handleOf(s, fd).?.inode;
    s.fileClone(fileOf(src_fd), fileOf(fd)) catch |err| return fail(switch (err) {
        // A file onto itself, on a filesystem that can clone: `EINVAL`.
        error.OperationUnsupported => if (same and s.vfs.reflinksAt(handleOf(s, fd).?.inode)) .INVAL else .OPNOTSUPP,
        else => errnoOf(err),
    });
    return 0;
}

// --- /proc (revision 160) ---------------------------------------------------------

/// What `/proc/self/exe` names: a fixed path, the same on every machine
/// and in every run, where nothing is unless the test puts something
/// there. The test binary's own path is the host's, and would make a run
/// that prints or hashes it differ from machine to machine.
pub const self_exe = "/bin/program";

const proc_files = [_][]const u8{
    "/proc/meminfo",
    "/proc/uptime",
    "/proc/loadavg",
    "/proc/version",
    "/proc/cpuinfo",
    "/proc/sys/kernel/random/uuid",
    "/proc/sys/kernel/random/boot_id",
    "/proc/sys/kernel/hostname",
    "/proc/sys/kernel/osrelease",
    "/proc/sys/kernel/ostype",
};

/// Which of the `/proc` files the simulation answers `path` is.
pub fn procIndex(path: []const u8) ?u8 {
    for (proc_files, 0..) |f, i| if (std.mem.eql(u8, path, f)) return @intCast(i);
    return null;
}

/// A text descriptor's file is one a rule of the test's gives
/// (`Calls.strayFile`, revision 183), not one of `proc_files`: its
/// number among the run's stray answers, with this bit.
pub const stray_file_bit: u8 = 0x80;

/// Entry point for `syscalls.zig`: a rule's answer for a call `emulate`
/// left unanswered.
pub fn strayRule(number: u64, a: *const [6]u64) ?u64 {
    _ = a;
    const s = Sim.activeOrNull() orelse return null;
    return s.strayAnswer(number);
}

/// The file of the host's trees a rule gives for `path`, as `procIndex`.
fn strayFile(s: *Sim, path: []const u8) ?u8 {
    if (s.strays.len == 0 or s.tasks[s.current].harness) return null;
    s.touchGlobal();
    return stray_file_bit | (s.strays.file(path) orelse return null);
}

pub fn procName(which: u8) []const u8 {
    if (which & stray_file_bit != 0) {
        const s = Sim.activeOrNull() orelse return "";
        return s.strays.entries[which & ~stray_file_bit].path();
    }
    return proc_files[which];
}

/// A `/proc/sys` file: made anew at every read, and sought from a size
/// of 0.
pub fn procSysctl(which: u8) bool {
    if (which & stray_file_bit != 0) return false;
    return std.mem.startsWith(u8, proc_files[which], "/proc/sys/");
}

/// Its mode, as procfs gives it: the host name may be written (by one
/// allowed to); the rest are read-only.
pub fn procMode(which: u8) u32 {
    if (which & stray_file_bit != 0) return 0o100444;
    return if (std.mem.eql(u8, proc_files[which], "/proc/sys/kernel/hostname")) 0o100644 else 0o100444;
}

/// Each node's boot id, drawn at its first asking and kept until it boots
/// again (its crash), as Linux keeps one per boot.
threadlocal var boot_ids: [@import("../model/net.zig").nodes_limit]?[16]u8 = @splat(null);

/// The text of the `/proc` file `which`, into `buf`, consistent with the
/// rest of what the simulation tells the program: `sysinfo`'s memory (all
/// free, no swap), the node's boot clock for its uptime, `uname`'s name
/// and release, the processors `Options.processors` says, randomness from
/// the run's seed.
pub fn procText(s: *Sim, which: u8, buf: []u8) []const u8 {
    if (which & stray_file_bit != 0) {
        const i = which & ~stray_file_bit;
        // The rule may be gone (a descriptor kept past the run's end).
        if (i >= s.strays.len or !s.strays.entries[i].is_file) return buf[0..0];
        const text = s.strays.contents(i);
        @memcpy(buf[0..text.len], text);
        return buf[0..text.len];
    }
    var w: std.Io.Writer = .fixed(buf);
    const path = proc_files[which];
    if (std.mem.eql(u8, path, "/proc/meminfo")) {
        const kb = sysinfo_ram / 1024;
        w.print("MemTotal:       {d:>8} kB\nMemFree:        {d:>8} kB\nMemAvailable:   {d:>8} kB\n", .{ kb, kb, kb }) catch {};
        for ([_][]const u8{ "Buffers", "Cached", "SwapCached", "Active", "Inactive", "SwapTotal", "SwapFree", "Dirty", "Writeback", "AnonPages", "Mapped", "Shmem", "Slab", "SReclaimable", "SUnreclaim", "CommitLimit", "Committed_AS" }) |name| {
            w.print("{s}:", .{name}) catch {};
            for (0..16 - name.len - 1) |_| w.writeByte(' ') catch {};
            w.writeAll("       0 kB\n") catch {};
        }
        w.writeAll("HugePages_Total:       0\nHugePages_Free:        0\nHugepagesize:       2048 kB\n") catch {};
    } else if (std.mem.eql(u8, path, "/proc/uptime")) {
        const up: u64 = @intCast(@max(0, clockNs(s, 7).?));
        const cs = up / (10 * std.time.ns_per_ms);
        const idle = cs * @as(u64, @intCast(std.math.clamp(s.config.processors, 1, 64)));
        w.print("{d}.{d:0>2} {d}.{d:0>2}\n", .{ cs / 100, cs % 100, idle / 100, idle % 100 }) catch {};
    } else if (std.mem.eql(u8, path, "/proc/loadavg")) {
        w.writeAll("0.00 0.00 0.00 1/1 1\n") catch {};
    } else if (std.mem.eql(u8, path, "/proc/version")) {
        w.writeAll("Linux version 6.1.0 (tardis@tardis) (gcc (GCC) 12.2.0, GNU ld (GNU Binutils) 2.40) #1 SMP\n") catch {};
    } else if (std.mem.eql(u8, path, "/proc/cpuinfo")) {
        const n: u64 = @intCast(std.math.clamp(s.config.processors, 1, 64));
        for (0..n) |i| w.print("processor\t: {d}\nvendor_id\t: TARDIS\nmodel name\t: TARDIS simulated processor\ncpu MHz\t\t: 1000.000\nphysical id\t: 0\nsiblings\t: {d}\ncore id\t\t: {d}\ncpu cores\t: {d}\n\n", .{ i, n, i, n }) catch {};
    } else if (std.mem.eql(u8, path, "/proc/sys/kernel/random/uuid")) {
        var b: [16]u8 = undefined;
        s.io().random(&b);
        writeUuid(&w, b);
    } else if (std.mem.eql(u8, path, "/proc/sys/kernel/random/boot_id")) {
        const slot = &boot_ids[s.currentNode()];
        if (slot.* == null) {
            var b: [16]u8 = undefined;
            s.io().random(&b);
            slot.* = b;
        }
        writeUuid(&w, slot.*.?);
    } else if (std.mem.eql(u8, path, "/proc/sys/kernel/hostname")) {
        w.writeAll("tardis\n") catch {};
    } else if (std.mem.eql(u8, path, "/proc/sys/kernel/osrelease")) {
        w.writeAll("6.1.0\n") catch {};
    } else if (std.mem.eql(u8, path, "/proc/sys/kernel/ostype")) {
        w.writeAll("Linux\n") catch {};
    } else unreachable;
    return w.buffered();
}

/// A version 4 UUID, as the kernel's `uuid` file gives one.
fn writeUuid(w: *std.Io.Writer, raw: [16]u8) void {
    var b = raw;
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    w.print("{s}-{s}-{s}-{s}-{s}\n", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) catch {};
}

/// A file a language's runtime reads to learn about the machine, which
/// is answered as missing: at once, with no event and no decision, so
/// that the run in which the runtime happens to ask (often once in the
/// life of the process) is the same run as every other of its seed. Each
/// runtime takes the missing file as a default, and where the question is
/// the number of processors it goes on to `sched_getaffinity`, which says
/// one, or what `Options.processors` says.
///
/// - glibc's allocator asks whether the kernel overcommits memory, the
///   first time a thread's heap shrinks.
/// - glibc (2.41 was run; 2.36 and later by its source) counts
///   processors from `online` and `possible`, then from `/proc/stat`
///   (`sysconf`, `get_nprocs`, and through them C++'s
///   `hardware_concurrency`). musl asks `sched_getaffinity` only.
/// - Rust's `available_parallelism` reads the process's cgroup for a
///   limit on processor time. tokio sizes its runtime with it.
///
/// Only an `open` for reading of exactly these paths (one that writes or
/// creates is a stray, as before). A program that reads one of them
/// for its own purposes finds it missing too, and is not told that it
/// asked about the real machine; any other path under `/proc` or `/sys`
/// is still a stray.
fn libcProbe(path: []const u8) bool {
    const probes = [_][]const u8{
        "/proc/sys/vm/overcommit_memory",
        "/sys/devices/system/cpu/online",
        "/sys/devices/system/cpu/possible",
        "/proc/stat",
        "/proc/self/cgroup",
    };
    for (probes) |probe| {
        if (std.mem.eql(u8, path, probe)) return true;
    }
    return false;
}

fn open(s: *Sim, dirfd: i32, path_ptr: u64, flags_in: u32, mode: u32) ?u64 {
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    // `O_PATH` takes no other flag but `O_DIRECTORY`, `O_NOFOLLOW` and
    // `O_CLOEXEC`: Linux ignores the rest, and opens nothing for reading.
    const flags = if (flags_in & o_path != 0) flags_in & (o_path | o_directory | o_nofollow) else flags_in;
    // A path descriptor of a `/proc` file or the random device, which the
    // file system does not hold: not done.
    // A file of the host's trees a rule of the test's gives (revision
    // 183): before the answers below, which it may replace.
    const given = if (hostPath(path)) strayFile(s, path) else null;
    if (flags & o_path != 0 and (given != null or procIndex(path) != null or isRandomDevice(path) or libcProbe(path))) return null;
    if (flags & (o_accmode | o_creat) == 0 and given == null and libcProbe(path)) return fail(.NOENT);
    // A `/proc` file the simulation answers, opened for reading.
    if (given orelse procIndex(path)) |which| {
        if (flags & (o_accmode | o_creat) != 0) return null; // written to: not the simulation's
        if (flags & o_directory != 0) return fail(.NOTDIR);
        const opened = sysfd.openText(s, which);
        if (which & stray_file_bit != 0 and @as(i64, @bitCast(opened)) >= 0) {
            const e = &s.strays.entries[which & ~stray_file_bit];
            e.hits +|= 1;
            // a: which of the run's stray answers; b: its bytes.
            s.traceOnly(.note, which & ~stray_file_bit, e.text_len, 0, "stray file opened");
        }
        return opened;
    }
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    const io = s.io();
    const acc = flags & o_accmode;
    if (acc == o_accmode) return fail(.INVAL);
    if (acc == 0 and flags & o_creat == 0 and isRandomDevice(path)) return @as(u32, @bitCast(random_fd));
    if (flags & o_tmpfile != 0) return fail(.OPNOTSUPP);
    // The last component a symbolic link: `ELOOP` with `O_NOFOLLOW`
    // (`O_CREAT|O_EXCL` never follows one, and says `EEXIST`).
    if (flags & o_nofollow != 0 and !(flags & o_creat != 0 and flags & o_excl != 0) and lastIsLink(s, dirfd, path)) {
        // A descriptor of the link itself (`O_PATH|O_NOFOLLOW`): not done.
        return if (flags & o_path != 0) null else fail(.LOOP);
    }
    var handle: Io.File.Handle = undefined;
    var truncated = false;
    if (flags & o_creat != 0) {
        if (flags & o_directory != 0) return fail(.INVAL);
        // What it wants of a file that is there: `O_TRUNC` writes to it,
        // whatever the access (`std.Io` cannot say read only here).
        s.create_want = .{ .read = acc != o_wronly, .write = acc != 0 or flags & o_trunc != 0 };
        const f = dir.createFile(io, path, .{
            .permissions = .fromMode(mode & 0o7777),
            .read = acc != o_wronly,
            .truncate = flags & o_trunc != 0,
            .exclusive = flags & o_excl != 0,
        }) catch |err| return fail(errnoOf(err));
        truncated = s.vfs.truncated;
        handle = f.handle;
        if (acc == 0) if (s.vfs.handle(@bitCast(@as(i32, handle)))) |h| {
            h.writable = false;
        } else |_| {};
    } else if (flags & o_directory != 0) {
        const d = dir.openDir(io, path, .{ .iterate = flags & o_path == 0 }) catch |err| return fail(openErrno(s, dirfd, path, flags, err));
        // Linux refuses a directory opened for writing.
        if (acc != 0 or flags & o_trunc != 0) {
            d.close(io);
            return fail(.ISDIR);
        }
        handle = d.handle;
    } else {
        const f = dir.openFile(io, path, .{
            .mode = switch (acc) {
                0 => .read_only,
                o_wronly => .write_only,
                else => .read_write,
            },
            .allow_directory = true,
            .path_only = flags & o_path != 0,
        }) catch |err| return fail(openErrno(s, dirfd, path, flags, err));
        handle = f.handle;
        // A directory with O_TRUNC is EISDIR, whatever the access.
        if (flags & o_trunc != 0 and isDirHandle(s, f.handle)) {
            f.close(io);
            return fail(.ISDIR);
        }
        // Linux truncates a regular file even when it is opened read-only.
        if (flags & o_trunc != 0) {
            if (acc == 0) if (s.vfs.handle(@bitCast(@as(i32, f.handle)))) |h| {
                s.vfs.need(h.inode, .{ .write = true }) catch |err| {
                    f.close(io);
                    return fail(errnoOf(err));
                };
            } else |_| {};
            if (s.vfs.handle(@bitCast(@as(i32, f.handle)))) |h| {
                h.opening = true;
            } else |_| {}
            const held = holdTemp(s, f);
            // Part of the open, not an operation of its own (revision 177).
            const quiet = s.rulesQuiet();
            quiet.* += 1;
            defer quiet.* -= 1;
            truncateAny(s, f.handle) catch |err| {
                releaseTemp(held);
                f.close(io);
                return fail(errnoOf(err));
            };
            releaseTemp(held);
        }
    }
    if (s.vfs.handle(@bitCast(@as(i32, handle)))) |h| {
        h.append = flags & o_append != 0;
        h.sync_writes = if (flags & o_sync == o_sync) .all else if (flags & o_dsync != 0) .data else .none;
        h.direct = flags & o_direct != 0;
        if (flags & o_path != 0) {
            h.path_only = true;
            h.readable = false;
            h.writable = false;
        }
        h.opening = false;
    } else |_| {}
    if (flags & o_path == 0) {
        const value: u32 = @bitCast(@as(i32, handle));
        s.noteOpened(value);
        // After the open, as in Linux 6.18 (before it, in older ones); a
        // file the open made is not cut short.
        if (flags & o_trunc != 0 and (flags & o_creat == 0 or truncated)) s.notifyHandle(value, sysnotify.in_modify, false);
    }
    if (flags & o_trunc != 0) resizeNode(s);
    return fdFromHandle(handle);
}

/// Whether the last component of `path` is a symbolic link, looked up
/// in the node's file system itself: no scheduling point, no event, no
/// fault, so a program that passes `O_NOFOLLOW` runs as it did before the
/// flag was looked at (revision 163).
fn lastIsLink(s: *Sim, dirfd: i32, path: []const u8) bool {
    return kindAt(s, dirfd, path, false) == .symlink;
}

fn kindAt(s: *Sim, dirfd: i32, path: []const u8, follow: bool) ?vfs_mod.Kind {
    const own = if (dirfd == at_fdcwd) s.programDir() orelse vfs_mod.root_handle_value else vfs_mod.root_handle_value;
    const base: vfs_mod.InodeId = if (dirfd == root_fd or (path.len > 0 and path[0] == '/'))
        vfs_mod.root_inode
    else if (dirfd == at_fdcwd)
        (if (own == vfs_mod.root_handle_value) vfs_mod.root_inode else (s.vfs.handle(own) catch return null).inode)
    else
        (handleOf(s, dirfd) orelse return null).inode;
    const ino = s.vfs.lookupEx(base, path, follow) catch return null;
    return s.vfs.inodes[ino].kind;
}

/// What `path` names from the working directory, for a call that watches
/// it: found as `kindAt` finds it.
pub fn inodeAt(s: *Sim, path_ptr: u64, follow: bool, only_dir: bool) PathFile {
    const path = cstr(path_ptr) orelse return .{ .err = .FAULT };
    const dir = switch (dirOf(s, at_fdcwd, path)) {
        .dir => |d| d,
        .closed => return .{ .err = .BADF },
        .foreign => return .foreign,
    };
    const value: u32 = @bitCast(@as(i32, dir.handle));
    if (path.len == 0) return .{ .err = .NOENT };
    const base = if (value == vfs_mod.root_handle_value) vfs_mod.root_inode else (s.vfs.handle(value) catch return .{ .err = .NOENT }).inode;
    const ino = s.vfs.lookupEx(base, path, follow) catch |err| return .{ .err = errnoOf(err) };
    if (only_dir and s.vfs.inodes[ino].kind != .dir) return .{ .err = .NOTDIR };
    s.vfs.need(ino, .{ .read = true }) catch |err| return .{ .err = errnoOf(err) };
    return .{ .inode = ino };
}

/// The errno of an `open` that failed: Linux says that a directory cannot
/// be written before it looks at its bits (`may_open`).
fn openErrno(s: *Sim, dirfd: i32, path: []const u8, flags: u32, err: anyerror) E {
    if (err == error.AccessDenied and (flags & o_accmode != 0 or flags & o_trunc != 0) and kindAt(s, dirfd, path, true) == .dir) return .ISDIR;
    return errnoOf(err);
}

fn isDirHandle(s: *Sim, handle: Io.File.Handle) bool {
    const h = s.vfs.handle(@bitCast(@as(i32, handle))) catch return false;
    return s.vfs.inodes[h.inode].kind == .dir;
}

/// Sets a file's length to zero whatever access its handle has.
fn truncateAny(s: *Sim, handle: Io.File.Handle) !void {
    const h = try s.vfs.handle(@bitCast(@as(i32, handle)));
    const was = h.writable;
    h.writable = true;
    defer h.writable = was;
    const f: Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    try f.setLength(s.io(), 0);
}

/// `sched_getaffinity`: the processors the test asked for
/// (`Options.processors`, one unless it says otherwise), the same on
/// every machine, so code that sizes itself by the processor count runs
/// the same everywhere. The first so many, as a mask of 64.
fn schedGetaffinity(s: *Sim, len: u64, mask_ptr: u64) u64 {
    if (len < 8) return fail(.INVAL);
    if (mask_ptr == 0) return fail(.FAULT);
    const count: u7 = @intCast(std.math.clamp(s.config.processors, 1, 64));
    const bits: u64 = if (count == 64) ~@as(u64, 0) else (@as(u64, 1) << @intCast(count)) - 1;
    @as(*align(1) u64, @ptrFromInt(mask_ptr)).* = std.mem.nativeToLittle(u64, bits);
    return 8;
}

/// The calls on the random device's descriptor.
fn randomDevice(s: *Sim, number: u64, a: *const [6]u64) u64 {
    switch (number) {
        0, 17 => return getrandom(s, a[1], a[2]),
        3 => return 0,
        5 => {
            if (a[1] == 0) return fail(.FAULT);
            @as(*align(1) KernelStat, @ptrFromInt(a[1])).* = .{
                .dev = 5,
                .ino = 9,
                .nlink = 1,
                .mode = 0o020666, // a character device
                .uid = 0,
                .gid = 0,
                .rdev = 0x109,
                .size = 0,
                .blksize = vfs_mod.page_bytes,
                .blocks = 0,
                .atime = .{ 0, 0 },
                .mtime = .{ 0, 0 },
                .ctime = .{ 0, 0 },
            };
            return 0;
        },
        72 => return switch (@as(u32, @truncate(a[1]))) {
            1 => 1, // F_GETFD
            2 => 0, // F_SETFD
            3 => 0o100000, // F_GETFL: O_RDONLY | O_LARGEFILE
            else => fail(.INVAL),
        },
        8 => return 0, // lseek
        19 => return vectorsRandom(s, a[1], a[2]),
        else => return fail(.BADF), // not open for writing
    }
}

fn vectorsRandom(s: *Sim, iov_ptr: u64, count: u64) u64 {
    if (count == 0) return 0;
    if (iov_ptr == 0) return fail(.FAULT);
    const first = @as(*align(1) const [2]u64, @ptrFromInt(iov_ptr)).*;
    return getrandom(s, first[0], first[1]);
}

/// `close`; `by_process`: the process closing a descriptor, which gives
/// up its POSIX locks on the file (false for a passed descriptor
/// dropped).
fn closeFile(s: *Sim, raw: i32, by_process: bool) u64 {
    if (raw == root_fd) {
        // Always open; a `flock` lock of the root goes with the call, as
        // with the last descriptor of an open file.
        if (dropLocks(s.currentNode(), valueOf(root_fd))) s.wakeNetwork();
        return 0;
    }
    const fd = resolve(s, raw);
    const closing = handleOf(s, fd) orelse return fail(.BADF);
    const node = s.currentNode();
    const value = valueOf(fd);
    // The process's POSIX locks on the file go when it closes any
    // descriptor of it, as POSIX has it; a POSIX lock that waits through
    // this number will find it closed.
    if (by_process) {
        if (dropPosixLocks(node, posixOwner(s.currentProc()), closing.inode)) s.wakeNetwork();
        for (&waiters) |*w| if (w.used and w.node == node and w.proc == s.currentProc() and w.number == raw) {
            w.number_closed = true;
        };
    }
    if (isDupFd(raw)) {
        dups[@intCast(raw - dup_base)] = .{};
        // The handle is closed with its last number.
        if (holds(s, &dups, node, value) != null) return 0;
        (holds(s, &orphans, node, value) orelse return 0).* = .{};
    } else if (holds(s, &dups, node, value) != null) {
        // As many orphans as duplicates at most: there is room.
        for (&orphans) |*o| {
            if (o.live(s)) continue;
            o.* = .{ .used = true, .node = node, .value = value };
            return 0;
        }
        unreachable;
    }
    // Its locks go with it: whoever waits for one of them looks again.
    // Whoever waits to lock through it stops waiting.
    var wake = dropLocks(node, value);
    for (&waiters) |*w| if (w.used and w.node == node and w.value == value) {
        w.closed = true;
        wake = true;
    };
    if (wake) s.wakeNetwork();
    fileOf(fd).close(s.io());
    return 0;
}

fn userBytes(ptr: u64, len: u64) ?[]u8 {
    if (ptr == 0) return null;
    return @as([*]u8, @ptrFromInt(ptr))[0..@min(len, rw_bytes_max)];
}

const Direction = enum { read, write };

/// What the kernel checks before it looks at the count, so that a
/// transfer of no bytes fails as one of some bytes would.
fn refused(s: *Sim, fd: i32, direction: Direction) ?E {
    const h = handleOf(s, fd) orelse return .BADF;
    switch (direction) {
        .read => {
            if (!h.readable) return .BADF;
            if (s.vfs.inodes[h.inode].kind == .dir) return .ISDIR;
        },
        .write => if (!h.writable) return .BADF,
    }
    return null;
}

/// `read` (at the descriptor's position, which moves) or `pread64`.
fn read(s: *Sim, fd: i32, buf_ptr: u64, len: u64, offset: ?u64) u64 {
    if (refused(s, fd, .read)) |e| return fail(e);
    if (len == 0) return 0;
    var bufs: [1][]u8 = .{userBytes(buf_ptr, len) orelse return fail(.FAULT)};
    return readInto(s, fd, &bufs, offset);
}

fn readInto(s: *Sim, fd: i32, bufs: []const []u8, offset: ?u64) u64 {
    if (misaligned(s, fd, @ptrCast(bufs), offset, .read)) return fail(.INVAL);
    // What was stored into a mapping is what a read sees.
    if (backingFor(s, fd)) |b| _ = syncOut(s, b);
    const io = s.io();
    const f = fileOf(fd);
    if (offset) |at| {
        if (@as(i64, @bitCast(at)) < 0) return fail(.INVAL);
        return f.readPositional(io, bufs, at) catch |err| return fail(errnoOf(err));
    }
    return f.readStreaming(io, bufs) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => fail(errnoOf(err)),
    };
}

/// `write` or `pwrite64`. A descriptor opened with `O_APPEND` writes at
/// the end either way, as on Linux (the simulator's handle carries the
/// flag, and finds the end after any yield).
fn write(s: *Sim, fd: i32, buf_ptr: u64, len: u64, offset: ?u64) u64 {
    if (refused(s, fd, .write)) |e| return fail(e);
    if (len == 0) return 0;
    const bufs: [1][]const u8 = .{userBytes(buf_ptr, len) orelse return fail(.FAULT)};
    return writeFrom(s, fd, &bufs, offset);
}

fn writeFrom(s: *Sim, fd: i32, bufs: []const []const u8, offset: ?u64) u64 {
    if (misaligned(s, fd, @ptrCast(bufs), offset, .write)) return fail(.INVAL);
    const rc = writeFromUnsynced(s, fd, bufs, offset);
    if (@as(i64, @bitCast(rc)) <= 0) return rc;
    // `O_SYNC`, `O_DSYNC`: the write is synced before it returns; a sync
    // that fails fails the write (Linux's `generic_write_sync`).
    const kind = (handleOf(s, fd) orelse return rc).sync_writes;
    if (kind != .none) {
        // Part of the write (revision 177).
        const quiet = s.rulesQuiet();
        quiet.* += 1;
        defer quiet.* -= 1;
        const synced = fsync(s, fd, kind == .data);
        if (synced != 0) return synced;
    }
    return rc;
}

/// `O_DIRECT`: a transfer whose buffers, lengths or offset are not on the
/// device's logical blocks is refused, as ext4's and XFS's are. An
/// appending write's offset is the file's end (where Linux checks it); a
/// read at or past the end returns 0 unchecked.
fn misaligned(s: *Sim, fd: i32, bufs: []const []const u8, offset: ?u64, direction: Direction) bool {
    const h = handleOf(s, fd) orelse return false;
    if (!h.direct) return false;
    const size = s.vfs.inodes[h.inode].cur_len_bytes;
    const at = if (direction == .write and h.append) size else offset orelse h.pos;
    if (direction == .read and at >= size) return false;
    if (at % direct_align != 0) return true;
    for (bufs) |b| {
        if (@intFromPtr(b.ptr) % direct_align != 0 or b.len % direct_align != 0) return true;
    }
    return false;
}

fn writeFromUnsynced(s: *Sim, fd: i32, bufs: []const []const u8, offset: ?u64) u64 {
    const io = s.io();
    const f = fileOf(fd);
    // A mapping of the file keeps what was stored into it elsewhere, and
    // sees the bytes written.
    if (backingFor(s, fd)) |m| _ = syncOut(s, m);
    if (offset) |at| {
        if (@as(i64, @bitCast(at)) < 0) return fail(.INVAL);
        const n = f.writePositional(io, bufs, at) catch |err| return fail(errnoOf(err));
        afterWrite(s, fd, at, n);
        return n;
    }
    const n = f.writeStreaming(io, &.{}, bufs, 1) catch |err| return fail(errnoOf(err));
    afterWrite(s, fd, null, n);
    return n;
}

/// `readv`, `writev`, `preadv`, `pwritev`: the first `iovecs_max` vectors
/// (a short transfer is always allowed).
fn vectors(s: *Sim, fd: i32, iov_ptr: u64, count: u64, offset: ?u64, comptime direction: Direction) u64 {
    if (offset) |at| if (@as(i64, @bitCast(at)) < 0) return fail(.INVAL);
    // Of nothing, Linux reads a directory too.
    if (refused(s, fd, direction)) |e| if (e != .ISDIR) return fail(e);
    if (count == 0) return readNothing(s, fd, direction);
    if (iov_ptr == 0) return fail(.FAULT);
    if (count > 1024) return fail(.INVAL);
    const Vec = extern struct { base: u64, len: u64 };
    const iov = @as([*]align(1) const Vec, @ptrFromInt(iov_ptr))[0..@min(count, iovecs_max)];
    var bufs: [iovecs_max][]u8 = undefined;
    var n: usize = 0;
    for (iov) |v| {
        if (v.len == 0) continue;
        bufs[n] = userBytes(v.base, v.len) orelse return fail(.FAULT);
        n += 1;
    }
    if (n == 0) return readNothing(s, fd, direction);
    if (refused(s, fd, direction)) |e| return fail(e);
    switch (direction) {
        .read => {
            const got = readInto(s, fd, bufs[0..n], offset);
            return if (got == 0) readNothing(s, fd, .read) else got;
        },
        .write => return writeFrom(s, fd, @ptrCast(bufs[0..n]), offset),
    }
}

/// `readv` tells who watches the file also when it read nothing, which
/// `read` does not.
fn readNothing(s: *Sim, fd: i32, direction: Direction) u64 {
    if (direction == .read) s.notifyHandle(valueOf(resolve(s, fd)), sysnotify.in_access, true);
    return 0;
}

fn lseek(s: *Sim, fd: i32, offset: i64, whence: u32) u64 {
    const h = handleOf(s, fd) orelse return fail(.BADF);
    const node = &s.vfs.inodes[h.inode];
    const base: i64 = switch (whence) {
        0 => 0,
        1 => @intCast(h.pos),
        // A directory has no end to seek from (ext4 says the same).
        2 => if (node.kind == .dir) return fail(.INVAL) else @intCast(node.cur_len_bytes),
        else => return fail(.INVAL),
    };
    const pos = std.math.add(i64, base, offset) catch return fail(.OVERFLOW);
    if (pos < 0) return fail(.INVAL);
    h.pos = @intCast(pos);
    // A directory's position is the number of entries passed, which is
    // what `getdents64` gives as `d_off`. At 0 (`rewinddir`) the listing
    // starts again, in a newly drawn order.
    if (node.kind == .dir) {
        if (pos == 0) h.list = @splat(0) else h.list[0] = std.math.cast(u32, pos) orelse return fail(.INVAL);
    }
    return @intCast(pos);
}

/// `fsync`, or `fdatasync` with `data_only`.
fn fsync(s: *Sim, fd: i32, data_only: bool) u64 {
    if (fd == root_fd) {
        // The root has no handle of its own: one is opened for the sync.
        const io = s.io();
        // The open is the emulator's; the sync is the program's (revision 177).
        const quiet = s.rulesQuiet();
        quiet.* += 1;
        const opened = Sim.rootDir().openFile(io, ".", .{});
        quiet.* -= 1;
        const root = opened catch |err| return fail(errnoOf(err));
        defer root.close(io);
        const held = holdTemp(s, root);
        defer releaseTemp(held);
        root.sync(io) catch |err| return fail(errnoOf(err));
        return 0;
    }
    if (handleOf(s, fd) == null) return fail(.BADF);
    // Stored into a mapping is in the file, and the sync keeps it; a
    // store that could not be written (the disk full) fails the sync.
    if (backingFor(s, fd)) |b| if (syncOut(s, b)) |e| return fail(e);
    if (data_only) {
        s.fileDataSync(fileOf(fd)) catch |err| return fail(errnoOf(err));
    } else {
        fileOf(fd).sync(s.io()) catch |err| return fail(errnoOf(err));
    }
    // A page the disk put wrong is wrong in the mappings too: they are of
    // the page cache, which has let go of it.
    if (s.damaged) |d| if (backingFor(s, fd)) |b| {
        syncIn(s, b, @as(u64, d.page) * page, page);
        if (d.onto) |o| syncIn(s, b, @as(u64, o) * page, page);
    };
    return 0;
}

fn ftruncate(s: *Sim, fd: i32, len: u64) u64 {
    const h = handleOf(s, fd) orelse return fail(.BADF);
    if (@as(i64, @bitCast(len)) < 0) return fail(.INVAL);
    if (!h.writable or s.vfs.inodes[h.inode].kind != .file) return fail(.INVAL);
    if (backingFor(s, fd)) |m| _ = syncOut(s, m);
    fileOf(fd).setLength(s.io(), len) catch |err| return fail(errnoOf(err));
    // Looked up again: the call may have let another task map the file.
    resizeNode(s);
    return 0;
}

fn truncate(s: *Sim, path_ptr: u64, len: u64) ?u64 {
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    if (@as(i64, @bitCast(len)) < 0) return fail(.INVAL);
    if (hostPath(path)) return null;
    const io = s.io();
    // The open is the emulator's; setting the length is the program's
    // (revision 177).
    const quiet = s.rulesQuiet();
    quiet.* += 1;
    const opened = Sim.rootDir().openFile(io, path, .{ .mode = .write_only, .allow_directory = false });
    quiet.* -= 1;
    const f = opened catch |err| return fail(errnoOf(err));
    defer f.close(io);
    const held = holdTemp(s, f);
    defer releaseTemp(held);
    if (backingFor(s, @bitCast(@as(u32, @bitCast(@as(i32, f.handle))) | fd_bit))) |m| _ = syncOut(s, m);
    f.setLength(io, len) catch |err| return fail(errnoOf(err));
    resizeNode(s);
    return 0;
}

// --- file mappings ------------------------------------------------------------------
//
// `mmap` of a simulated file, `MAP_SHARED` or `MAP_PRIVATE`. The kernel
// has no such file, so the harness makes one it has: a memory file
// (`memfd_create`) per mapped simulated file, holding its bytes, and maps
// that where the code asked, with the code's own address, protection,
// flags and offset. Every mapping of one file is of the one memory file,
// so a store through one is seen through another at once, and a private
// mapping sees the file until it writes to a page, as on Linux. The
// memory file is as long as the simulated file, to whole pages: a page
// wholly past the end raises `SIGBUS`, as on Linux. A mapped file is
// kept (`open_count`) while its memory file is, as a mapping keeps an
// inode on Linux: its number is not given to another file.
//
// The simulated file stays the one the simulator writes, syncs and
// crashes. What was stored into a shared mapping reaches it (`syncOut`)
// before a read, a write, a truncation or a sync of the file by system
// call, at `msync` of a range that maps it, and before a crash that only
// ends the process (`beforeCrash`: the page cache survives it). A power
// loss loses what no sync wrote, as a power loss loses dirty pages.
// Bytes written by system call reach the mappings (`syncIn`, wherever the
// write landed, an appending one at the end), and so does a change of
// length; bytes stored past the end of the file read as zeros once the
// file grows over them, as on Linux.
//
// Divergences: the test's own reads and writes through `env.dir` and
// `env.io` of a mapped file are not carried over either way (a write
// there is undone by the next carrying over: write a mapped file by
// system call); Linux writes dirty pages back on its own, and here only
// those calls do, so a power loss keeps no stored byte that no call
// carried over and synced; what is carried over is written to the model
// directly, with no trace event and no fault injected (the `fsync` after
// it is faulted as usual, and a write that fails there, the disk full,
// fails that `fsync` or `msync`); `munmap` carries nothing over (the
// memory file keeps the bytes, and the next of those calls carries
// them); a mapped file is kept until the run ends or its node crashes,
// though Linux lets it go at the last `munmap`; mappings the code never
// unmapped stay in the process when its run ends. At most
// `backings_max` mapped files at once and `mappings_max` mappings
// remembered for `msync`. `mremap`, `madvise` and `mprotect` of a mapping
// are the kernel's, on the memory file.

const page = vfs_mod.page_bytes;
const prot_write = 0x2;
const map_type_mask = 0x3;
const map_shared = 0x1;
const map_shared_validate = 0x3;

/// A simulated file that is mapped, and the memory file that holds it.
const Backing = struct {
    used: bool = false,
    node: u16 = 0,
    inode: vfs_mod.InodeId = 0,
    memfd: u64 = 0,
    /// The memory file's length.
    size: u64 = 0,
    /// The simulated file's length when the memory file last took it.
    len: u64 = 0,
    /// The place its `msync` is (`Handle.omit`).
    omit: u16 = std.math.maxInt(u16),
};
pub const backings_max = 16;
threadlocal var backings: [backings_max]Backing = @splat(.{});

/// A shared mapping the code made, for `msync` to find its file by.
const Mapping = struct { used: bool = false, backing: u8 = 0, addr: u64 = 0, len: u64 = 0 };
pub const mappings_max = 64;
threadlocal var mappings: [mappings_max]Mapping = @splat(.{});

pub fn real(number: u64, a: u64, b: u64, c: u64, d: u64, e: u64, f: u64) u64 {
    return syscalls.rawUntrapped(number, a, b, c, d, e, f);
}

pub fn failed(rc: u64) bool {
    return @as(i64, @bitCast(rc)) < 0;
}

/// The memory files of a node (null: of all), closed. The mappings of a
/// process that is gone, or of a run that is over, are left: the code
/// that made them has ended, and an address it may have unmapped and
/// the allocator reused is not the harness's to unmap.
fn dropBackings(node: ?u16) void {
    for (&backings, 0..) |*b, i| {
        if (!b.used or (node != null and b.node != node.?)) continue;
        _ = real(3, b.memfd, 0, 0, 0, 0, 0);
        b.* = .{};
        for (&mappings) |*m| {
            if (m.used and m.backing == i) m.* = .{};
        }
    }
}

/// The node's file system a backing's file is on.
fn vfsOf(s: *Sim, b: *const Backing) *vfs_mod.Vfs {
    return &s.nodes[b.node].vfs;
}

fn backingOf(node: u16, inode: vfs_mod.InodeId) ?*Backing {
    for (&backings) |*b| if (b.used and b.node == node and b.inode == inode) return b;
    return null;
}

/// The backing of the file a descriptor is open on, if it is mapped.
fn backingFor(s: *Sim, fd: i32) ?*Backing {
    const h = handleOf(s, fd) orelse return null;
    return backingOf(s.currentNode(), h.inode);
}

fn wholePages(n: u64) u64 {
    return std.mem.alignForward(u64, n, page);
}

/// What was stored into the mappings, written to the simulated file: the
/// pages that differ, up to the file's length (a store past it is lost,
/// as on Linux). The error of a write that failed (the disk full), for
/// `fsync` and `msync` to report.
fn syncOut(s: *Sim, b: *Backing) ?E {
    const v = vfsOf(s, b);
    const len = v.inodes[b.inode].cur_len_bytes;
    var mem: [page]u8 = undefined;
    var file: [page]u8 = undefined;
    var off: u64 = 0;
    while (off < len and off < b.size) : (off += page) {
        const n: usize = @intCast(@min(page, len - off, b.size - off));
        if (failed(real(17, b.memfd, @intFromPtr(&mem), n, off, 0, 0))) return .IO;
        _ = v.read(b.inode, off, file[0..n]);
        if (std.mem.eql(u8, mem[0..n], file[0..n])) continue;
        const wrote = v.write(b.inode, off, mem[0..n]) catch |err| return errnoOf(err);
        if (wrote < n) return .NOSPC;
    }
    return null;
}

/// The memory file made as long as the simulated file, to whole pages,
/// with zeros past its end: past the old end too, where a store past the
/// end may have left bytes that the file, grown over them, reads as zeros.
fn resize(s: *Sim, b: *Backing) void {
    const v = vfsOf(s, b);
    const len = v.inodes[b.inode].cur_len_bytes;
    const zeros: [page]u8 = @splat(0);
    if (len > b.len and b.len < b.size) {
        _ = real(18, b.memfd, @intFromPtr(&zeros), @min(b.size, len) - b.len, b.len, 0, 0);
    }
    const size = wholePages(len);
    if (size != b.size) {
        _ = real(77, b.memfd, size, 0, 0, 0, 0); // ftruncate
        b.size = size;
    }
    if (len < size) _ = real(18, b.memfd, @intFromPtr(&zeros), size - len, len, 0, 0);
    b.len = len;
}

/// Bytes `off`..`off + n` of the simulated file, copied into the memory
/// file, after its length is brought up to date.
fn syncIn(s: *Sim, b: *Backing, off: u64, n: u64) void {
    resize(s, b);
    const v = vfsOf(s, b);
    var buf: [page]u8 = undefined;
    var at = off;
    const end = @min(off +| n, v.inodes[b.inode].cur_len_bytes);
    while (at < end) {
        const k: usize = @intCast(@min(page, end - at));
        const got = v.read(b.inode, at, buf[0..k]);
        if (got == 0) break;
        _ = real(18, b.memfd, @intFromPtr(&buf), got, at, 0, 0); // pwrite64
        at += got;
    }
}

/// After a write of `n` bytes through descriptor `fd` (at `offset`, or at
/// its position): the mappings see them where they landed. The backing
/// is looked up now, after the write, which may have let another task
/// map the file meanwhile.
fn afterWrite(s: *Sim, fd: i32, offset: ?u64, n: u64) void {
    const h = handleOf(s, fd) orelse return;
    const b = backingOf(s.currentNode(), h.inode) orelse return;
    // An appending descriptor writes at the end whatever the offset, and
    // a streaming write leaves the position just past what it wrote.
    const end: u64 = if (h.append) vfsOf(s, b).inodes[b.inode].cur_len_bytes else if (offset) |at| at + n else h.pos;
    syncIn(s, b, end -| n, n);
}

/// After a truncation: every mapped file of the node takes its length
/// again (the truncated one among them).
fn resizeNode(s: *Sim) void {
    const node = s.currentNode();
    for (&backings) |*b| if (b.used and b.node == node) resize(s, b);
}

/// A crash is coming. One that only ends the process (`process_crash`)
/// leaves the page cache, and what was stored into a shared mapping with
/// it: it reaches the file first. A power loss loses it. Either way the
/// mappings' hold on their files goes with the process, before the crash
/// closes the file system's handles.
pub fn beforeCrash(s: *Sim, node: ?u16, mode: Sim.CrashMode) void {
    // What is still mapped then is an earlier run's, of another simulator.
    if (!s.config.emulate_syscalls) return;
    for (&backings) |*b| {
        if (!b.used or (node != null and b.node != node.?)) continue;
        if (mode == .process_crash) _ = syncOut(s, b);
        vfsOf(s, b).inodes[b.inode].open_count -= 1;
    }
    dropBackings(node);
}

/// `mmap` of a simulated file.
fn mapFile(s: *Sim, a: *const [6]u64) ?u64 {
    const fd = resolve(s, fdOf(a[4]));
    if (sysfd.ringOf(s, fd)) |index| return sysuring.map(index, a);
    if (!simulated(fd) or fd == random_fd) return null;
    if (fd == root_fd) return fail(.NODEV);
    const h = handleOf(s, fd) orelse return fail(.BADF);
    if (h.path_only) return fail(.BADF);
    if (s.vfs.inodes[h.inode].kind != .file) return fail(.NODEV);
    const prot = a[2];
    const flags = a[3];
    const shared = flags & map_type_mask == map_shared or flags & map_type_mask == map_shared_validate;
    // As Linux: the file must be open for reading, and for writing too if
    // a shared mapping may be written, and not for appending then.
    if (!h.readable) return fail(.ACCES);
    if (shared and prot & prot_write != 0 and (!h.writable or h.append)) return fail(.ACCES);
    const node = s.currentNode();
    var made = false;
    const b = backingOf(node, h.inode) orelse blk: {
        const slot = for (&backings) |*b| {
            if (!b.used) break b;
        } else {
            s.limitHit(.sys_mapped_files, node);
            return null;
        };
        const memfd = real(319, @intFromPtr("tardis-map"), 1, 0, 0, 0, 0); // memfd_create, MFD_CLOEXEC
        if (failed(memfd)) return memfd;
        slot.* = .{ .used = true, .node = node, .inode = h.inode, .memfd = memfd, .omit = h.omit };
        syncIn(s, slot, 0, s.vfs.inodes[h.inode].cur_len_bytes);
        made = true;
        break :blk slot;
    };
    const rc = real(9, a[0], a[1], prot, flags, b.memfd, a[5]);
    if (failed(rc)) {
        if (made) {
            _ = real(3, b.memfd, 0, 0, 0, 0, 0);
            b.* = .{};
        }
        return rc;
    }
    // The file is kept while it is mapped.
    if (made) s.vfs.inodes[h.inode].open_count += 1;
    const index: u8 = @intCast((@intFromPtr(b) - @intFromPtr(&backings)) / @sizeOf(Backing));
    // A new mapping replaces what an old one at its addresses was.
    for (&mappings) |*m| {
        if (m.used and m.addr < rc + a[1] and rc < m.addr + m.len) m.* = .{};
    }
    if (shared) for (&mappings) |*m| {
        if (m.used) continue;
        m.* = .{ .used = true, .backing = index, .addr = rc, .len = a[1] };
        break;
    } else s.limitHit(.sys_mappings, node);
    return rc;
}

/// `msync`: the kernel checks the range; what was stored into the files
/// mapped shared in it then reaches them, and `MS_SYNC` makes it durable.
fn msync(s: *Sim, addr: u64, len: u64, flags: u32) u64 {
    const rc = real(26, addr, len, flags, 0, 0, 0);
    if (failed(rc)) return rc;
    var done: [backings_max]bool = @splat(false);
    for (mappings) |m| {
        if (!m.used or done[m.backing] or !(m.addr < addr + len and addr < m.addr + m.len)) continue;
        done[m.backing] = true;
        const b = &backings[m.backing];
        if (syncOut(s, b)) |e| return fail(e);
        if (flags & 4 != 0 and !s.omitsMark(.sync, b.omit)) vfsOf(s, b).dataSync(b.inode); // MS_SYNC
    }
    return 0;
}

/// `F_GETFD`, `F_SETFD`, `F_GETFL`, `F_SETFL` (the append flag), and the
/// record locks, every one of which is granted: POSIX record locks belong
/// to the process, so within one process they never conflict.
fn fcntl(s: *Sim, fd: i32, raw: i32, cmd: u32, arg: u64) ?u64 {
    // F_DUPFD, F_DUPFD_CLOEXEC; of the root descriptor, a stray, as `dup`.
    if (cmd == 0 or cmd == 1030) return duplicate(s, fd);
    // A record lock of the root directory, open for reading only: a
    // reading lock is granted (nothing else can lock the root here), one
    // for writing is `EBADF`; nothing is in the way of a test.
    if (fd == root_fd) switch (cmd) {
        5, 6, 7, 36, 37, 38 => {
            if (arg == 0) return fail(.FAULT);
            const fl: *align(1) Flock = @ptrFromInt(arg);
            if (fl.type != f_rdlck and fl.type != f_wrlck and fl.type != f_unlck) return fail(.INVAL);
            if (cmd == 5 or cmd == 36) {
                if (fl.type == f_unlck) return fail(.INVAL);
                fl.type = f_unlck;
                return 0;
            }
            return if (fl.type == f_wrlck) fail(.BADF) else 0;
        },
        else => {},
    };
    const h = handleOf(s, fd) orelse return fail(.BADF);
    switch (cmd) {
        1 => return 1, // F_GETFD: close-on-exec, which no simulated descriptor outlives
        2 => return 0, // F_SETFD
        3 => { // F_GETFL
            var flags: u64 = if (h.readable and h.writable) 2 else if (h.writable) 1 else 0;
            if (h.append) flags |= o_append;
            if (h.direct) flags |= o_direct;
            switch (h.sync_writes) {
                .none => {},
                .data => flags |= o_dsync,
                .all => flags |= o_sync,
            }
            if (h.path_only) return o_path; // Linux shows nothing else
            return flags | 0o100000; // O_LARGEFILE
        },
        4 => { // F_SETFL: `O_APPEND` and `O_DIRECT`; `O_SYNC` stays as opened
            if (h.path_only) return fail(.BADF);
            h.append = arg & o_append != 0;
            h.direct = arg & o_direct != 0;
            return 0;
        },
        36, 37, 38 => return ofdLock(s, fd, raw, cmd, arg, false), // F_OFD_GETLK, F_OFD_SETLK, F_OFD_SETLKW
        // F_GETLK, F_SETLK, F_SETLKW: the process's own, as the OFD calls.
        5 => return ofdLock(s, fd, raw, 36, arg, true),
        6 => return ofdLock(s, fd, raw, 37, arg, true),
        7 => return ofdLock(s, fd, raw, 38, arg, true),
        else => return fail(.INVAL),
    }
}

// --- open-file-description locks --------------------------------------------------

/// `struct flock`.
const Flock = extern struct {
    type: i16,
    whence: i16,
    start: i64,
    len: i64,
    pid: i32,
};

const f_rdlck = 0;
const f_wrlck = 1;
const f_unlck = 2;

/// Locked ranges, over all nodes.
pub const ofd_max = 128;
/// To the end of the file, however long it gets.
const to_end = std.math.maxInt(u64);

/// A range one open file description holds locked.
const Range = struct {
    used: bool = false,
    node: u16 = 0,
    /// The handle: its open file description. A `dup` shares it.
    value: u32 = 0,
    inode: vfs_mod.InodeId = 0,
    start: u64 = 0,
    /// Exclusive; `to_end` for a lock with no end.
    end: u64 = 0,
    write: bool = false,
    /// A `flock` lock, of the whole file: Linux keeps those apart from
    /// the byte-range locks, and neither kind is in the other's way.
    flock: bool = false,

    /// Its open file is still open (closing the last descriptor, or a
    /// crash, frees it: `dropLocks`, `dropNode`).
    fn live(r: Range) bool {
        return r.used;
    }

    fn overlaps(r: Range, start: u64, end: u64) bool {
        return r.start < end and start < r.end;
    }
};

threadlocal var ranges: [ofd_max]Range = @splat(.{});

/// A task in `F_OFD_SETLKW`: the open file it locks through. A handle
/// value is reused by the next open once its file is closed, so the
/// close is noted here, where the waiter finds it.
/// The number it waits through, too: a POSIX lock's wait ends with
/// `EBADF` when that number is closed, whatever keeps the file open.
const Waiter = struct { used: bool = false, node: u16 = 0, proc: u8 = 0, value: u32 = 0, closed: bool = false, number: i32 = 0, number_closed: bool = false };
pub const waiters_max = 64;
threadlocal var waiters: [waiters_max]Waiter = @splat(.{});

/// A handle a call opened for itself (`truncate`, `fsync` of the root, an
/// `O_TRUNC` open before its number is given), held across a file
/// operation where the calling task may be dropped (`Sim.killProcess`, a
/// crash of its process): the process's exit closes it (`reapProcess`).
const Temp = struct { used: bool = false, node: u16 = 0, proc: u8 = 0, file: std.Io.File = undefined };
threadlocal var temps: [16]Temp = @splat(.{});

/// Holds `file` for the running task's process until `releaseTemp`. Null
/// in a node's own process, which only a node crash ends, and that takes
/// the handle with the file system; or with every slot taken (a slot per
/// task in such a call is far more than one process runs).
fn holdTemp(s: *Sim, file: std.Io.File) ?*Temp {
    const proc = s.currentProc();
    if (proc == 0) return null;
    for (&temps) |*t| if (!t.used) {
        t.* = .{ .used = true, .node = s.currentNode(), .proc = proc, .file = file };
        return t;
    };
    return null;
}

fn releaseTemp(t: ?*Temp) void {
    if (t) |held| held.* = .{};
}

/// Frees the POSIX locks process `owner` (`posixOwner`) of the node held
/// on `inode`; true if there were any.
fn dropPosixLocks(node: u16, owner: u32, inode: vfs_mod.InodeId) bool {
    var any = false;
    for (&ranges) |*r| {
        if (r.live() and r.node == node and r.value == owner and r.inode == inode and !r.flock) {
            r.* = .{};
            any = true;
        }
    }
    return any;
}

/// Frees the ranges an open file held; true if there were any.
fn dropLocks(node: u16, value: u32) bool {
    var any = false;
    for (&ranges) |*r| {
        if (r.live() and r.node == node and r.value == value) {
            r.* = .{};
            any = true;
        }
    }
    return any;
}

/// The first range another open file holds on `inode` that a lock of this
/// kind over `start`..`end` would conflict with: a `flock` lock only
/// with another, a byte-range lock only with another.
fn conflict(node: u16, value: u32, inode: vfs_mod.InodeId, start: u64, end: u64, exclusive: bool, whole_file: bool) ?*const Range {
    for (&ranges) |*r| {
        if (!r.live() or r.node != node or r.inode != inode or r.value == value or r.flock != whole_file) continue;
        if (!(exclusive or r.write)) continue;
        if (r.overlaps(start, end)) return r;
    }
    return null;
}

/// Whether a lock of this kind on `inode` has to wait: for how long at the
/// most, where only a program outside the test is in the way
/// (`Env.lockedByAnother`: it has the file by `flock` and by `fcntl`).
const Way = struct { until_ns: ?u64 = null };

fn inTheWay(s: *Sim, node: u16, value: u32, inode: vfs_mod.InodeId, start: u64, end: u64, exclusive: bool, whole_file: bool) ?Way {
    if (s.outerLockUntil(inode, exclusive)) |until| return .{ .until_ns = if (until == std.math.maxInt(u64)) null else until };
    return if (conflict(node, value, inode, start, end, exclusive, whole_file) != null) .{} else null;
}

/// Whether a task of the test has a lock on `inode` that one of this kind
/// would have to wait for.
pub fn anyLock(node: u16, inode: vfs_mod.InodeId, exclusive: bool) bool {
    for (&ranges) |*r| if (r.live() and r.node == node and r.inode == inode and (exclusive or r.write)) return true;
    return false;
}

/// What `F_GETLK` says of a lock outside the test: no process of it.
const outer_pid: i32 = 0x0F_FFFF;

/// The owner of a process's POSIX record locks in `ranges`: 0 for the
/// node's own process, and from `posix_owner_base` for the others
/// (`Sim.spawnProcess`). No handle's value is 0, or reaches `fd_bit`.
fn posixOwner(proc: u8) u32 {
    return if (proc == 0) 0 else posix_owner_base + proc;
}
const posix_owner_base: u32 = 0x7F00_0000;

/// The process whose POSIX lock `value` is, if it is one.
fn posixProc(value: u32) ?u8 {
    if (value == 0) return 0;
    if (value > posix_owner_base and value - posix_owner_base < Sim.procs_per_node) return @intCast(value - posix_owner_base);
    return null;
}

/// The pid of process `proc` of `node`: the test process's own for a
/// node's own process (as `getpid` there says), what its parent has for a
/// program `std.process.spawn` started, and from `pid_base` for the others.
pub fn pidOf(node: u16, proc: u8) i32 {
    if (proc >= Sim.procs_started_max) return Sim.active().programPid(proc);
    if (!syscalls.supported) return pid_base + @as(i32, node) * Sim.procs_started_max + proc;
    if (proc == 0) return @intCast(@as(u32, @truncate(syscalls.raw6(39, 0, 0, 0, 0, 0, 0))));
    return pid_base + @as(i32, node) * Sim.procs_started_max + proc;
}
pub const pid_base: i32 = 0x2000_0000;

/// `F_OFD_GETLK`, `F_OFD_SETLK`, `F_OFD_SETLKW`, and with `posix` the
/// process's `F_GETLK`, `F_SETLK`, `F_SETLKW` (by the OFD numbers).
fn ofdLock(s: *Sim, fd: i32, raw_number: i32, cmd: u32, arg: u64, posix: bool) u64 {
    if (arg == 0) return fail(.FAULT);
    const fl: *align(1) Flock = @ptrFromInt(arg);
    // Linux insists on 0 for an open file's lock, which has no process.
    if (!posix and fl.pid != 0) return fail(.INVAL);
    if (fl.type != f_rdlck and fl.type != f_wrlck and fl.type != f_unlck) return fail(.INVAL);
    if (cmd == 36 and fl.type == f_unlck) return fail(.INVAL);
    const h = handleOf(s, fd) orelse return fail(.BADF);
    const node = s.currentNode();
    const value = if (posix) posixOwner(s.currentProc()) else valueOf(fd);
    const inode = h.inode;
    // The range, from where `l_whence` says.
    const base: i64 = switch (fl.whence) {
        0 => 0, // SEEK_SET
        1 => @intCast(h.pos), // SEEK_CUR
        2 => @intCast(s.vfs.inodes[inode].cur_len_bytes), // SEEK_END
        else => return fail(.INVAL),
    };
    // As Linux's `flock_to_posix_lock`: a range that starts before the
    // file is `EINVAL`, and one whose last byte is past the largest offset
    // `EOVERFLOW`.
    const first = std.math.add(i64, base, fl.start) catch return fail(.OVERFLOW);
    if (first < 0) return fail(.INVAL);
    var lo: u64 = @intCast(first);
    var end: u64 = to_end;
    if (fl.len > 0) {
        const last = std.math.add(i64, first, fl.len - 1) catch return fail(.OVERFLOW);
        end = @as(u64, @intCast(last)) + 1;
    } else if (fl.len < 0) {
        const from = first + fl.len; // no overflow: `first` is not negative
        if (from < 0) return fail(.INVAL);
        lo = @intCast(from);
        end = @intCast(first);
    }
    if (cmd == 36) { // F_OFD_GETLK: what would be in the way, if anything
        const r = conflict(node, value, inode, lo, end, fl.type == f_wrlck, false) orelse {
            if (s.outerLockUntil(inode, fl.type == f_wrlck) != null) {
                fl.* = .{ .type = if (s.outerLockUntil(inode, false) != null) f_wrlck else f_rdlck, .whence = 0, .start = 0, .len = 0, .pid = outer_pid };
                return 0;
            }
            fl.type = f_unlck;
            return 0;
        };
        fl.type = if (r.write) f_wrlck else f_rdlck;
        fl.whence = 0;
        fl.start = @intCast(r.start);
        fl.len = if (r.end == to_end) 0 else @intCast(r.end - r.start);
        // An open file's lock has no process (-1); a POSIX one is the
        // process's.
        fl.pid = if (posixProc(r.value)) |p| pidOf(r.node, p) else -1;
        return 0;
    }
    const exclusive = fl.type == f_wrlck;
    if (fl.type == f_rdlck and !h.readable) return fail(.BADF);
    if (exclusive and !h.writable) return fail(.BADF);
    if (fl.type != f_unlck and s.omits(.file_lock, h)) return 0;
    if (fl.type != f_unlck and inTheWay(s, node, value, inode, lo, end, exclusive, false) != null) {
        if (cmd == 37) return fail(.AGAIN);
        const w = for (&waiters) |*w| {
            if (!w.used) break w;
        } else {
            s.limitHit(.sys_lock_waiters, node);
            return fail(.NOLCK);
        };
        w.* = .{ .used = true, .node = node, .proc = s.currentProc(), .value = valueOf(fd), .number = raw_number };
        defer w.* = .{};
        while (inTheWay(s, node, value, inode, lo, end, exclusive, false)) |way| {
            s.waitNetwork(way.until_ns) catch return fail(.INTR);
            // Its file was closed by another task meanwhile: Linux's call
            // holds the file it began with, takes the lock on it, and the
            // lock goes with that file at once. Nothing is held.
            if (!posix and w.closed) return 0;
        }
        // A POSIX lock whose number was closed meanwhile: Linux waits until
        // it would be granted, then finds the number gone, gives up the
        // process's locks on the file and says `EBADF` (`fcntl_setlk`).
        if (posix and w.number_closed) {
            _ = dropPosixLocks(node, value, inode);
            s.wakeNetwork();
            return fail(.BADF);
        }
    }
    if (setRange(node, value, inode, lo, end, fl.type)) |e| {
        s.limitHit(.sys_lock_ranges, node);
        return fail(e);
    }
    s.wakeNetwork();
    return 0;
}

/// This open file's locks over `start`..`end` become `kind` (`f_unlck`
/// removes them), splitting a range it held around them, and joining
/// the new one with a range of the same kind it touches, as Linux does.
/// Nothing changes when there is no room for the result (`ENOLCK`).
fn setRange(node: u16, value: u32, inode: vfs_mod.InodeId, start: u64, end: u64, kind: i16) ?E {
    var need: usize = if (kind == f_unlck) 0 else 1;
    var free: usize = 0;
    for (ranges) |r| {
        if (!r.live()) {
            free += 1;
            continue;
        }
        if (r.node != node or r.value != value or r.inode != inode or r.flock) continue;
        // One that goes past both ends is left in two pieces; one inside
        // the range is freed.
        if (r.start < start and r.end > end) need += 1;
        if (r.start >= start and r.end <= end) free += 1;
    }
    if (need > free) return .NOLCK;
    var tail: ?Range = null;
    for (&ranges) |*r| {
        if (!r.live() or r.node != node or r.value != value or r.inode != inode or r.flock or !r.overlaps(start, end)) continue;
        if (r.start < start and r.end > end) {
            tail = r.*;
            tail.?.start = end;
            r.end = start;
        } else if (r.start < start) {
            r.end = start;
        } else if (r.end > end) {
            r.start = end;
        } else {
            r.* = .{};
        }
    }
    if (tail) |t| put(t);
    if (kind == f_unlck) return null;
    // Neighbours of the same kind, which now end where it starts or start
    // where it ends, become part of it.
    var lo = start;
    var hi = end;
    for (&ranges) |*r| {
        if (!r.live() or r.node != node or r.value != value or r.inode != inode or r.flock or r.write != (kind == f_wrlck)) continue;
        if (r.end == start) {
            lo = r.start;
            r.* = .{};
        } else if (r.start == end) {
            hi = r.end;
            r.* = .{};
        }
    }
    put(.{ .used = true, .node = node, .value = value, .inode = inode, .start = lo, .end = hi, .write = kind == f_wrlck });
    return null;
}

const lock_sh = 1;
const lock_ex = 2;
const lock_nb = 4;
const lock_un = 8;
const lock_mand = 32;

/// What Linux's `flock` decides before it looks at the descriptor: a
/// result, or null to go on.
fn flockOp(operation: u64) ?u64 {
    const op: u32 = @truncate(operation);
    // `LOCK_MAND` is ignored (it once meant mandatory locking).
    if (op & lock_mand != 0) return 0;
    const kind = op & ~@as(u32, lock_nb);
    if (kind != lock_sh and kind != lock_ex and kind != lock_un) return fail(.INVAL);
    return null;
}

/// `flock`: a lock of the whole file, shared or exclusive, held by the
/// open file, as Linux's. A change between shared and exclusive gives up
/// the lock held first, then takes the other, as Linux's does (so a
/// change that would wait, asked not to, leaves nothing held).
fn flock(s: *Sim, fd: i32, operation: u64) u64 {
    if (flockOp(operation)) |rc| return rc;
    const op: u32 = @truncate(operation);
    const kind = op & ~@as(u32, lock_nb);
    const node = s.currentNode();
    const value = valueOf(fd);
    const inode = if (fd == root_fd) vfs_mod.root_inode else (handleOf(s, fd) orelse return fail(.BADF)).inode;
    const exclusive = kind == lock_ex;
    if (kind != lock_un and fd != root_fd and s.omits(.file_lock, handleOf(s, fd).?)) return 0;
    // Set when the call has waited: the waiter it is.
    var waiter: ?*Waiter = null;
    defer if (waiter) |w| {
        w.* = .{};
    };
    // As Linux's, whose every try looks again at what the open file
    // holds: another task may have locked through it while this one
    // waited.
    while (true) {
        // What this open file holds now: one lock at most.
        for (&ranges) |*r| {
            if (!r.live() or !r.flock or r.node != node or r.value != value) continue;
            if (kind != lock_un and r.write == exclusive) return 0;
            r.* = .{};
            s.wakeNetwork();
            break;
        }
        if (kind == lock_un) return 0;
        const way = inTheWay(s, node, value, inode, 0, to_end, exclusive, true) orelse break;
        if (op & lock_nb != 0) return fail(.AGAIN);
        const w = waiter orelse for (&waiters) |*w| {
            if (w.used) continue;
            w.* = .{ .used = true, .node = node, .proc = s.currentProc(), .value = value };
            waiter = w;
            break w;
        } else {
            s.limitHit(.sys_lock_waiters, node);
            return fail(.NOLCK);
        };
        // Closed by another task meanwhile: Linux's call holds the file
        // it began with, waits on, takes the lock once it is free, and
        // the lock goes with the file as the call ends. Nothing is held.
        if (w.closed) {
            while (inTheWay(s, node, value, inode, 0, to_end, exclusive, true)) |still| {
                s.waitNetwork(still.until_ns) catch return fail(.INTR);
            }
            return 0;
        }
        s.waitNetwork(way.until_ns) catch return fail(.INTR);
    }
    for (&ranges) |*r| if (!r.live()) {
        r.* = .{ .used = true, .node = node, .value = value, .inode = inode, .start = 0, .end = to_end, .write = exclusive, .flock = true };
        return 0;
    };
    s.limitHit(.sys_lock_ranges, node);
    return fail(.NOLCK);
}

fn put(r: Range) void {
    for (&ranges) |*slot| if (!slot.live()) {
        slot.* = r;
        return;
    };
    unreachable; // counted by `setRange`
}

// --- names -------------------------------------------------------------------

/// `link` and `linkat`: a second name for a file, through the simulator's
/// hard link, which a crash treats as it treats any change of names.
/// `AT_SYMLINK_FOLLOW` links what a symbolic link points to;
/// `AT_EMPTY_PATH` links the file a descriptor is open on.
fn link(s: *Sim, old_fd: i32, old_ptr: u64, new_fd: i32, new_ptr: u64, flags: u32) ?u64 {
    const at_symlink_follow = 0x400;
    if (flags & ~@as(u32, at_symlink_follow | at_empty_path) != 0) return fail(.INVAL);
    const old = cstr(old_ptr) orelse return fail(.FAULT);
    const new = cstr(new_ptr) orelse return fail(.FAULT);
    const new_dir = switch (dirOf(s, new_fd, new)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    const io = s.io();
    if (old.len == 0) {
        if (flags & at_empty_path == 0) return fail(.NOENT);
        if (old_fd == at_fdcwd or old_fd == root_fd) return fail(.PERM); // a directory
        if (!simulated(old_fd) or old_fd == random_fd) return null;
        const h = handleOf(s, old_fd) orelse return fail(.BADF);
        if (s.vfs.inodes[h.inode].kind == .dir) return fail(.PERM);
        // A file with no name left stays without one (Linux: unless it
        // was made with `O_TMPFILE`, which is not emulated).
        if (s.vfs.inodes[h.inode].cur_links == 0) return fail(.NOENT);
        fileOf(old_fd).hardLink(io, new_dir, new, .{}) catch |err| return fail(errnoOf(err));
        return 0;
    }
    const old_dir = switch (dirOf(s, old_fd, old)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    old_dir.hardLink(old, new_dir, new, io, .{ .follow_symlinks = flags & at_symlink_follow != 0 }) catch |err| return fail(errnoOf(err));
    return 0;
}

// --- a Unix-domain socket's file ----------------------------------------------

pub const PathFile = union(enum) { inode: vfs_mod.InodeId, err: E, foreign };

/// `bind` of a Unix-domain socket to a path: makes its file there, which
/// must not exist (`EADDRINUSE`), and gives the file's inode.
pub fn makeSocketFile(s: *Sim, path: []const u8) PathFile {
    // A socket's file is not a file operation of the program's (revision 177).
    const quiet = s.rulesQuiet();
    quiet.* += 1;
    defer quiet.* -= 1;
    const dir = switch (dirOf(s, at_fdcwd, path)) {
        .dir => |d| d,
        .closed => return .{ .err = .BADF },
        .foreign => return .foreign,
    };
    const f = dir.createFile(s.io(), path, .{ .exclusive = true }) catch |err| return .{ .err = switch (errnoOf(err)) {
        .EXIST => .ADDRINUSE,
        else => |e| e,
    } };
    defer f.close(s.io());
    const h = s.vfs.handle(@bitCast(@as(i32, f.handle))) catch return .{ .err = .NOENT };
    return .{ .inode = h.inode };
}

/// `connect` of a Unix-domain socket to a path: the inode of what is
/// there.
pub fn socketFileInode(s: *Sim, path: []const u8) PathFile {
    const quiet = s.rulesQuiet();
    quiet.* += 1;
    defer quiet.* -= 1;
    const dir = switch (dirOf(s, at_fdcwd, path)) {
        .dir => |d| d,
        .closed => return .{ .err = .BADF },
        .foreign => return .foreign,
    };
    const f = dir.openFile(s.io(), path, .{ .allow_directory = true }) catch |err| return .{ .err = errnoOf(err) };
    defer f.close(s.io());
    const h = s.vfs.handle(@bitCast(@as(i32, f.handle))) catch return .{ .err = .NOENT };
    return .{ .inode = h.inode };
}

fn rename(s: *Sim, old_fd: i32, old_ptr: u64, new_fd: i32, new_ptr: u64, flags: u32) ?u64 {
    const old = cstr(old_ptr) orelse return fail(.FAULT);
    const new = cstr(new_ptr) orelse return fail(.FAULT);
    const old_dir = switch (dirOf(s, old_fd, old)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    const new_dir = switch (dirOf(s, new_fd, new)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    const io = s.io();
    switch (flags) {
        0 => old_dir.rename(old, new_dir, new, io) catch |err| return fail(errnoOf(err)),
        1 => old_dir.renamePreserve(old, new_dir, new, io) catch |err| return fail(errnoOf(err)), // RENAME_NOREPLACE
        else => return fail(.INVAL),
    }
    // What the new name named is gone: a socket's file, perhaps.
    sysfd.socketFilesGone(s);
    return 0;
}

fn unlink(s: *Sim, dirfd: i32, path_ptr: u64, flags: u32) ?u64 {
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    if (flags & ~@as(u32, at_removedir) != 0) return fail(.INVAL);
    if (flags & at_removedir != 0) {
        dir.deleteDir(s.io(), path) catch |err| return fail(errnoOf(err));
    } else {
        dir.deleteFile(s.io(), path) catch |err| return fail(errnoOf(err));
        sysfd.socketFilesGone(s);
    }
    return 0;
}

fn mkdir(s: *Sim, dirfd: i32, path_ptr: u64, mode: u32) ?u64 {
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    dir.createDir(s.io(), path, .fromMode(mode & 0o7777)) catch |err| return fail(errnoOf(err));
    return 0;
}

/// `access` and its relatives: whether the path names something and, with
/// permissions modelled, whether the caller may use it so.
fn access(s: *Sim, dirfd: i32, path_ptr: u64, mode: u32) ?u64 {
    if (s.modelsPermissions() and mode & ~@as(u32, 7) != 0) return fail(.INVAL);
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    // Through a stat: `std.Io`'s `access` has no "not a directory", and
    // the kernel's has (found by the differential test).
    const st = dir.statFile(s.io(), path, .{}) catch |err| return fail(errnoOf(err));
    if (s.modelsPermissions()) s.vfs.need(inodeOf(&st), @bitCast(@as(u3, @truncate(mode)))) catch |err| return fail(errnoOf(err));
    return 0;
}

/// The inode of the simulated filesystem a stat is of.
fn inodeOf(st: *const Io.File.Stat) vfs_mod.InodeId {
    return @intCast(st.inode - 1);
}

/// What `chmod` or `chown` makes of a file; -1 leaves a number as it is.
const Change = union(enum) {
    mode: u32,
    owner: [2]u32,

    fn id(v: u32) ?u32 {
        return if (v == std.math.maxInt(u32)) null else v;
    }
};

/// `chmod`, `chown` and their relatives by path. Without
/// `Options.permissions` they change nothing, and only say whether the
/// path names something.
fn changePath(s: *Sim, dirfd: i32, path_ptr: u64, flags: u32, change: Change) ?u64 {
    if (!s.modelsPermissions()) {
        // Only `chmod` was answered before permissions were modelled; the
        // others are as they were, not the simulation's.
        if (change != .mode or flags != 0 or dirfd != at_fdcwd) return null;
        const rc = access(s, dirfd, path_ptr, 0);
        if (rc == 0 and s.vfs.notify != null) switch (inodeAt(s, path_ptr, true, false)) {
            .inode => |ino| s.notifyAttributes(ino, s.vfs.last_entry),
            else => {},
        };
        return rc;
    }
    if (flags & ~@as(u32, at_symlink_nofollow) != 0) return null;
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    // Through a stat first, which says "not a directory" where `std.Io`'s
    // calls cannot; it finds what the change would.
    _ = dir.statFile(s.io(), path, .{ .follow_symlinks = flags == 0 }) catch |err| return fail(errnoOf(err));
    switch (change) {
        .mode => |m| dir.setFilePermissions(s.io(), path, .fromMode(m & 0o7777), .{ .follow_symlinks = flags == 0 }) catch |err| return fail(errnoOf(err)),
        .owner => |o| dir.setFileOwner(s.io(), path, Change.id(o[0]), Change.id(o[1]), .{ .follow_symlinks = flags == 0 }) catch |err| return fail(errnoOf(err)),
    }
    return 0;
}

/// `fchmod` and `fchown`.
fn changeOpen(s: *Sim, fd: i32, change: Change) u64 {
    if (!s.modelsPermissions()) {
        if (fd == root_fd) {
            s.notifyAttributes(vfs_mod.root_inode, vfs_mod.no_entry);
            return 0;
        }
        if (handleOf(s, fd) == null) return fail(.BADF);
        s.notifyHandle(valueOf(fd), sysnotify.in_attrib, false);
        return 0;
    }
    const io = s.io();
    if (fd == root_fd) {
        const d = Sim.rootDir();
        switch (change) {
            .mode => |m| d.setPermissions(io, .fromMode(m & 0o7777)) catch |err| return fail(errnoOf(err)),
            .owner => |o| d.setOwner(io, Change.id(o[0]), Change.id(o[1])) catch |err| return fail(errnoOf(err)),
        }
        return 0;
    }
    if (handleOf(s, fd) == null) return fail(.BADF);
    const f = fileOf(fd);
    switch (change) {
        .mode => |m| f.setPermissions(io, .fromMode(m & 0o7777)) catch |err| return fail(errnoOf(err)),
        .owner => |o| f.setOwner(io, Change.id(o[0]), Change.id(o[1])) catch |err| return fail(errnoOf(err)),
    }
    return 0;
}

/// `umask`: the program's from now on, and what it was. Without
/// `Options.permissions` it is not the simulation's.
fn umask(s: *Sim, mask: u32) ?u64 {
    if (s.users.len == 0) return null;
    var u = s.currentUser();
    const was = u.umask;
    u.umask = @truncate(mask & 0o777);
    s.setUser(u);
    return was;
}

// --- links read ----------------------------------------------------------------

/// `readlink` and `readlinkat`. Of `/proc/self/fd/N` (or
/// `/proc/thread-self/fd/N`) for a simulated descriptor: the path of what
/// it is open on, from the node's root, as Linux gives it; std's
/// `realPathFile` opens the file and reads this link. Of a simulated
/// path: the target of the symbolic link there (`EINVAL` for anything
/// else). As the kernel's: no terminating zero, and cut to the buffer.
/// Any other `/proc` link, `/proc/self/exe` among them, and the link of a
/// pipe, a socket or a descriptor of the host, is a stray.
fn readlink(s: *Sim, dirfd: i32, path_ptr: u64, buf_ptr: u64, len: u64) ?u64 {
    // The kernel's size is an `int`, checked before the path.
    const size: i32 = @bitCast(@as(u32, @truncate(len)));
    if (size <= 0) return fail(.INVAL);
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    if (path.len == 0) return fail(.NOENT);
    var text: [path_bytes_max]u8 = undefined;
    if (std.mem.eql(u8, path, "/proc/self/exe")) {
        if (buf_ptr == 0) return fail(.FAULT);
        const k = @min(self_exe.len, @as(usize, @intCast(size)));
        @memcpy(@as([*]u8, @ptrFromInt(buf_ptr))[0..k], self_exe[0..k]);
        return k;
    }
    const answer: []const u8 = if (procFd(path)) |raw| switch (if (raw < 0) DescriptorPath{ .err = .NOENT } else descriptorPath(s, resolve(s, internalOf(s, raw)), &text)) {
        .path => |p| p,
        .err => |e| return fail(e),
        .foreign => return null,
    } else blk: {
        const dir = switch (dirOf(s, dirfd, path)) {
            .dir => |d| d,
            .closed => return fail(.BADF),
            .foreign => return null,
        };
        const n = dir.readLink(s.io(), path, &text) catch |err| return fail(errnoOf(err));
        break :blk text[0..n];
    };
    if (buf_ptr == 0) return fail(.FAULT);
    const k = @min(answer.len, @as(usize, @intCast(size)));
    @memcpy(@as([*]u8, @ptrFromInt(buf_ptr))[0..k], answer[0..k]);
    return k;
}

const path_bytes_max = 4096;

/// The descriptor a `/proc/self/fd/N` path names: digits only, with no
/// sign and no leading zero, as procfs names them; -1 for another name
/// in that directory, which is not there (`ENOENT`).
fn procFd(path: []const u8) ?i32 {
    const rest = for ([_][]const u8{ "/proc/self/fd/", "/proc/thread-self/fd/" }) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) break path[prefix.len..];
    } else return null;
    if (rest.len == 0) return null; // the directory itself: not answered
    if (rest[0] == '0' and rest.len > 1) return -1;
    for (rest) |c| if (!std.ascii.isDigit(c)) return -1;
    return std.fmt.parseInt(i32, rest, 10) catch -1;
}

const DescriptorPath = union(enum) { path: []const u8, err: E, foreign };

/// The path a simulated descriptor is open on, from the node's root,
/// written from the end of `buf` back. A file with several names gets one
/// of them; one with none left (deleted while open) gets Linux's
/// " (deleted)" after the root, as its name is gone with the entry.
fn descriptorPath(s: *Sim, fd: i32, buf: *[path_bytes_max]u8) DescriptorPath {
    if (fd == root_fd) return .{ .path = "/" };
    if (fd == random_fd) return .{ .path = "/dev/urandom" };
    if (sysfd.textPath(fd)) |p| return .{ .path = p };
    if (sysfd.isFd(fd) or sysnet.isSocketFd(fd) or !simulated(fd)) return .foreign;
    const h = handleOf(s, fd) orelse return .{ .err = .NOENT };
    const v = s.vfs;
    var at: usize = buf.len;
    var ino = h.inode;
    while (ino != vfs_mod.root_inode) {
        const d = for (v.cur_dentries[0..v.cur_hwm]) |*d| {
            if (d.used and d.inode == ino) break d;
        } else return .{ .path = "/ (deleted)" };
        // Each name with its slash; a longer path (or a cycle) is too long.
        if (d.name_len + 1 > at) return .{ .err = .NAMETOOLONG };
        at -= d.name_len;
        @memcpy(buf[at..][0..d.name_len], d.name[0..d.name_len]);
        at -= 1;
        buf[at] = '/';
        ino = d.parent;
    }
    if (at == buf.len) return .{ .path = "/" };
    return .{ .path = buf[at..] };
}

/// The working directory is the root of the node's filesystem.
fn getcwd(s: *Sim, buf_ptr: u64, len: u64) u64 {
    if (buf_ptr == 0) return fail(.FAULT);
    if (s.programDir()) |own| if (own != vfs_mod.root_handle_value) {
        var text: [path_bytes_max]u8 = undefined;
        const path = switch (descriptorPath(s, @bitCast(own | fd_bit), &text)) {
            .path => |p| p,
            else => return fail(.NOENT),
        };
        if (len < path.len + 1) return fail(.RANGE);
        const out: [*]u8 = @ptrFromInt(buf_ptr);
        @memcpy(out[0..path.len], path);
        out[path.len] = 0;
        return path.len + 1;
    };
    if (len < 2) return fail(.RANGE);
    const buf: [*]u8 = @ptrFromInt(buf_ptr);
    buf[0] = '/';
    buf[1] = 0;
    return 2;
}

/// `uname`: the same machine everywhere, so that what a program prints
/// or decides from it does not depend on where the test runs. Six fields
/// of 65 bytes: system, node, release, version, machine, domain. glibc
/// asks for the domain when it looks a host name up.
fn uname(buf_ptr: u64) u64 {
    if (buf_ptr == 0) return fail(.FAULT);
    const buf: *[6 * 65]u8 = @ptrFromInt(buf_ptr);
    @memset(buf, 0);
    const texts = [6][]const u8{ "Linux", "tardis", "6.1.0", "#1 SMP", "x86_64", "(none)" };
    for (texts, 0..) |field, i| @memcpy(buf[i * 65 ..][0..field.len], field);
    return 0;
}

// --- stat ----------------------------------------------------------------------

/// Every file belongs to this user and group, who is also the caller,
/// unless permissions are modelled (`Options.permissions`).
pub const owner_id = vfs_mod.default_id;

/// The owner, group and bits of the file a stat is of.
fn attrsOf(st: *const Io.File.Stat) vfs_mod.Attrs {
    const plain: vfs_mod.Attrs = .{ .mode = switch (st.kind) {
        .directory => 0o755,
        .sym_link => 0o777,
        else => 0o644,
    } };
    const s = Sim.activeOrNull() orelse return plain;
    if (!s.modelsPermissions()) return plain;
    const number: u64 = if (@TypeOf(st.inode) == void) return plain else st.inode;
    if (number == 0 or number > s.vfs.inodes.len) return plain;
    return s.vfs.inodes[@intCast(number - 1)].attrs;
}

/// x86_64 `struct stat`, as the kernel fills it.
const KernelStat = extern struct {
    dev: u64,
    ino: u64,
    nlink: u64,
    mode: u32,
    uid: u32,
    gid: u32,
    pad0: u32 = 0,
    rdev: u64 = 0,
    size: i64,
    blksize: i64,
    blocks: i64,
    atime: [2]i64,
    mtime: [2]i64,
    ctime: [2]i64,
    unused: [3]i64 = @splat(0),
};

const StatxTime = extern struct { sec: i64, nsec: u32, pad: i32 = 0 };

const KernelStatx = extern struct {
    mask: u32,
    blksize: u32,
    attributes: u64 = 0,
    nlink: u32,
    uid: u32,
    gid: u32,
    mode: u16,
    spare0: u16 = 0,
    ino: u64,
    size: u64,
    blocks: u64,
    attributes_mask: u64 = 0,
    atime: StatxTime,
    btime: StatxTime,
    ctime: StatxTime,
    mtime: StatxTime,
    rdev_major: u32 = 0,
    rdev_minor: u32 = 0,
    dev_major: u32 = 0,
    dev_minor: u32,
    spare: [14]u64 = @splat(0),
};

comptime {
    std.debug.assert(@sizeOf(KernelStat) == 144);
    std.debug.assert(@sizeOf(KernelStatx) == 256);
}

/// The device number of every simulated filesystem.
const device = 0x7a;

/// `st_dev` of a file of the simulated filesystem: one number for each
/// of its devices (`Env.mountDevice`, revision 187), so that a program
/// that compares two files' devices before it renames or links sees the
/// boundary `rename` and `link` would refuse with `EXDEV`.
fn deviceOf(st: *const Io.File.Stat) u32 {
    const s = Sim.activeOrNull() orelse return device;
    const number: u64 = if (@TypeOf(st.inode) == void) return device else st.inode;
    if (number == 0 or number > s.vfs.inodes.len) return device;
    return device + s.vfs.deviceOf(@intCast(number - 1));
}

const Fields = struct { mode: u32, blocks: u64, sec: i64, nsec: u32 };

fn fields(st: *const Io.File.Stat) Fields {
    const ns: i128 = st.mtime.nanoseconds;
    return .{
        .mode = Sim.typeBits(switch (st.kind) {
            .directory => .dir,
            .sym_link => .symlink,
            else => .file,
        }) | attrsOf(st).mode,
        .blocks = std.mem.alignForward(u64, st.size, vfs_mod.page_bytes) / 512,
        .sec = @intCast(@divFloor(ns, std.time.ns_per_s)),
        .nsec = @intCast(@mod(ns, std.time.ns_per_s)),
    };
}

fn putStat(st: *const Io.File.Stat, out_ptr: u64, comptime shape: enum { old, x }) u64 {
    if (out_ptr == 0) return fail(.FAULT);
    const f = fields(st);
    switch (shape) {
        .old => {
            const t: [2]i64 = .{ f.sec, f.nsec };
            @as(*align(1) KernelStat, @ptrFromInt(out_ptr)).* = .{
                .dev = deviceOf(st),
                .ino = st.inode,
                .nlink = st.nlink,
                .mode = f.mode,
                .uid = attrsOf(st).uid,
                .gid = attrsOf(st).gid,
                .size = @intCast(st.size),
                .blksize = vfs_mod.page_bytes,
                .blocks = @intCast(f.blocks),
                .atime = t,
                .mtime = t,
                .ctime = t,
            };
        },
        .x => {
            const t: StatxTime = .{ .sec = f.sec, .nsec = f.nsec };
            @as(*align(1) KernelStatx, @ptrFromInt(out_ptr)).* = .{
                .mask = 0xfff, // STATX_BASIC_STATS | STATX_BTIME
                .blksize = vfs_mod.page_bytes,
                .nlink = @intCast(st.nlink),
                .uid = attrsOf(st).uid,
                .gid = attrsOf(st).gid,
                .mode = @intCast(f.mode),
                .ino = st.inode,
                .size = st.size,
                .blocks = f.blocks,
                .atime = t,
                .btime = t,
                .ctime = t,
                .mtime = t,
                .dev_minor = deviceOf(st),
            };
        },
    }
    return 0;
}

fn fstat(s: *Sim, fd: i32, out_ptr: u64) u64 {
    return statFd(s, fd, out_ptr, .old);
}

fn statFd(s: *Sim, fd: i32, out_ptr: u64, comptime shape: anytype) u64 {
    const io = s.io();
    const st = if (fd == root_fd)
        Sim.rootDir().stat(io) catch |err| return fail(errnoOf(err))
    else if (handleOf(s, fd) != null)
        fileOf(fd).stat(io) catch |err| return fail(errnoOf(err))
    else
        return fail(.BADF);
    return putStat(&st, out_ptr, shape);
}

fn statPath(s: *Sim, dirfd: i32, path_ptr: u64, out_ptr: u64, flags: u32, comptime shape: anytype) ?u64 {
    const path = cstr(path_ptr) orelse return fail(.FAULT);
    if (path.len == 0) {
        if (flags & at_empty_path == 0) return fail(.NOENT);
        if (dirfd == at_fdcwd) return statFd(s, root_fd, out_ptr, shape);
        if (!simulated(dirfd)) return null;
        return statFd(s, dirfd, out_ptr, shape);
    }
    const dir = switch (dirOf(s, dirfd, path)) {
        .dir => |d| d,
        .closed => return fail(.BADF),
        .foreign => return null,
    };
    const st = dir.statFile(s.io(), path, .{ .follow_symlinks = flags & at_symlink_nofollow == 0 }) catch |err| return fail(errnoOf(err));
    return putStat(&st, out_ptr, shape);
}

// --- directory listing -------------------------------------------------------

/// `getdents64`: "." and "..", then the children in an order drawn per
/// listing, as `Dir.Reader` lists them (a real directory promises none).
fn getdents(s: *Sim, fd: i32, buf_ptr: u64, len: u64) u64 {
    const h = handleOf(s, fd) orelse return fail(.BADF);
    const dir_ino = h.inode;
    if (s.vfs.inodes[dir_ino].kind != .dir) return fail(.NOTDIR);
    // A directory removed while open lists as gone (differential test).
    if (dir_ino != vfs_mod.root_inode and s.vfs.inodes[dir_ino].cur_links == 0) return fail(.NOENT);
    if (buf_ptr == 0) return fail(.FAULT);
    const buf = @as([*]u8, @ptrFromInt(buf_ptr))[0..@min(len, rw_bytes_max)];
    const slots: u32 = @intCast(s.vfs.dentrySlots());
    // list[0]: entries passed, list[1]: first slot, list[2]: stride (0: not drawn).
    if (h.list[2] == 0) {
        var stride: u32 = @intCast(s.decider.range(.fault, 1, slots));
        while (std.math.gcd(stride, slots) != 1) stride += 1;
        h.list = .{ 0, @intCast(s.decider.uniform(.fault, slots)), stride };
    }
    const header = @offsetOf(linux.dirent64, "name");
    var used: usize = 0;
    while (h.list[0] < slots + 2) {
        const index = h.list[0];
        var name: []const u8 = undefined;
        var ino: u64 = undefined;
        var kind: vfs_mod.Kind = .dir;
        if (index == 0) {
            name = ".";
            ino = dir_ino;
        } else if (index == 1) {
            name = "..";
            ino = s.vfs.inodes[dir_ino].parent;
        } else {
            const slot = (h.list[1] + @as(u64, index - 2) * h.list[2]) % slots;
            const c = s.vfs.childAt(dir_ino, slot) orelse {
                h.list[0] += 1;
                continue;
            };
            name = c.name;
            ino = c.inode;
            kind = c.kind;
        }
        const reclen = std.mem.alignForward(usize, header + name.len + 1, 8);
        if (used + reclen > buf.len) {
            if (used == 0) return fail(.INVAL);
            break;
        }
        const entry = buf[used..][0..reclen];
        @memset(entry, 0);
        std.mem.writeInt(u64, entry[0..8], ino + 1, .little);
        std.mem.writeInt(u64, entry[8..16], index + 1, .little);
        std.mem.writeInt(u16, entry[16..18], @intCast(reclen), .little);
        entry[18] = switch (kind) {
            .dir => 4,
            .symlink => 10,
            else => 8,
        };
        @memcpy(entry[header..][0..name.len], name);
        used += reclen;
        h.list[0] += 1;
    }
    h.pos = h.list[0];
    s.notifyHandle(valueOf(fd), sysnotify.in_access, true);
    return used;
}

// --- futexes -------------------------------------------------------------------

/// `futex`: the waits and wakes of a C library's locks and condition
/// variables. Every fiber runs on one thread, so a real wait would stop
/// the whole simulation (the task holding the lock could never run to
/// release it). Here a wait blocks only the calling task, on the
/// simulator's futex for that address, and a wake wakes simulated
/// waiters. A deadlock between C locks is then the simulator's reported
/// deadlock, not a hang.
///
/// Emulated: `FUTEX_WAIT`, `FUTEX_WAKE`, `FUTEX_WAIT_BITSET`,
/// `FUTEX_WAKE_BITSET`, `FUTEX_REQUEUE`, `FUTEX_CMP_REQUEUE`,
/// `FUTEX_WAKE_OP` (revision 155; glibc's condition variables used it
/// before 2.25), private or
/// not, with `FUTEX_CLOCK_REALTIME`. A bitset is not compared and a
/// requeue wakes instead of moving: both only add wakeups, which every
/// futex caller must tolerate. Priority inheritance (revision 159) is
/// `lockPi` and `unlockPi`; `FUTEX_WAIT_REQUEUE_PI` and
/// `FUTEX_CMP_REQUEUE_PI` (a condition variable over a PI mutex) are not
/// emulated.
fn futex(s: *Sim, a: *const [6]u64) ?u64 {
    const futex_private = 128;
    const futex_clock_realtime = 256;
    const op: u32 = @truncate(a[1]);
    const cmd = op & ~@as(u32, futex_private | futex_clock_realtime);
    // As Linux: the real-time clock is for a wait only, and that is
    // looked at before anything else.
    if (op & futex_clock_realtime != 0 and cmd != 0 and cmd != 9 and cmd != 11 and cmd != 13) return fail(.NOSYS);
    const val: u32 = @truncate(a[2]);
    // What Linux looks at before the address: a bitset of nothing, and a
    // count below zero of what to wake or move.
    if ((cmd == 9 or cmd == 10) and @as(u32, @truncate(a[5])) == 0) return fail(.INVAL);
    if ((cmd == 3 or cmd == 4) and (@as(i32, @bitCast(val)) < 0 or @as(i32, @bitCast(@as(u32, @truncate(a[3])))) < 0)) return fail(.INVAL);
    if (a[0] % 4 != 0) {
        // UNLOCK_PI reads the word, and says whose it is, first.
        if (cmd == 7 and @as(*align(1) const u32, @ptrFromInt(a[0])).* & futex_tid_mask != @as(u32, @bitCast(piTid(s)))) return fail(.PERM);
        return fail(.INVAL);
    }
    if ((cmd == 3 or cmd == 4) and a[4] % 4 != 0) return fail(.INVAL);
    if (a[0] == 0) return switch (cmd) {
        0, 9, 4 => fail(.FAULT), // the kernel reads the word: it faults
        1, 10, 3 => 0, // a private wake looks for waiters and finds none
        // A shared one reads the word for its key, and faults.
        5 => if (op & futex_private == 0) fail(.FAULT) else wakeOp(s, 0, val, @truncate(a[3]), a[4], @truncate(a[5]), true),
        // The PI calls read the word; LOCK_PI's and LOCK_PI2's time is
        // looked at first.
        6, 13 => if (a[3] != 0 and !validTimespec(a[3])) fail(.INVAL) else fail(.FAULT),
        7, 8 => fail(.FAULT),
        else => null,
    };
    const ptr: *const u32 = @ptrFromInt(a[0]);
    return switch (cmd) {
        0, 9 => { // FUTEX_WAIT, FUTEX_WAIT_BITSET
            // WAIT: a relative time on the monotonic clock. WAIT_BITSET:
            // an absolute one, on the real clock if asked.
            const clock: Io.Clock = if (cmd == 9 and op & futex_clock_realtime != 0) .real else .awake;
            var deadline: ?i128 = null;
            if (a[3] != 0) {
                const t = @as(*align(1) const Timespec, @ptrFromInt(a[3])).*;
                if (t.sec < 0 or t.nsec < 0 or t.nsec >= std.time.ns_per_s) return fail(.INVAL);
                const ns: i128 = @as(i128, t.sec) * std.time.ns_per_s + t.nsec;
                deadline = if (cmd == 9) ns else nowNs(s, clock) + ns;
            }
            return futexWait(s, ptr, val, clock, deadline);
        },
        1, 10 => futexWake(s, ptr, wakeCount(val)), // FUTEX_WAKE, FUTEX_WAKE_BITSET
        5 => wakeOp(s, a[0], val, @truncate(a[3]), a[4], @truncate(a[5]), op & futex_private != 0),
        6, 8, 13 => { // FUTEX_LOCK_PI, FUTEX_TRYLOCK_PI, FUTEX_LOCK_PI2
            // LOCK_PI's time is absolute on the real clock; LOCK_PI2's on
            // the monotonic one unless asked for the real.
            const clock: Io.Clock = if (cmd == 6 or op & futex_clock_realtime != 0) .real else .awake;
            var deadline: ?i128 = null;
            if (cmd != 8 and a[3] != 0) {
                const t = @as(*align(1) const Timespec, @ptrFromInt(a[3])).*;
                if (t.sec < 0 or t.nsec < 0 or t.nsec >= std.time.ns_per_s) return fail(.INVAL);
                deadline = @as(i128, t.sec) * std.time.ns_per_s + t.nsec;
            }
            return lockPi(s, @constCast(ptr), cmd == 8, clock, deadline);
        },
        7 => unlockPi(s, @constCast(ptr)), // FUTEX_UNLOCK_PI
        3, 4 => { // FUTEX_REQUEUE, FUTEX_CMP_REQUEUE
            if (cmd == 4 and @atomicLoad(u32, ptr, .seq_cst) != @as(u32, @truncate(a[5]))) return fail(.AGAIN);
            // The waiters it would move to the second address are woken.
            const more: u32 = @truncate(a[3]);
            return futexWake(s, ptr, val +| more);
        },
        else => null,
    };
}

// --- priority inheritance (revision 159) ------------------------------------------

const futex_waiters: u32 = 0x8000_0000;
const futex_owner_died: u32 = 0x4000_0000;
const futex_tid_mask: u32 = 0x3fff_ffff;

/// A task waiting in `FUTEX_LOCK_PI`: on which word, as which thread, in
/// which order (Linux hands the lock to the waiter of highest priority,
/// and among equals to the first; here all are equal).
const PiWaiter = struct { used: bool = false, node: u16 = 0, proc: u8 = 0, word: usize = 0, tid: i32 = 0, order: u64 = 0 };
/// As many as the other locks' waiters (`waiters_max`), and named as
/// they are when full (`Sim.Limit.sys_lock_waiters`).
pub const pi_waiters_max = waiters_max;
threadlocal var pi_waiters: [pi_waiters_max]PiWaiter = @splat(.{});
threadlocal var pi_order: u64 = 0;

/// The calling thread's number as a PI futex word holds it: a simulated
/// thread's own, or the process's first thread's (the host's), which
/// every task that is not a simulated thread shares.
fn piTid(s: *Sim) i32 {
    return systhread.currentTid(s) orelse @bitCast(@as(u32, @truncate(syscalls.raw6(186, 0, 0, 0, 0, 0, 0))));
}

fn piAlive(s: *Sim, tid: i32) bool {
    _ = s;
    return systhread.tidAlive(tid) or tid == @as(i32, @bitCast(@as(u32, @truncate(syscalls.raw6(186, 0, 0, 0, 0, 0, 0)))));
}

fn piWaiting(word: usize, except: ?*const PiWaiter) bool {
    for (&pi_waiters) |*w| {
        if (w.used and w.word == word and w != except) return true;
    }
    return false;
}

/// Linux's deadlock check on the chain of owners (`rt_mutex`'s, with
/// `max_lock_depth` 1024): the owner of `word` waits for a word whose
/// owner waits ... for one this thread owns.
fn piChainReaches(word: *const u32, tid: i32) bool {
    var owner: i32 = @bitCast(@atomicLoad(u32, word, .seq_cst) & futex_tid_mask);
    var depth: u32 = 0;
    while (depth < 1024) : (depth += 1) {
        if (owner == tid) return true;
        const next = for (&pi_waiters) |*w| {
            if (w.used and w.tid == owner) break w.word;
        } else return false;
        owner = @bitCast(@as(*const u32, @ptrFromInt(next)).* & futex_tid_mask);
    }
    return true;
}

/// `FUTEX_LOCK_PI`, `FUTEX_LOCK_PI2` and `FUTEX_TRYLOCK_PI`, as Linux's:
/// a word with no owner is taken (an `FUTEX_OWNER_DIED` kept, waiters
/// marked if any wait), one this thread owns is `EDEADLK`, one whose
/// owner is gone is `ESRCH`, and otherwise the word is marked
/// `FUTEX_WAITERS` and the call waits, in virtual time, until the lock is
/// handed to it (`unlockPi`), or its time is up (`ETIMEDOUT`); a try is
/// `EAGAIN`. A wait that would close a chain of owners back to this
/// thread is `EDEADLK`. Divergences: every task that is not a simulated
/// thread is the process's first thread, so two such tasks cannot hold
/// and wait for one lock between them (`EDEADLK`); no priority is
/// modelled, so the first waiter is the one handed the lock; a robust
/// lock whose owner died is not marked `FUTEX_OWNER_DIED` (`set_robust_list`
/// is not acted on), so the next locker gets `ESRCH` where Linux's gets
/// the lock and glibc says `EOWNERDEAD`.
fn lockPi(s: *Sim, word: *u32, try_only: bool, clock: Io.Clock, deadline: ?i128) u64 {
    const tid = piTid(s);
    var me: ?*PiWaiter = null;
    defer if (me) |w| {
        w.* = .{};
    };
    while (true) {
        const w = @atomicLoad(u32, word, .seq_cst);
        const owner: i32 = @bitCast(w & futex_tid_mask);
        if (owner == tid) {
            if (me != null) return 0; // handed over
            return fail(.DEADLK);
        }
        if (owner == 0) {
            var next = (w & futex_owner_died) | @as(u32, @bitCast(tid));
            if (piWaiting(@intFromPtr(word), me)) next |= futex_waiters;
            @atomicStore(u32, word, next, .seq_cst);
            return 0;
        }
        // As Linux's `futex_lock_pi_atomic`, the word is marked before
        // its owner is looked at: an `ESRCH`, a try that fails and a
        // deadlock all leave it marked.
        @atomicStore(u32, word, w | futex_waiters, .seq_cst);
        if (!piAlive(s, owner)) return fail(.SRCH);
        if (try_only) return fail(.AGAIN);
        if (me == null) {
            if (piChainReaches(word, tid)) return fail(.DEADLK);
            me = for (&pi_waiters) |*slot| {
                if (slot.used) continue;
                pi_order += 1;
                slot.* = .{ .used = true, .node = s.currentNode(), .proc = s.currentProc(), .word = @intFromPtr(word), .tid = tid, .order = pi_order };
                break slot;
            } else {
                s.limitHit(.sys_lock_waiters, s.currentNode());
                return fail(.NOLCK);
            };
        }
        const marked = w | futex_waiters;
        @atomicStore(u32, word, marked, .seq_cst);
        var timeout: Io.Timeout = .none;
        if (deadline) |d| {
            if (nowNs(s, clock) >= d) return fail(.TIMEDOUT);
            timeout = .{ .deadline = .{ .raw = .{ .nanoseconds = @intCast(d) }, .clock = clock } };
        }
        switch (s.futexWaitSyscall(word, marked, timeout)) {
            .woken => {},
            .signaled => if (@atomicLoad(u32, word, .seq_cst) & futex_tid_mask != @as(u32, @bitCast(tid))) return fail(.INTR),
            .timed_out => if (@atomicLoad(u32, word, .seq_cst) & futex_tid_mask != @as(u32, @bitCast(tid))) return fail(.TIMEDOUT),
        }
    }
}

/// `FUTEX_UNLOCK_PI`, as Linux's: `EPERM` unless this thread owns the
/// word; the lock goes to the first waiter, with `FUTEX_WAITERS` always
/// kept (`wake_futex_pi`), or with none the word is cleared.
fn unlockPi(s: *Sim, word: *u32) u64 {
    const tid = piTid(s);
    const w = @atomicLoad(u32, word, .seq_cst);
    if (w & futex_tid_mask != @as(u32, @bitCast(tid))) return fail(.PERM);
    var first: ?*PiWaiter = null;
    for (&pi_waiters) |*x| {
        if (!x.used or x.word != @intFromPtr(word)) continue;
        if (first == null or x.order < first.?.order) first = x;
    }
    const next = first orelse {
        @atomicStore(u32, word, 0, .seq_cst);
        s.yieldPoint();
        return 0;
    };
    handOver(s, word, next);
    s.yieldPoint();
    return 0;
}

/// The lock of `word` to its waiter `next`, the word marked.
fn handOver(s: *Sim, word: *u32, next: *const PiWaiter) void {
    @atomicStore(u32, word, @as(u32, @bitCast(next.tid)) | futex_waiters, .seq_cst);
    // Every waiter looks again: the one handed it finds itself the owner.
    _ = s.futexWakeNoYield(word, std.math.maxInt(u32));
}

/// A simulated thread exits: each PI lock it holds that has a waiter goes
/// to the first, as Linux's `exit_pi_state_list` and the waiter's
/// `fixup_pi_owner` give it. One with no waiter keeps the gone thread's
/// number, and the next to lock it gets `ESRCH`, as on Linux.
/// (`set_robust_list` is accepted and not acted on: a robust mutex is not
/// marked `FUTEX_OWNER_DIED` when its owner dies.)
pub fn piThreadExit(s: *Sim, tid: i32) void {
    var handed = true;
    while (handed) {
        handed = false;
        for (&pi_waiters) |*w| {
            if (!w.used) continue;
            const word: *u32 = @ptrFromInt(w.word);
            if (@atomicLoad(u32, word, .seq_cst) & futex_tid_mask != @as(u32, @bitCast(tid))) continue;
            // Never back to the thread that is exiting: a wait of its own is
            // over.
            var first: ?*PiWaiter = null;
            for (&pi_waiters) |*x| {
                if (!x.used or x.word != w.word or x.tid == tid) continue;
                if (first == null or x.order < first.?.order) first = x;
            }
            handOver(s, word, first orelse continue);
            handed = true;
        }
    }
}

fn validTimespec(ptr: u64) bool {
    const t = @as(*align(1) const Timespec, @ptrFromInt(ptr)).*;
    return t.sec >= 0 and t.nsec >= 0 and t.nsec < std.time.ns_per_s;
}

/// How many a wake wakes: Linux counts up to the number as an `int`
/// and stops once it is reached, so 0, or a count below zero, wakes one.
fn wakeCount(n: u32) u32 {
    return if (@as(i32, @bitCast(n)) <= 0) 1 else n;
}

/// `FUTEX_WAKE_OP`: changes the second word as `encoded` says, wakes up
/// to `max` waiters on the first, and, if the second's old value passes
/// `encoded`'s comparison, up to `max2` on the second; the number woken.
/// As Linux's (`futex_atomic_op_inuser`): an unknown operation is
/// `ENOSYS` before the word changes (a private futex's even at address
/// 0), an unknown comparison `ENOSYS` after it has, and a shift by more
/// than 31 is by its low five bits. Tasks are fibers on one thread, so
/// the change is atomic as it stands, and both wakes are made before
/// another task runs, as Linux makes them under both words' locks.
fn wakeOp(s: *Sim, ptr_raw: u64, max: u32, max2: u32, ptr2_raw: u64, encoded: u32, private: bool) u64 {
    if (ptr2_raw % 4 != 0) return fail(.INVAL);
    const op = (encoded >> 28) & 7;
    // A shared futex's key is read from its word, which faults; a private
    // one's is its address, and a known operation faults on it.
    if (ptr2_raw == 0) return fail(if (private and op > 4) .NOSYS else .FAULT);
    const ptr2: *u32 = @ptrFromInt(ptr2_raw);
    const shift = (encoded >> 28) & 8 != 0;
    const cmp = (encoded >> 24) & 15;
    // Twelve bits each, sign-extended.
    var oparg: i32 = @as(i32, @bitCast(encoded << 8)) >> 20;
    const cmparg: i32 = @as(i32, @bitCast(encoded << 20)) >> 20;
    if (shift) oparg = @bitCast(@as(u32, 1) << @intCast(@as(u32, @bitCast(oparg)) & 31));
    const old: u32 = ptr2.*;
    const arg: u32 = @bitCast(oparg);
    ptr2.* = switch (op) {
        0 => arg, // FUTEX_OP_SET
        1 => old +% arg, // FUTEX_OP_ADD
        2 => old | arg, // FUTEX_OP_OR
        3 => old & ~arg, // FUTEX_OP_ANDN
        4 => old ^ arg, // FUTEX_OP_XOR
        else => return fail(.NOSYS),
    };
    const o: i32 = @bitCast(old);
    const passes = switch (cmp) {
        0 => o == cmparg,
        1 => o != cmparg,
        2 => o < cmparg,
        3 => o <= cmparg,
        4 => o > cmparg,
        5 => o >= cmparg,
        else => return fail(.NOSYS),
    };
    // A first word at 0 (a private futex only) has no waiters.
    var woken: u64 = if (ptr_raw == 0) 0 else s.futexWakeNoYield(@ptrFromInt(ptr_raw), wakeCount(max));
    if (passes) woken += s.futexWakeNoYield(ptr2, wakeCount(max2));
    s.yieldPoint();
    return woken;
}

fn futexWait(s: *Sim, ptr: *const u32, val: u32, clock: Io.Clock, deadline: ?i128) u64 {
    if (@atomicLoad(u32, ptr, .seq_cst) != val) return fail(.AGAIN);
    var timeout: Io.Timeout = .none;
    if (deadline) |d| {
        if (nowNs(s, clock) >= d) return fail(.TIMEDOUT);
        timeout = .{ .deadline = .{ .raw = .{ .nanoseconds = @intCast(d) }, .clock = clock } };
    }
    // Timed out only if the deadline ended the wait: a waiter a wake
    // picked returns 0, as in the kernel, or the wake would be lost (a
    // timed lock that reports a timeout does not pass the wake on).
    return switch (s.futexWaitSyscall(ptr, val, timeout)) {
        .woken => 0,
        .timed_out => fail(.TIMEDOUT),
        .signaled => fail(.INTR),
    };
}

/// Wakes up to `max` simulated waiters on `ptr`: the number woken.
fn futexWake(s: *Sim, ptr: *const u32, max: u32) u64 {
    if (max == 0) return 0;
    var waiting: u32 = 0;
    for (s.tasks) |*t| {
        if (t.state == .blocked and t.block == .futex and t.block.futex == @intFromPtr(ptr)) waiting += 1;
    }
    const io = s.io();
    io.vtable.futexWake(io.userdata, ptr, max);
    return @min(waiting, max);
}

// --- time and randomness -------------------------------------------------------

fn clockOf(id: u32) ?Io.Clock {
    return switch (id) {
        0, 5, 11 => .real, // REALTIME, REALTIME_COARSE, TAI
        1, 4, 6 => .awake, // MONOTONIC, MONOTONIC_RAW, MONOTONIC_COARSE
        7 => .boot,
        2 => .cpu_process,
        3 => .cpu_thread,
        else => null,
    };
}

fn nowNs(s: *Sim, clock: Io.Clock) i128 {
    return Io.Timestamp.now(s.io(), clock).nanoseconds;
}

/// What the clock `id` (`CLOCK_REALTIME` and the rest) reads now, in
/// nanoseconds; null for a clock that is not answered.
pub fn clockNs(s: *Sim, id: u32) ?i128 {
    return nowNs(s, clockOf(id) orelse return null);
}

const Timespec = extern struct { sec: i64, nsec: i64 };

fn clockGettime(s: *Sim, id: u32, out_ptr: u64) u64 {
    const clock = clockOf(id) orelse return fail(.INVAL);
    if (out_ptr == 0) return fail(.FAULT);
    const ns = nowNs(s, clock);
    @as(*align(1) Timespec, @ptrFromInt(out_ptr)).* = .{
        .sec = @intCast(@divFloor(ns, std.time.ns_per_s)),
        .nsec = @intCast(@mod(ns, std.time.ns_per_s)),
    };
    return 0;
}

fn clockGetres(out_ptr: u64) u64 {
    if (out_ptr != 0) @as(*align(1) Timespec, @ptrFromInt(out_ptr)).* = .{ .sec = 0, .nsec = 1 };
    return 0;
}

fn gettimeofday(s: *Sim, out_ptr: u64) u64 {
    if (out_ptr == 0) return 0;
    const ns = nowNs(s, .real);
    @as(*align(1) Timespec, @ptrFromInt(out_ptr)).* = .{
        .sec = @intCast(@divFloor(ns, std.time.ns_per_s)),
        .nsec = @intCast(@divFloor(@mod(ns, std.time.ns_per_s), 1000)), // microseconds
    };
    return 0;
}

fn time(s: *Sim, out_ptr: u64) u64 {
    const sec: i64 = @intCast(@divFloor(nowNs(s, .real), std.time.ns_per_s));
    if (out_ptr != 0) @as(*align(1) i64, @ptrFromInt(out_ptr)).* = sec;
    return @bitCast(sec);
}

/// `nanosleep` and `clock_nanosleep`: the fiber sleeps in virtual time and
/// other tasks run.
fn sleep(s: *Sim, clock_id: u32, flags: u32, req_ptr: u64, rem_ptr: u64) u64 {
    const clock = clockOf(clock_id) orelse return fail(.INVAL);
    if (clock == .cpu_thread) return fail(.INVAL);
    if (req_ptr == 0) return fail(.FAULT);
    const req = @as(*align(1) const Timespec, @ptrFromInt(req_ptr)).*;
    if (req.sec < 0 or req.nsec < 0 or req.nsec >= std.time.ns_per_s) return fail(.INVAL);
    const ns: i96 = @as(i96, req.sec) * std.time.ns_per_s + req.nsec;
    const absolute = flags & 1 != 0; // TIMER_ABSTIME
    const timeout: Io.Timeout = if (absolute)
        .{ .deadline = .{ .raw = .{ .nanoseconds = ns }, .clock = clock } }
    else
        .{ .duration = .{ .raw = .{ .nanoseconds = ns }, .clock = clock } };
    const begun = syssignal.waitsSince(s, nowNs(s, .awake));
    s.sleepSyscall(timeout) catch {
        const left = @max(0, ns - (nowNs(s, .awake) - begun));
        if (!absolute and rem_ptr != 0) @as(*align(1) Timespec, @ptrFromInt(rem_ptr)).* = .{ .sec = @intCast(@divFloor(left, std.time.ns_per_s)), .nsec = @intCast(@mod(left, std.time.ns_per_s)) };
        return fail(.INTR);
    };
    return 0;
}

/// `FD_SETSIZE`: the descriptors a C library's `fd_set` holds.
const fd_setsize = 1024;

/// `select` and `pselect6` (glibc's `select` is `pselect6`). With no
/// descriptor in any set it is a sleep, the portable one (`select(0, NULL,
/// NULL, NULL, &tv)`, revision 151). With descriptors (revision 157, now
/// that their numbers are below `FD_SETSIZE`), it waits as `poll` does, in
/// virtual time, until one is ready or the time is up, and leaves in each
/// set those that are: readable at `POLLIN`, `POLLHUP` or `POLLERR`,
/// writable at `POLLOUT` or `POLLERR`, exceptional at `POLLPRI`, as Linux's
/// `POLLIN_SET`, `POLLOUT_SET` and `POLLEX_SET` have them; it returns how
/// many bits are left. As on Linux:
/// - a `struct timeval`'s microseconds are carried into its seconds before
///   it is checked (more than a second of them, or fewer than none);
/// - a set is read and written in whole longs, up to `n` bits and no
///   further than the process's table reaches (`max_fds`: 64, then a power
///   of two from 128 as higher numbers are given), so bits past it are not
///   looked at;
/// - a closed descriptor in a set is `EBADF` (a number from 3 up never
///   given is closed, revision 156);
/// - the time left, by the node's monotonic clock, is written back whatever
///   the outcome (`EBADF` and `EINTR` too), in the form it was carried
///   to, unless the time asked was none (`poll_select_finish`).
/// Stray: a standard descriptor that is still the test's (`select` on
/// standard input), an epoll set in a set (as in `poll`, also one a number
/// becomes while the call waits).
fn selectSleep(s: *Sim, nfds: u64, sets: [3]u64, timeout_ptr: u64, comptime unit: enum { timeval, timespec }, sigmask_ptr: u64) ?u64 {
    const n: i32 = @bitCast(@as(u32, @truncate(nfds)));
    if (n < 0) return fail(.INVAL);
    var under: [2]u64 = @splat(0);
    if (sigmask_ptr != 0) {
        // `{ const sigset_t *ss; size_t ss_len; }`: a mask, or none.
        under = @as(*align(1) const [2]u64, @ptrFromInt(sigmask_ptr)).*;
    }
    const bits: usize = @min(@as(usize, @intCast(n)), maxFds(s));
    const longs = (bits + 63) / 64;
    var want: [3][fd_setsize / 64]u64 = @splat(@splat(0));
    var any = false;
    for (sets, 0..) |p, k| {
        if (p == 0) continue;
        const set: [*]align(1) const u64 = @ptrFromInt(p);
        for (0..longs) |w| {
            var word = set[w];
            if (w == longs - 1 and bits % 64 != 0) word &= (@as(u64, 1) << @intCast(bits % 64)) - 1;
            want[k][w] = word;
            any = any or word != 0;
        }
    }
    var ns: ?u64 = null;
    if (timeout_ptr != 0) {
        const t: *align(1) const [2]i64 = @ptrFromInt(timeout_ptr);
        // Seconds and nanoseconds; a timeval's microseconds carried as C's
        // division carries them (`kern_select`), then checked as a timespec.
        const sec: i64, const nsec: i64 = switch (unit) {
            .timeval => .{ t[0] +| @divTrunc(t[1], std.time.us_per_s), @rem(t[1], std.time.us_per_s) * std.time.ns_per_us },
            .timespec => .{ t[0], t[1] },
        };
        if (sec < 0 or nsec < 0 or nsec >= std.time.ns_per_s) return fail(.INVAL);
        ns = @as(u64, @intCast(sec)) *| std.time.ns_per_s +| @as(u64, @intCast(nsec));
    }
    const left: Left = .{ .ptr = timeout_ptr, .asked = ns orelse 0, .begun = clockNs(s, clock_monotonic).? };
    if (any) for (0..bits) |i| {
        if (!named(&want, i)) continue;
        switch (lookup(s, @intCast(i))) {
            .closed => {
                left.write(s, unit);
                return fail(.BADF);
            },
            .unknown => return null,
            .internal => |x| if (sysfd.isEpoll(resolve(s, x))) return null,
        }
    };
    if (syssignal.under(s, under[0], under[1])) |e| return e;
    if (!any) {
        const wait_ns = ns orelse {
            // For a signal alone.
            syssignal.waitForOne(s);
            return fail(.INTR);
        };
        const timeout: Io.Timeout = .{ .duration = .{ .raw = .{ .nanoseconds = @min(wait_ns, std.math.maxInt(i64)) }, .clock = .awake } };
        timeout.sleep(s.io()) catch {
            left.write(s, unit);
            return fail(.INTR);
        };
        for (sets) |p| if (p != 0) @memset(@as([*]u8, @ptrFromInt(p))[0 .. longs * 8], 0);
        left.write(s, unit);
        return 0;
    }
    const deadline: ?u64 = if (ns) |x| sysfd.after(s, x) else null;
    s.yieldPoint();
    while (true) {
        var got: [3][fd_setsize / 64]u64 = @splat(@splat(0));
        var count: u64 = 0;
        for (0..bits) |i| {
            if (!named(&want, i)) continue;
            // A number closed meanwhile and given to an epoll set.
            if (sysfd.isEpoll(internalOf(s, @intCast(i)))) return null;
            const mask = descriptorMask(s, @intCast(i));
            const ready = [3]bool{ mask & select_in != 0, mask & select_out != 0, mask & select_ex != 0 };
            const bit = @as(u64, 1) << @intCast(i % 64);
            for (0..3) |k| if (want[k][i / 64] & bit != 0 and ready[k]) {
                got[k][i / 64] |= bit;
                count += 1;
            };
        }
        if (count == 0 and syssignal.interrupts(s)) {
            s.setSignaled();
            left.write(s, unit);
            return fail(.INTR);
        }
        const over = if (deadline) |d| s.now_ns >= d else false;
        if (count > 0 or over) {
            for (sets, 0..) |p, k| if (p != 0) {
                const set: [*]align(1) u64 = @ptrFromInt(p);
                for (0..longs) |w| set[w] = got[k][w];
            };
            left.write(s, unit);
            return count;
        }
        var until = deadline;
        if (s.net.nextEventAfter(s.now_ns)) |t| until = if (until) |d| @min(d, t) else t;
        if (sysfd.nextTimerAfter(s)) |t| until = if (until) |d| @min(d, t) else t;
        s.waitNetwork(until) catch {
            left.write(s, unit);
            return fail(.INTR);
        };
    }
}

/// `POLLIN_SET`, `POLLOUT_SET`, `POLLEX_SET`.
const select_in: u16 = 0x1 | 0x40 | 0x80 | 0x10 | 0x8;
const select_out: u16 = 0x4 | 0x100 | 0x200 | 0x8;
const select_ex: u16 = 0x2;

fn named(want: *const [3][fd_setsize / 64]u64, i: usize) bool {
    const bit = @as(u64, 1) << @intCast(i % 64);
    return (want[0][i / 64] | want[1][i / 64] | want[2][i / 64]) & bit != 0;
}

/// The time a `select` has left, written back to its timeout.
const Left = struct {
    /// The timeout's address; 0 for none.
    ptr: u64,
    /// As carried (`kern_select`); none (0) is not written back.
    asked: u64,
    /// The node's monotonic clock as the call began.
    begun: i128,

    fn write(l: Left, s: *Sim, comptime unit: anytype) void {
        if (l.ptr == 0 or l.asked == 0) return;
        const spent = clockNs(s, clock_monotonic).? - l.begun;
        const rest: u64 = if (spent >= l.asked) 0 else l.asked - @as(u64, @intCast(@max(spent, 0)));
        const sec: i64 = @intCast(rest / std.time.ns_per_s);
        const frac = rest % std.time.ns_per_s;
        @as(*align(1) [2]i64, @ptrFromInt(l.ptr)).* = switch (unit) {
            .timeval => .{ sec, @intCast(frac / std.time.ns_per_us) },
            .timespec => .{ sec, @intCast(frac) },
        };
    }
};

/// The memory `sysinfo` says the machine has, all of it free: a fixed
/// answer, the same on every node and in every run.
pub const sysinfo_ram: u64 = 8 << 30;

/// `sysinfo`: the time since the node booted (its `CLOCK_BOOTTIME`), in
/// seconds rounded up as Linux rounds them; `sysinfo_ram` bytes of memory, all free; no swap, no load;
/// one process. glibc and musl answer `sysconf(_SC_PHYS_PAGES)` and
/// `_SC_AVPHYS_PAGES` from it (glibc's `qsort` asks before 2.37).
fn sysinfo(s: *Sim, out_ptr: u64) u64 {
    if (out_ptr == 0) return fail(.FAULT);
    const out: *align(1) [112]u8 = @ptrFromInt(out_ptr);
    out.* = @splat(0);
    const boot = clockNs(s, 7).?;
    const up = @divFloor(boot, std.time.ns_per_s) + @intFromBool(@mod(boot, std.time.ns_per_s) != 0);
    std.mem.writeInt(i64, out[0..8], @intCast(up), .little); // uptime
    std.mem.writeInt(u64, out[32..40], sysinfo_ram, .little); // totalram
    std.mem.writeInt(u64, out[40..48], sysinfo_ram, .little); // freeram
    std.mem.writeInt(u16, out[80..82], 1, .little); // procs
    std.mem.writeInt(u32, out[104..108], 1, .little); // mem_unit
    return 0;
}

fn getrandom(s: *Sim, buf_ptr: u64, len: u64) u64 {
    if (len == 0) return 0;
    const buf = userBytes(buf_ptr, @min(len, 1 << 25)) orelse return fail(.FAULT);
    s.io().random(buf);
    return buf.len;
}
