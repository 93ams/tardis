//! Pipes, `eventfd`, `timerfd` and `epoll` in system-call mode (plan §9.2,
//! `plan3.md` D9): what an event loop is made of, beside its sockets.
//!
//! These have no counterpart in `std.Io`, so unlike files (`sysemu.zig`)
//! and sockets (`sysnet.zig`) they are not translations: the objects live
//! here. They hold no durable state and never leave their node, so there
//! is nothing for a crash or the network model to say about them: a node's
//! crash frees its descriptors (`dropNode`) and that is all. A task that
//! waits on one waits as `poll` does, on the simulator's network wait,
//! which every change here ends (`Sim.wakeNetwork`).
//!
//! A descriptor is `fd_base` plus a slot: below the sockets', above every
//! real one.
//!
//! Emulated:
//! - `pipe`, `pipe2` (`O_NONBLOCK`, `O_CLOEXEC`): 16 buffers of 4096
//!   bytes, as Linux's (revision 198): small writes that do not fit in a
//!   page together fill it before it holds 64 KiB. A write of up to 4096
//!   bytes is all or nothing; a larger one may be short when
//!   non-blocking. A read of an empty pipe with no writer
//!   returns 0; a write with no reader fails with `EPIPE` and
//!   raises `SIGPIPE` (`syssignal.zig`).
//! - `eventfd`, `eventfd2` (`EFD_SEMAPHORE`, `EFD_NONBLOCK`,
//!   `EFD_CLOEXEC`).
//! - `timerfd_create` (`CLOCK_REALTIME`, `CLOCK_MONOTONIC`,
//!   `CLOCK_BOOTTIME`; `TFD_NONBLOCK`, `TFD_CLOEXEC`), `timerfd_settime`
//!   (a relative time, or `TFD_TIMER_ABSTIME`; once or periodic) and
//!   `timerfd_gettime`, in virtual time: a read gives the number of
//!   expiries since the last, waiting for the next if there were none, and
//!   the timer is ready for `poll` and `epoll` once it has expired. A
//!   timer runs on its clock as the program reads it, the node's drift and
//!   the real-time clock's steps included, so an absolute time is reached
//!   when that clock reaches it; `TFD_TIMER_CANCEL_ON_SET` never cancels
//!   (a step is not a `clock_settime`); the alarm clocks fail with
//!   `EPERM`, as for a program without `CAP_WAKE_ALARM`; `readv` of a
//!   timer is `EINVAL` unless its buffers hold 8 bytes in all;
//!   `ioctl` `TFD_IOC_SET_TICKS` (revision 155; checkpoint and restore
//!   set a timer's count of expiries with it) sets the count not yet
//!   read, and wakes a reader, as Linux's.
//! - `socketpair` of the Unix domain, `SOCK_STREAM` (`SOCK_NONBLOCK`,
//!   `SOCK_CLOEXEC`): two descriptors, each of which reads what was
//!   written to the other. It is two pipes, one each way, of 64 KiB
//!   (Linux's holds about 208 KiB), with no all-or-nothing rule. On it,
//!   beside what is listed below: `recvfrom` (`MSG_DONTWAIT`, `MSG_PEEK`,
//!   `MSG_WAITALL`; not a look that waits for all),
//!   `sendto` (`MSG_DONTWAIT`, `MSG_NOSIGNAL`, `MSG_MORE`, which changes
//!   nothing on this kind of socket), `recvmsg` and `sendmsg`
//!   (the same flags but `MSG_PEEK`; `sendmmsg` and `recvmmsg` are
//!   `sysemu.zig`'s) with descriptors passed (`SCM_RIGHTS`, revision 158,
//!   below), `shutdown`, `getsockname`
//!   and `getpeername` (unnamed), `setsockopt` (`SO_RCVTIMEO` and
//!   `SO_SNDTIMEO`, which expire in virtual time; any other is accepted
//!   and changes nothing) and `getsockopt` for those two, `SO_ERROR`,
//!   `SO_TYPE`, `SO_DOMAIN`, `SO_SNDBUF`, `SO_RCVBUF`. An end closed
//!   with bytes unread gives the other `ECONNRESET`, once, as Linux's
//!   (revision 198). Divergences: a `writev` or `sendmsg` of more than 4096 bytes waits
//!   up to `SO_SNDTIMEO` for each buffer, where Linux's waits once; and
//!   a task that writes more than 64 KiB before anyone reads
//!   waits here where on Linux it would wait only past about 208 KiB.
//! - `inotify_init`, `inotify_init1`, `inotify_add_watch`,
//!   `inotify_rm_watch` (revision 235): see `sysnotify.zig`.
//! - `epoll_create`, `epoll_create1`, `epoll_ctl`, `epoll_wait`,
//!   `epoll_pwait`, `epoll_pwait2`, over sockets, pipes, pairs, eventfds
//!   and timerfds,
//!   level-triggered, edge-triggered (`EPOLLET`) and `EPOLLONESHOT`.
//! - On these descriptors: `read`, `write`, `readv`, `writev`, `close`,
//!   `flock` (revision 155: on the inode, as Linux has it, which the two
//!   ends of a pipe share and every eventfd, timerfd and epoll set of a
//!   node shares; a socket's never waits),
//!   `fstat` (the kind only), `fcntl` for the flags, `ioctl` `FIONBIO`
//!   and, for a pipe or a pair, `FIONREAD`. On a pipe, an eventfd, a
//!   timerfd or an epoll set the calls a pair has beside these fail with
//!   `ENOTSOCK`.
//! - `dup` and `fcntl` `F_DUPFD`, `F_DUPFD_CLOEXEC` of one of these (mio
//!   and so tokio duplicate their epoll descriptor): a second descriptor
//!   for the same pipe end, counter, timer or epoll set, which lives until the
//!   last is closed. Two divergences: a descriptor leaves
//!   the epoll sets it is in when it is closed, where Linux keeps it
//!   until its last duplicate is closed; and a task waiting in a call on
//!   a descriptor that another task closes gets `EBADF`, where Linux
//!   goes on waiting on the object.
//!
//! **Edge-triggered is an approximation.** Linux reports an edge when
//! something arrives. Here an event is reported once, and reported again
//! after it was seen to be gone, after the program made any call on that
//! descriptor, after a write to the other end of a pipe (or a read from
//! it), for a socket after anything changed in the network or virtual
//! time passed, since either may be an arrival, and for a timer after it
//! expired or was set. The aim is that a
//! program misses no edge Linux would give it. It may get one Linux would
//! not (after a partial read, with nothing new arrived), which means a
//! program that fails to drain a descriptor is not caught by this.
//!
//! Every call here is a point where the scheduler may switch tasks, as
//! every simulated operation is.
//!
//! - `/proc` files the simulation answers (revision 160, `sysemu.procText`),
//!   opened for reading. Its text is made where procfs makes it: at the
//!   open, at a read from the start (after `lseek` to 0, or `pread` at 0),
//!   and for a `/proc/sys` file at every read. `read`, `pread64`, `readv`,
//!   `lseek` (from the end: `EINVAL` for a `seq_file`, from a size of 0
//!   for a `/proc/sys` file), `fstat` (a regular file of no size, with
//!   procfs's mode and an inode of its own), `fcntl`, `ioctl` `FIONREAD`,
//!   `poll` and `epoll` (always ready) and `close` act on it; `isatty` is
//!   `ENOTTY` and a write is `EBADF`. Divergence: procfs's inode is shared
//!   by every open of a file, so two opens' `flock` locks would conflict;
//!   here each is its own.
//! - Named Unix-domain stream sockets (revision 145): `socket(AF_UNIX,
//!   SOCK_STREAM)`, `bind` to a path or an abstract name (or, with the
//!   family alone, a name of five hex digits), `listen`, `accept`,
//!   `accept4`, `connect`, `getsockname`, `getpeername`. A connection is
//!   a pair as above, with names. `bind` to a path makes a file there,
//!   which must not exist (`EADDRINUSE`) and stays until it is removed,
//!   as on Linux; `connect` to a path with nothing there is `ENOENT`, and
//!   to a file no listener has `ECONNREFUSED`. A listener holds up to its
//!   backlog plus one connections not yet accepted, as Linux's (at most
//!   `backlog_cap`); a `connect` past them waits, or fails with `EAGAIN`
//!   when non-blocking. `shutdown` of a listener for reading stops a
//!   waiting `accept` (`EINVAL`) and refuses connections, as Linux's;
//!   `SO_PEERCRED` says this process and user. A datagram or packet
//!   socket of the domain is refused with `EAFNOSUPPORT`, as before
//!   (`syslog` asks for one first and goes on). Divergences: the file is
//!   a regular file to `stat` (`S_IFREG`, where Linux's is `S_IFSOCK`),
//!   and a listener whose file is removed through `std.Io` rather than by
//!   system call could be reached through a later file given the same
//!   inode; `bind` of a connected
//!   socket with no name of its own is stray.
//!
//! Descriptors passed (`SCM_RIGHTS`, revision 158). A `sendmsg` on a
//! pair, or a connected Unix-domain socket, takes a second descriptor of
//! each number it names, as Linux's `scm_send` takes a reference: what
//! they name stays open while the message waits, whatever the sender
//! closes. They go with the message's first byte. The read that reaches
//! it receives them, and goes no further than that message's data, as
//! Linux's read stops after the buffer that held them. A `recvmsg` gives
//! each the lowest number free, into one `SCM_RIGHTS` message, as many as
//! its buffer holds; the rest are closed and `MSG_CTRUNC` is set, as when
//! no number is free. Any other read closes them, as Linux's does. Those
//! of a message never read are closed when its reading end closes. As
//! Linux's: 253 at most a message (`EINVAL`); a number not open is
//! `EBADF`; a message of another level is passed over; a message of no
//! bytes passes nothing. A message whose socket can no longer be read
//! by anyone (its every reading descriptor is itself in a message: a
//! socket passed through itself, or round a cycle) has what it holds
//! closed, as Linux's collector does, here at the next `close`. The
//! descriptors attach where the message's first byte is written, so a
//! sender that waits for room is not overtaken by another's bytes.
//! Divergences: 32 messages with descriptors may wait in a run at once
//! (`ETOOMANYREFS` past them); each descriptor in a message takes one of
//! the simulator's own while it waits (a file's of the 64 duplicates,
//! `sysemu.dups_max`; a pipe's or a socket's of the 128 here, `slots_max`;
//! an IPv4 socket's of `sysnet`'s), so a message of many may fail with
//! `EMFILE` where Linux's takes plain references.
//!
//! Not emulated (stray): a pair of datagram or `SOCK_SEQPACKET` sockets;
//! credentials passed (`SCM_CREDENTIALS`); a look (`MSG_PEEK`) by
//! `recvmsg`; a descriptor of a standard descriptor that is still the
//! test's; an epoll descriptor inside an epoll set or a
//! `poll`; a regular file in an epoll set fails with `EPERM`, as on Linux;
//! `O_DIRECT` pipes; `splice`, `tee`, `F_SETPIPE_SZ`. (`dup2`, `dup3`
//! and the numbers a program sees are `sysemu.zig`'s: the descriptors
//! here are the simulator's own, which a table there numbers as Linux
//! numbers them, revision 156.)

const std = @import("std");
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const sysemu = @import("sysemu.zig");
const sysnotify = @import("sysnotify.zig");
const sysuring = @import("sysuring.zig");
const syssignal = @import("syssignal.zig");
const sysnet = @import("sysnet.zig");
const vfs_mod = @import("../model/vfs.zig");
const syscalls = @import("syscalls.zig");

const E = linux.E;

/// The first descriptor.
pub const fd_base: i32 = 0x1000_0000;
pub const slots_max = 128;
pub const pipes_max = 64;
pub const epolls_max = 8;
pub const interest_max = 64;

pub const pipe_bytes = 65536;
/// POSIX `PIPE_BUF`: a write of up to this many bytes is not split.
const pipe_atomic_bytes = 4096;

/// `unix`: a Unix-domain stream socket from `socket`, not connected
/// (fresh, bound or listening). Connected, it is a `pair`.
/// `text`: one of the `/proc` files the simulation answers (revision 160),
/// opened for reading (`openText`).
const Kind = enum { free, pipe_read, pipe_write, pair, eventfd, epoll, timerfd, unix, text, signalfd, uring, inotify };

const Slot = struct {
    kind: Kind = .free,
    /// The node of the task that made it: its crash frees the slot.
    node: u16 = 0,
    nonblock: bool = false,
    /// `EFD_SEMAPHORE`: a read takes 1.
    semaphore: bool = false,
    /// Index into `pipes`, `counters`, `epolls` or `signal_sets`, or a ring's. For one of a pair of
    /// sockets, the pipe it reads.
    object: u8 = 0,
    /// For one of a pair of sockets: the pipe it writes.
    out: u8 = 0,
    /// The open file description: shared by a descriptor and its
    /// duplicates, which share `O_NONBLOCK` too.
    description: u32 = 0,
    /// Changes whenever the slot is taken: an operation that waited
    /// checks it to see whether its descriptor was closed meanwhile.
    gen: u32 = 0,
    /// One of a pair of sockets: `SO_RCVTIMEO` and `SO_SNDTIMEO`
    /// (`readTimeout`), which every duplicate has.
    recv_timeout: ?u64 = null,
    send_timeout: ?u64 = null,
    /// A Unix-domain socket's name, and once connected its peer's
    /// (unnamed for a pair from `socketpair`).
    name: Name = .{},
    peer: Name = .{},
    /// The name is its own: bound by it (and kept once it connected), not
    /// its listener's, which an accepted socket shows. An abstract name is
    /// taken while a socket owns it.
    owns_name: bool = false,
};

const Pipe = struct {
    used: bool = false,
    head: u32 = 0,
    len: u32 = 0,
    readers: u8 = 0,
    writers: u8 = 0,
    /// `shutdown` on a pair of sockets, by either end: nothing more is
    /// written to it, and a read of it when empty returns 0.
    shut: bool = false,
    /// Of a pair of sockets, the error waiting for the end that reads this
    /// pipe (Linux's `sk_err`): the other end closed with bytes unread, or
    /// the listener closed before it accepted (`ECONNRESET`), or a later
    /// message of a `recvmmsg` failed. Said once; 0 for none.
    err: u16 = 0,
    /// Which pipe it is: its index is used again once it is freed.
    serial: u32 = 0,
    /// Bytes ever written to it and read from it: where a message's
    /// descriptors are (`Rights.at`).
    written: u64 = 0,
    consumed: u64 = 0,
    /// A pipe's bytes are in buffers of a page, as Linux's are: it is full
    /// when all of them are in use, however little each holds. Not of a
    /// pair of sockets.
    pages: [pipe_pages]Page = @splat(.{}),
    first_page: u8 = 0,
    pages_used: u8 = 0,

    /// `end`: where in the page what was written to it ends; `len`: what
    /// of it is not yet read.
    const Page = struct { end: u16 = 0, len: u16 = 0 };

    fn pagesFull(p: *const Pipe) bool {
        return p.pages_used == pipe_pages;
    }

    /// The buffer written last.
    fn lastPage(p: *Pipe) *Page {
        return &p.pages[(p.first_page + p.pages_used - 1) % pipe_pages];
    }

    fn pagesRead(p: *Pipe, n: usize) void {
        var left = n;
        while (left > 0) {
            const page = &p.pages[p.first_page];
            const take_n = @min(left, page.len);
            page.len -= @intCast(take_n);
            left -= take_n;
            if (page.len > 0) return;
            p.first_page = (p.first_page + 1) % pipe_pages;
            p.pages_used -= 1;
        }
    }
};

const page_bytes = 4096;
const pipe_pages = pipe_bytes / page_bytes;

// --- descriptors in a message (revision 158) -----------------------------------

/// `SCM_MAX_FD`: the most descriptors one `sendmsg` passes.
pub const rights_fds_max = 253;
/// Messages with descriptors not yet received, over the run.
pub const rights_max = 32;

/// The descriptors one `sendmsg` passed on a pair, as Linux keeps them
/// with the first buffer of that message: at the byte where its data
/// begins in the pipe, for `len` bytes. Each is a descriptor of the
/// simulator's own (`sysemu.passDescriptor`), with no number, which keeps
/// what it names open until it is received or dropped.
const Rights = struct {
    used: bool = false,
    pipe: u8 = 0,
    serial: u32 = 0,
    at: u64 = 0,
    len: u64 = 0,
    count: u16 = 0,
    /// Which message it is: a send that waited finds its own by it.
    id: u32 = 0,
    /// Its first byte is in the pipe (`at` says where): until then no
    /// read can reach it, whoever else writes meanwhile.
    attached: bool = false,
    fds: [rights_fds_max]i32 = undefined,
    /// The one `dropRights` is closing, taken out of `fds`.
    closing: ?i32 = null,

    fn live(r: *const Rights) bool {
        return r.used and pipes[r.pipe].used and pipes[r.pipe].serial == r.serial;
    }

    fn reachable(r: *const Rights) bool {
        return r.live() and r.attached;
    }
};

threadlocal var rights: [rights_max]Rights = @splat(.{});
threadlocal var rights_ids: u32 = 0;

/// The message with descriptors whose data begins in `[from, to)` of the
/// pipe, the first such.
fn rightsIn(index: usize, from: u64, to: u64) ?*Rights {
    var best: ?*Rights = null;
    for (&rights) |*r| {
        if (!r.reachable() or r.pipe != index or r.at < from or r.at >= to) continue;
        if (best == null or r.at < best.?.at) best = r;
    }
    return best;
}

const econnreset: u16 = @backingInt(E.CONNRESET);

/// The error waiting for the socket that reads the pipe `index`, which
/// then waits no more.
fn takeError(index: usize) ?E {
    const p = &pipes[index];
    if (p.err == 0) return null;
    defer p.err = 0;
    return @fromBackingInt(p.err);
}

/// `recvmmsg` begins with the error waiting for the socket, before any
/// data, as Linux's `do_recvmmsg` does.
pub fn takeErrorOf(fd: i32) ?u64 {
    const slot = slotOf(fd) orelse return null;
    if (slot.kind != .pair) return null;
    return fail(takeError(slot.object) orelse return null);
}

/// ... and keeps a later message's error, but `EAGAIN`, for the next call.
pub fn keepErrorOf(fd: i32, rc: u64) void {
    const slot = slotOf(fd) orelse return;
    const v: i64 = @bitCast(rc);
    if (slot.kind == .pair and v < 0 and v > -4096 and rc != fail(.AGAIN)) pipes[slot.object].err = @intCast(-v);
}

/// Closes a message's descriptors, never received.
fn dropRights(s: *Sim, r: *Rights) void {
    const id = r.id;
    // No read reaches it from here.
    r.attached = false;
    // Each is taken out before it is closed: a close may let another task
    // run, and may be a pair end's, whose own messages are dropped in
    // turn, this one among them. Those not yet closed stay in flight, so
    // they are nobody's open files meanwhile (`sysemu.extraOf`).
    while (r.used and r.id == id and r.count > 0) {
        const fd = r.fds[0];
        r.count -= 1;
        std.mem.copyForwards(i32, r.fds[0..r.count], r.fds[1 .. r.count + 1]);
        r.closing = fd;
        sysemu.dropDescriptor(s, fd);
    }
    if (r.used and r.id == id) r.* = .{};
}

/// A pipe no one reads any more (its reading end closed, as Linux purges
/// a socket's queue when it is closed) has its messages' descriptors
/// closed.
fn purgeRights(s: *Sim) void {
    var again = true;
    while (again) {
        again = false;
        for (&rights) |*r| {
            if (!r.used) continue;
            if (!r.live() or pipes[r.pipe].readers == 0 or unreachable_(r.pipe)) {
                dropRights(s, r);
                again = true;
            }
        }
    }
}

/// Linux's collector of Unix-domain sockets (`unix_gc`): a pipe whose
/// every reading descriptor is itself in a message waiting to be read
/// (a socket passed through itself, or round a cycle) can never be read,
/// and what its messages hold is closed.
fn unreachable_(index: usize) bool {
    var any = false;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind != .pair or slot.object != index) continue;
        any = true;
        if (!inFlight(fdOf(i))) return false;
    }
    return any;
}

/// Whether a message on its way holds `fd`.
pub fn inFlight(fd: i32) bool {
    for (&rights) |*r| {
        if (!r.used) continue;
        if (r.closing) |x| if (x == fd) return true;
        for (r.fds[0..r.count]) |x| if (x == fd) return true;
    }
    return false;
}

/// A `/proc` file's text, made when it was opened, as procfs makes it at
/// the first read; its position (shared by its duplicates); how many
/// descriptors it has.
const Text = struct {
    holders: u8 = 0,
    /// Which file (`sysemu.procIndex`).
    which: u8 = 0,
    len: u32 = 0,
    pos: u64 = 0,
};
pub const text_bytes = 16384;
/// One for each descriptor there may be: a text is never what runs out.
threadlocal var texts: [slots_max]Text = @splat(.{});
/// Their bytes, mapped on the first open of the thread and kept.
threadlocal var text_buffers: ?[]u8 = null;

fn textBytes(index: usize) []u8 {
    return text_buffers.?[index * text_bytes ..][0..text_bytes];
}

/// Opens the `/proc` file `which`: a descriptor of the simulator's own, or
/// `EMFILE`.
pub fn openText(s: *Sim, which: u8) u64 {
    if (text_buffers == null) {
        text_buffers = std.heap.page_allocator.alloc(u8, slots_max * text_bytes) catch return fail(.NFILE);
    }
    const i = take(s, .text) orelse return fail(.MFILE);
    // As many texts as slots, and each text has a slot: one is free.
    const index = for (&texts, 0..) |*t, k| {
        if (t.holders == 0) break k;
    } else unreachable;
    texts[index] = .{ .holders = 1, .which = which };
    makeText(s, index);
    slots[i].object = @intCast(index);
    return @intCast(fdOf(i));
}

fn makeText(s: *Sim, index: usize) void {
    const t = &texts[index];
    t.len = @intCast(sysemu.procText(s, t.which, textBytes(index)).len);
}

/// A read: the text made anew where procfs makes it anew, at a read from
/// the start (`seq_read` after `seq_lseek` to 0, or `pread` at 0) and, for
/// a `/proc/sys` file, at every read (`proc_sys_read`).
fn textRead(s: *Sim, slot: *Slot, buf: []u8, at: ?u64) u64 {
    const t = &texts[slot.object];
    const from = at orelse t.pos;
    if (from == 0 or sysemu.procSysctl(t.which)) makeText(s, slot.object);
    if (from >= t.len) return 0;
    const n = @min(buf.len, t.len - from);
    @memcpy(buf[0..n], textBytes(slot.object)[from..][0..n]);
    if (at == null) t.pos = from + n;
    return n;
}

/// `lseek` of a `/proc` file: from the start or from where it is; from
/// the end is `EINVAL` for one procfs makes with `seq_file`, and from a
/// size of 0 for a `/proc/sys` one (`default_llseek`).
fn textSeek(slot: *Slot, offset: i64, whence: u32) u64 {
    const t = &texts[slot.object];
    const base: i64 = switch (whence) {
        0 => 0,
        1 => @intCast(t.pos),
        2 => if (sysemu.procSysctl(t.which)) 0 else return fail(.INVAL),
        else => return fail(.INVAL),
    };
    const to = base +| offset;
    if (to < 0) return fail(.INVAL);
    t.pos = @intCast(to);
    return @intCast(to);
}

/// The path of a `/proc` file's descriptor (`/proc/self/fd/N`), or null.
pub fn textPath(fd: i32) ?[]const u8 {
    const slot = slotOf(fd) orelse return null;
    if (slot.kind != .text) return null;
    return sysemu.procName(texts[slot.object].which);
}

/// An eventfd's counter, and how many descriptors it has.
const Counter = struct {
    holders: u8 = 0,
    value: u64 = 0,
};

/// A timerfd's timer, and how many descriptors it has.
pub const Timer = struct {
    holders: u8 = 0,
    /// The next expiry, as a time on the timer's clock (what
    /// `clock_gettime` of it gives, drift and steps included); null while
    /// disarmed.
    next: ?i128 = null,
    /// 0 for a timer that expires once.
    interval_ns: u64 = 0,
    /// Expiries not yet read.
    ticks: u64 = 0,
    /// Expiries since the last read or setting, whatever `TFD_IOC_SET_TICKS`
    /// did to `ticks` meanwhile.
    since: u64 = 0,
    /// Expiries ever: an edge-triggered `epoll` entry hears of each one.
    expiries: u64 = 0,
    /// The clock it was made on (`CLOCK_MONOTONIC` and the rest).
    clock: u32 = 1,

    /// Its clock now.
    fn clockNow(t: *const Timer, s: *Sim) i128 {
        return sysemu.clockNs(s, t.clock).?;
    }

    /// Counts the expiries up to its clock's `now`, and returns `now`.
    pub fn settle(t: *Timer, s: *Sim) i128 {
        const now = t.clockNow(s);
        const next = t.next orelse return now;
        if (now < next) return now;
        if (t.interval_ns == 0) {
            t.ticks +|= 1;
            t.since +|= 1;
            t.expiries +%= 1;
            t.next = null;
            return now;
        }
        const behind: u64 = @intCast(@min(now - next, std.math.maxInt(u64)));
        const n = behind / t.interval_ns + 1;
        t.ticks +|= n;
        t.since +|= n;
        t.expiries +%= n;
        t.next = next + @as(i128, n) * t.interval_ns;
        return now;
    }

    /// When it next expires, in the simulator's time: its clock runs at
    /// its node's pace (`Sim.globalDelta`, as a sleep's does). Null while
    /// disarmed. Its clock reads `clock_now` now.
    pub fn due(t: *const Timer, s: *Sim, clock_now: i128) ?u64 {
        const next = t.next orelse return null;
        return s.now_ns +| s.globalDelta(next - clock_now);
    }
};

const Entry = struct {
    fd: i32,
    events: u32,
    data: u64,
    /// Edge-triggered: the events that would be reported if ready.
    armed: u32 = ~@as(u32, 0),
    /// `EPOLLONESHOT` after its report: silent until `EPOLL_CTL_MOD`.
    disabled: bool = false,
    /// For a timer: its expiries at the last scan (`Timer.expiries`).
    expiries: u64 = 0,
};

const Epoll = struct {
    used: bool = false,
    /// Descriptors for it: the set lives until the last is closed.
    holders: u8 = 0,
    len: u8 = 0,
    /// Where the next scan begins: no ready entry starves another.
    rotor: u8 = 0,
    /// The virtual time and network change count of the last scan.
    seen_ns: u64 = 0,
    seen_changes: u64 = 0,
    entries: [interest_max]Entry = undefined,
};

/// The descriptors of the run on this thread.
threadlocal var slots: [slots_max]Slot = @splat(.{});
threadlocal var pipes: [pipes_max]Pipe = @splat(.{});
threadlocal var counters: [slots_max]Counter = @splat(.{});
threadlocal var timers: [slots_max]Timer = @splat(.{});
/// A signalfd's signals, and how many descriptors it has.
const SignalSet = struct { holders: u8 = 0, mask: u64 = 0 };
threadlocal var signal_sets: [slots_max]SignalSet = @splat(.{});
threadlocal var signal_sets_used: u32 = 0;

/// Whether there is a descriptor signals are read from.
pub fn signalfds() bool {
    return signal_sets_used > 0;
}
threadlocal var unixes: [unix_max]UnixSock = @splat(.{});
/// Names handed out by `bind` with no name asked for.
threadlocal var autobinds: u32 = 0;
threadlocal var epolls: [epolls_max]Epoll = @splat(.{});
/// The pipes' bytes, mapped on the first `pipe` of the thread and kept.
threadlocal var pipe_buffers: ?[]u8 = null;
/// Epoll sets in use: nothing to re-arm or forget while it is 0.
threadlocal var epoll_count: u32 = 0;
threadlocal var next_gen: u32 = 0;
/// Counts the simulator's network changes (`networkChanged`).
threadlocal var net_changes: u64 = 0;

/// The network changed (`Sim.netWakeAll`): something may have arrived on
/// a socket, which is an edge for an edge-triggered entry.
pub fn networkChanged() void {
    net_changes +%= 1;
}

/// How often it did.
pub fn changes() @TypeOf(net_changes) {
    return net_changes;
}

/// A run begins: no descriptor is open.
pub fn reset() void {
    sysuring.reset();
    sysnotify.reset();
    slots = @splat(.{});
    for (&pipes) |*p| p.* = .{};
    counters = @splat(.{});
    timers = @splat(.{});
    unixes = @splat(.{});
    texts = @splat(.{});
    locks = @splat(.{});
    rights = @splat(.{});
    autobinds = 0;
    for (&epolls) |*e| e.* = .{};
    epoll_count = 0;
    net_changes = 0;
}

/// A node crashed (null: every node): its descriptors are gone.
pub fn dropNode(node: ?u16) void {
    sysuring.dropNode(node);
    sysnotify.dropNode(node);
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .free) continue;
        if (node) |n| if (slot.node != n) continue;
        release(@intCast(i));
    }
    // What the messages of a gone pipe held went with the node's crash.
    for (&rights) |*r| if (r.used and !r.live()) {
        r.* = .{};
    };
}

/// What `node` has open here, for the test's limit of open files: one for
/// each open file description, however many descriptors name it, as the
/// simulator counts a file once; the numbers past the first are
/// `extraNumbersOn`'s.
pub fn openOn(node: u16) u32 {
    var n: u32 = 0;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .free or slot.node != node) continue;
        const first = for (slots[0..i]) |*other| {
            if (other.kind != .free and other.node == node and other.description == slot.description) break false;
        } else true;
        n += @intFromBool(first);
    }
    return n;
}

/// The numbers past the first that name one of `node`'s open file
/// descriptions here (`sysemu.extraNumbersOn`): `dup`, and one received
/// in a message. One on its way has no number.
pub fn extraNumbersOn(node: u16) i64 {
    var n: i64 = 0;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .free or slot.node != node) continue;
        const first = for (slots[0..i]) |*other| {
            if (other.kind != .free and other.node == node and other.description == slot.description) break false;
        } else true;
        if (!first) continue;
        const shared = for (slots[i + 1 ..]) |*o| {
            if (o.kind != .free and o.node == node and o.description == slot.description) break true;
        } else false;
        // One descriptor is one number, unless it is in a message.
        if (!shared and !inFlight(fdOf(i))) continue;
        var numbers: u32 = 0;
        var in_flight = false;
        for (slots[i..], i..) |*o, j| {
            if (o.kind == .free or o.node != node or o.description != slot.description) continue;
            numbers += @intFromBool(sysemu.hasNumber(node, fdOf(j)));
            in_flight = in_flight or inFlight(fdOf(j));
        }
        n += sysemu.extraOf(numbers, in_flight);
    }
    return n;
}

pub fn isFd(fd: i32) bool {
    return fd >= fd_base and fd < fd_base + slots_max;
}

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

pub fn nonblocking(fd: i32) bool {
    return if (slotOf(fd)) |slot| slot.nonblock else false;
}

fn slotOf(fd: i32) ?*Slot {
    if (!isFd(fd)) return null;
    const s = &slots[@intCast(fd - fd_base)];
    return if (s.kind == .free) null else s;
}

fn fdOf(index: usize) i32 {
    return fd_base + @as(i32, @intCast(index));
}

fn take(s: *Sim, kind: Kind) ?usize {
    // The test's limit of open files (`ResourceLimits.open_files`).
    s.vfs.openFilesFree(1) catch return null;
    return takeAny(s, kind);
}

/// ... and for a duplicate, for which `sysemu.zig` asks the limit.
fn takeAny(s: *Sim, kind: Kind) ?usize {
    for (&slots, 0..) |*slot, i| {
        if (slot.kind != .free) continue;
        next_gen +%= 1;
        slot.* = .{ .kind = kind, .node = s.currentNode(), .gen = next_gen, .description = next_gen };
        return i;
    }
    s.limitHit(.sys_descriptors, s.currentNode());
    return null;
}

/// Frees a slot and what it was the last holder of. Does not wake.
fn release(index: usize) void {
    const slot = &slots[index];
    switch (slot.kind) {
        .free => return,
        .pipe_read => {
            const p = &pipes[slot.object];
            p.readers -= 1;
            if (p.readers == 0 and p.writers == 0) p.* = .{};
        },
        .pipe_write => {
            const p = &pipes[slot.object];
            p.writers -= 1;
            if (p.readers == 0 and p.writers == 0) p.* = .{};
        },
        .pair => {
            const in = &pipes[slot.object];
            in.readers -= 1;
            const out = &pipes[slot.out];
            // Closed with bytes unread: the other end hears of a reset.
            if (in.readers == 0 and in.len > 0) out.err = econnreset;
            if (in.readers == 0 and in.writers == 0) in.* = .{};
            out.writers -= 1;
            if (out.readers == 0 and out.writers == 0) out.* = .{};
        },
        .eventfd => {
            const c = &counters[slot.object];
            c.holders -= 1;
            if (c.holders == 0) c.* = .{};
        },
        .timerfd => {
            const t = &timers[slot.object];
            t.holders -= 1;
            if (t.holders == 0) t.* = .{};
        },
        .unix => {
            const u = &unixes[slot.object];
            u.holders -= 1;
            if (u.holders == 0) {
                // Connections not accepted go with it: their client reads
                // a reset, then the end, and fails to write.
                for (u.pending[0..u.len]) |pending| dropEnd(pending.reads, pending.writes);
                u.* = .{};
            }
        },
        .epoll => {
            const e = &epolls[slot.object];
            e.holders -= 1;
            if (e.holders == 0) {
                e.used = false;
                epoll_count -= 1;
            }
        },
        .text => texts[slot.object].holders -= 1,
        .signalfd => {
            const x = &signal_sets[slot.object];
            x.holders -= 1;
            if (x.holders == 0) signal_sets_used -= 1;
        },
        .uring => sysuring.closed(slot.object),
        .inotify => sysnotify.closed(slot.object),
    }
    slot.* = .{};
    forget(fdOf(index));
}

/// A simulated descriptor of any kind was closed: it leaves every epoll
/// set, as on Linux when its last descriptor closes.
pub fn forget(fd: i32) void {
    if (epoll_count == 0) return;
    for (&epolls) |*e| {
        if (!e.used) continue;
        var i: usize = 0;
        while (i < e.len) {
            if (e.entries[i].fd == fd) {
                e.len -= 1;
                e.entries[i] = e.entries[e.len];
            } else i += 1;
        }
    }
}

/// A pipe was written or read: an edge for whoever watches either end.
fn touchedPipe(index: usize) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        const on_it = switch (slot.kind) {
            .pipe_read, .pipe_write => slot.object == index,
            .pair => slot.object == index or slot.out == index,
            else => false,
        };
        if (on_it) touched(fdOf(i));
    }
}

/// An eventfd's counter changed: an edge for whoever watches any of its
/// descriptors, not only the one the call was made on.
fn touchedCounter(index: usize) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .eventfd and slot.object == index) touched(fdOf(i));
    }
}

/// A timer was set or read: an edge for whoever watches any of its
/// descriptors.
fn touchedTimer(index: usize) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .timerfd and slot.object == index) touched(fdOf(i));
    }
}

/// The program made a call on `fd`: an edge-triggered event on it is
/// reported again if it is still (or again) ready. See the file comment.
pub fn touched(fd: i32) void {
    if (epoll_count == 0) return;
    for (&epolls) |*e| {
        if (!e.used) continue;
        for (e.entries[0..e.len]) |*entry| {
            if (entry.fd == fd) entry.armed = ~@as(u32, 0);
        }
    }
}

fn userBytes(ptr: u64, len: u64) ?[]u8 {
    if (len == 0) return &.{};
    if (ptr == 0) return null;
    return @as([*]u8, @ptrFromInt(ptr))[0..len];
}

/// Waits for anything to change, or until `deadline` (null: no limit).
/// False if the wait was canceled.
pub fn wait(s: *Sim, deadline: ?u64) bool {
    s.waitNetwork(deadline) catch return false;
    return true;
}

/// Whether a call on `slot` says `EAGAIN` where it would wait.
fn noWait(s: *const Sim, slot: *const Slot) bool {
    return slot.nonblock or s.neverWaits();
}

// --- a socket's timeouts ----------------------------------------------------------

pub const Direction = enum { recv, send };

/// Whether a pair's or a Unix-domain socket's reads or writes end by
/// themselves after a time.
pub fn hasTimeout(fd: i32, direction: Direction) bool {
    const slot = slotOf(fd) orelse return false;
    return (if (direction == .recv) slot.recv_timeout else slot.send_timeout) != null;
}

/// The timeout a `setsockopt` or `getsockopt` names, if it names one:
/// `SO_RCVTIMEO` or `SO_SNDTIMEO`, by the old numbers or the 64-bit ones
/// (the same `struct timeval` on x86_64).
pub fn timeoutOption(level: u64, name: u64) ?Direction {
    if (level != 1) return null; // SOL_SOCKET
    return switch (name) {
        20, 66 => .recv,
        21, 67 => .send,
        else => null,
    };
}

pub const TimeoutValue = union(enum) {
    /// Nanoseconds by the node's own clock (`after`); 0 for a timeout
    /// already over; null for none.
    set: ?u64,
    err: E,
};

/// Reads the `struct timeval` given to `setsockopt`, with Linux's errors:
/// 0 seconds and 0 microseconds is no timeout; negative seconds is a
/// timeout already over. Linux keeps the time in clock ticks, rounded up
/// (`getsockopt` then gives the rounded time back), and takes only some
/// 10^16 seconds or more as none; here the time is exact to the
/// microsecond, and more than about 10^10 seconds is none.
pub fn readTimeout(value_ptr: u64, len: u64) TimeoutValue {
    if (@as(i32, @bitCast(@as(u32, @truncate(len)))) < 16) return .{ .err = .INVAL };
    if (value_ptr == 0) return .{ .err = .FAULT };
    const tv: *align(1) const [2]i64 = @ptrFromInt(value_ptr);
    if (tv[1] < 0 or tv[1] >= 1_000_000) return .{ .err = .DOM };
    if (tv[0] < 0) return .{ .set = 0 };
    if (tv[0] == 0 and tv[1] == 0) return .{ .set = null };
    const ns = std.math.mul(u64, @intCast(tv[0]), std.time.ns_per_s) catch return .{ .set = null };
    return .{ .set = ns +| @as(u64, @intCast(tv[1])) * std.time.ns_per_us };
}

/// Writes a timeout for `getsockopt`: as much of its `struct timeval` as
/// the length allows.
pub fn writeTimeout(timeout: ?u64, value_ptr: u64, len_ptr: u64) u64 {
    if (len_ptr == 0) return fail(.FAULT);
    const len: *align(1) u32 = @ptrFromInt(len_ptr);
    if (@as(i32, @bitCast(len.*)) < 0) return fail(.INVAL);
    const ns = timeout orelse 0;
    const tv = [2]i64{ @intCast(ns / std.time.ns_per_s), @intCast(ns % std.time.ns_per_s / std.time.ns_per_us) };
    const bytes = std.mem.asBytes(&tv);
    const n = @min(len.*, bytes.len);
    if (n > 0 and value_ptr == 0) return fail(.FAULT);
    if (n > 0) @memcpy(@as([*]u8, @ptrFromInt(value_ptr))[0..n], bytes[0..n]);
    len.* = n;
    return 0;
}

/// When a wait with `timeout` gives up, in virtual time: null for never.
pub fn deadlineOf(s: *const Sim, timeout: ?u64) ?u64 {
    return after(s, timeout orelse return null);
}

/// The simulator's time when `ns` have passed on the current node's
/// clock, which runs at its own pace under clock drift (`Sim.globalDelta`,
/// as a sleep's): a timeout ends when the program's clock says it has. A
/// call made again after a signal has what was left.
pub fn after(s: *const Sim, ns: u64) u64 {
    return syssignal.waitsUntil(s, s.now_ns +| s.globalDelta(ns));
}

/// The earlier of two deadlines, either of which may be none.
pub fn earliest(a: ?u64, b: ?u64) ?u64 {
    const x = a orelse return b;
    const y = b orelse return x;
    return @min(x, y);
}

// --- the calls ------------------------------------------------------------------

const o_nonblock = 0o4000;
const o_cloexec = 0o2000000;

/// Entry point from `sysemu.emulate`, for the calls that make one of these
/// descriptors and the calls on one: the value for `rax`, or null for a
/// call that is not emulated (stray).
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    switch (number) {
        22 => return pipe(s, a[0], 0),
        293 => return pipe(s, a[0], @truncate(a[1])),
        284 => return eventfd(s, a[0], 0),
        290 => return eventfd(s, a[0], @truncate(a[1])),
        283 => return timerfdCreate(s, @truncate(a[0]), @truncate(a[1])),
        213 => return if (@as(i32, @bitCast(@as(u32, @truncate(a[0])))) <= 0) fail(.INVAL) else epollCreate(s, 0),
        291 => return epollCreate(s, @truncate(a[0])),
        282 => return signalfd(s, @bitCast(@as(u32, @truncate(a[0]))), a[1], a[2], 0),
        289 => return signalfd(s, @bitCast(@as(u32, @truncate(a[0]))), a[1], a[2], @truncate(a[3])),
        253 => return inotifyInit(s, 0),
        294 => return inotifyInit(s, @truncate(a[0])),
        53 => return socketpair(s, @truncate(a[0]), @truncate(a[1]), @truncate(a[2]), a[3]),
        else => {},
    }
    const fd: i32 = @bitCast(@as(u32, @truncate(a[0])));
    // A timer call on another simulated descriptor: not a timer.
    if ((number == 286 or number == 287) and !isFd(fd)) return switch (sysemu.descriptorKind(s, fd)) {
        .real => null,
        .closed => fail(.BADF),
        .file, .pollable => fail(.INVAL),
    };
    // As `fdget`, the mask, then what kind of descriptor it is.
    if (number == 254 and !sysnotify.maskValid(@truncate(a[2]))) return fail(.INVAL);
    if ((number == 254 or number == 255) and !isFd(fd)) return switch (sysemu.descriptorKind(s, fd)) {
        .real => null,
        .closed => fail(.BADF),
        .file, .pollable => fail(.INVAL),
    };
    if (!isFd(fd)) return null;
    // A scheduling point, before the descriptor is looked at.
    s.yieldPoint();
    const slot = slotOf(fd) orelse return fail(.BADF);
    return switch (number) {
        233 => epollCtl(s, slot, @truncate(a[1]), @bitCast(@as(u32, @truncate(a[2]))), a[3]),
        232 => epollWait(s, slot, a[1], a[2], msDeadline(s, a[3])),
        281 => syssignal.under(s, a[4], a[5]) orelse epollWait(s, slot, a[1], a[2], msDeadline(s, a[3])),
        441 => blk: {
            var deadline: ?u64 = null;
            if (a[3] != 0) {
                const ts: *align(1) const [2]i64 = @ptrFromInt(a[3]);
                if (ts[0] < 0 or ts[1] < 0 or ts[1] >= std.time.ns_per_s) break :blk fail(.INVAL);
                deadline = after(s, @as(u64, @intCast(ts[0])) *| std.time.ns_per_s +| @as(u64, @intCast(ts[1])));
            }
            break :blk syssignal.under(s, a[4], a[5]) orelse epollWait(s, slot, a[1], a[2], deadline);
        },
        254 => inotifyAdd(s, slot, a[1], @truncate(a[2])),
        255 => if (slot.kind == .inotify and sysnotify.remove(s, slot.object, @bitCast(@as(u32, @truncate(a[1]))))) 0 else fail(.INVAL),
        286 => timerfdSettime(s, slot, @truncate(a[1]), a[2], a[3]),
        287 => timerfdGettime(s, slot, a[1]),
        0 => read(s, slot, userBytes(a[1], a[2]) orelse return fail(.FAULT), false),
        1 => write(s, slot, userBytes(a[1], a[2]) orelse return fail(.FAULT), false),
        42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 52, 54, 55, 288 => switch (slot.kind) {
            .pair => onSocket(s, slot, number, a),
            .unix => onUnix(s, slot, number, a),
            else => fail(.NOTSOCK),
        },
        19 => vectors(s, slot, a[1], a[2], .read, false),
        20 => vectors(s, slot, a[1], a[2], .write, false),
        3 => blk: {
            const ring = slot.kind == .uring;
            release(@intCast(fd - fd_base));
            purgeRights(s);
            if (ring) sysuring.settle(s);
            s.wakeNetwork();
            break :blk 0;
        },
        5 => fstat(slot, a[1]),
        8 => switch (slot.kind) {
            .text => textSeek(slot, @bitCast(a[1]), @truncate(a[2])),
            // Linux's `noop_llseek`: it stays at 0.
            .eventfd, .timerfd, .epoll, .signalfd, .uring, .inotify => if (@as(u32, @truncate(a[2])) > 4) fail(.INVAL) else 0,
            else => fail(.SPIPE),
        },
        17 => if (slot.kind == .text) blk: {
            if (@as(i64, @bitCast(a[3])) < 0) break :blk fail(.INVAL);
            break :blk textRead(s, slot, userBytes(a[1], a[2]) orelse return fail(.FAULT), a[3]);
        } else fail(.SPIPE),
        18 => if (slot.kind == .text) fail(.BADF) else fail(.SPIPE),
        16 => ioctl(s, slot, @truncate(a[1]), a[2]),
        32 => duplicate(s, slot),
        72 => fcntl(s, slot, @truncate(a[1]), a[2]),
        74, 75 => fail(.INVAL), // fsync, fdatasync
        77 => if (slot.kind == .text) fail(.INVAL) else fail(.INVAL), // ftruncate: not open for writing either way
        73 => flock(s, slot, @truncate(a[1])),
        else => null,
    };
}

// --- flock ---------------------------------------------------------------------

/// A `flock` lock one open file description holds on one of these.
const Lock = struct {
    /// The open file description (`Slot.description`); 0 for none.
    description: u32 = 0,
    node: u16 = 0,
    /// What it is a lock of: a pipe's serial (`Pipe.serial`, never 0),
    /// or 0 for the inode that every eventfd, timerfd and epoll set of a
    /// node shares.
    inode: u32 = 0,
    exclusive: bool = false,

    /// The lock goes with the last descriptor of its open file.
    fn live(l: Lock) bool {
        if (l.description == 0) return false;
        for (&slots) |*slot| {
            if (slot.kind != .free and slot.description == l.description) return true;
        }
        return false;
    }
};

/// At most one per open file description, so as many as there are slots.
threadlocal var locks: [slots_max]Lock = @splat(.{});

pub const lock_sh = 1;
pub const lock_ex = 2;
pub const lock_nb = 4;
pub const lock_un = 8;

/// `flock` of one of these: a lock of the whole inode, shared or
/// exclusive, held by the open file, as Linux's. Linux locks the inode,
/// and what shares one decides who is in whose way: the two ends of a
/// pipe share theirs, every eventfd, timerfd and epoll set of a machine
/// shares one (`anon_inode_getfile`), and a socket has its own, which only
/// its own open file reaches, so its locks never wait. `sysemu.flock` has
/// checked the operation.
fn flock(s: *Sim, slot: *Slot, op: u32) u64 {
    const kind = op & ~@as(u32, lock_nb);
    const inode: ?u32 = switch (slot.kind) {
        .pipe_read, .pipe_write => pipes[slot.object].serial,
        .eventfd, .timerfd, .epoll, .signalfd, .uring, .inotify => 0,
        // A socket: no other open file shares its inode. A `/proc` file:
        // procfs's inode is shared by every open, not modelled.
        .pair, .unix, .text => null,
        .free => unreachable,
    };
    const node = slot.node;
    const description = slot.description;
    const exclusive = kind == lock_ex;
    while (true) {
        // What this open file holds now: one lock at most.
        for (&locks) |*l| {
            if (l.description != description or !l.live()) continue;
            if (kind != lock_un and l.exclusive == exclusive) return 0;
            l.* = .{};
            s.wakeNetwork();
            break;
        }
        if (kind == lock_un) return 0;
        const on = inode orelse return 0;
        const in_way = for (&locks) |*l| {
            if (l.description == description or l.node != node or l.inode != on or !l.live()) continue;
            if (exclusive or l.exclusive) break true;
        } else false;
        if (!in_way) {
            // Its last descriptor closed while it waited: Linux's call holds
            // the file it began with and takes the lock, which goes as the
            // call ends. A duplicate still open keeps the lock.
            if (!(Lock{ .description = description }).live()) return 0;
            for (&locks) |*l| if (!l.live()) {
                l.* = .{ .description = description, .node = node, .inode = on, .exclusive = exclusive };
                return 0;
            };
            unreachable; // one per open file, and each has a slot
        }
        if (op & lock_nb != 0) return fail(.AGAIN);
        if (!wait(s, null)) return fail(.INTR);
    }
}

fn msDeadline(s: *Sim, timeout_ms: u64) ?u64 {
    const ms: i32 = @bitCast(@as(u32, @truncate(timeout_ms)));
    if (ms < 0) return null;
    return after(s, @as(u64, @intCast(ms)) * std.time.ns_per_ms);
}

// --- pipes ---------------------------------------------------------------------

fn pipeBytes(index: usize) ?[]u8 {
    if (pipe_buffers == null) {
        pipe_buffers = std.heap.page_allocator.alloc(u8, pipes_max * pipe_bytes) catch return null;
    }
    return pipe_buffers.?[index * pipe_bytes ..][0..pipe_bytes];
}

/// The first pipe not in use, from `from` on.
fn freePipe(s: *Sim, from: usize) ?usize {
    for (pipes[from..], from..) |*p, i| {
        if (!p.used) return i;
    }
    s.limitHit(.sys_pipes, s.currentNode());
    return null;
}

fn pipe(s: *Sim, out_ptr: u64, flags: u32) ?u64 {
    if (flags & ~@as(u32, o_nonblock | o_cloexec) != 0) return null; // `O_DIRECT`: packets
    if (out_ptr == 0) return fail(.FAULT);
    const index = freePipe(s, 0) orelse return fail(.MFILE);
    _ = pipeBytes(index) orelse return fail(.NFILE);
    const r = take(s, .pipe_read) orelse return fail(.MFILE);
    const w = take(s, .pipe_write) orelse {
        slots[r] = .{};
        return fail(.MFILE);
    };
    next_gen +%= 1;
    pipes[index] = .{ .used = true, .readers = 1, .writers = 1, .serial = next_gen };
    for ([2]usize{ r, w }) |i| {
        slots[i].object = @intCast(index);
        slots[i].nonblock = flags & o_nonblock != 0;
    }
    const out: *align(1) [2]i32 = @ptrFromInt(out_ptr);
    out.* = .{ fdOf(r), fdOf(w) };
    return 0;
}

const ReadHow = struct {
    /// `MSG_DONTWAIT`: this call does not wait, whatever the descriptor's flag.
    dontwait: bool = false,
    /// `MSG_PEEK`: the bytes stay.
    peek: bool = false,
    /// `MSG_WAITALL`: read until the buffer is full, short only at the
    /// end, an error, a signal or the timeout (then with what it read).
    waitall: bool = false,
    /// A pair's timeout as it began earlier (one `SO_RCVTIMEO` for every
    /// buffer of a `recvmsg`), or none if null inside; the slot's own if
    /// null.
    deadline: ??u64 = null,
    /// A `recvmsg`'s: where a message's descriptors go when the read
    /// reaches them. Any other read closes them, as Linux's does.
    rights: ?*?*Rights = null,
    /// A `recv` call's: one for no bytes still waits for some to be there,
    /// or fails, as Linux's does. A `read` of none returns 0.
    receive: bool = false,
};

fn pipeRead(s: *Sim, slot: *Slot, buf: []u8, how: ReadHow) u64 {
    if (buf.len == 0 and !how.receive) return 0;
    const index = slot.object;
    const gen = slot.gen;
    const p = &pipes[index];
    // A pair's `SO_RCVTIMEO`: a read that waits that long fails, as a
    // non-blocking one would.
    const deadline = how.deadline orelse if (slot.kind == .pair) deadlineOf(s, slot.recv_timeout) else null;
    // What a wait for all has read so far: returned in place of an error.
    var done: usize = 0;
    while (true) {
        while (p.len == 0) {
            if (p.err != 0) return partial(done, takeError(index).?);
            if (p.writers == 0 or p.shut) return done;
            if (noWait(s, slot) or how.dontwait) return partial(done, .AGAIN);
            if (deadline) |d| if (s.now_ns >= d) return partial(done, .AGAIN);
            if (!wait(s, deadline)) return partial(done, .INTR);
            // Closed by another task while this one waited.
            if (slot.gen != gen) return partial(done, .BADF);
        }
        const bytes = pipeBytes(index).?;
        var n: u32 = @intCast(@min(buf.len - done, p.len));
        // A message with descriptors in what this would read: the read
        // takes them, and goes no further than that message's data, as
        // Linux's stops after the buffer that held them.
        const held = rightsIn(index, p.consumed, p.consumed + @max(n, 1));
        if (held) |r| n = @intCast(@min(n, r.at + r.len - p.consumed));
        const first = @min(n, pipe_bytes - p.head);
        @memcpy(buf[done..][0..first], bytes[p.head..][0..first]);
        @memcpy(buf[done + first ..][0 .. n - first], bytes[0 .. n - first]);
        if (how.peek) return n;
        p.head = (p.head + n) % pipe_bytes;
        p.len -= n;
        p.consumed += n;
        if (slot.kind == .pipe_read) p.pagesRead(n);
        done += n;
        touchedPipe(index);
        s.wakeNetwork();
        if (held) |r| {
            if (how.rights) |out| out.* = r else dropRights(s, r);
            return done;
        }
        if (!how.waitall or done == buf.len) return done;
    }
}

const cmsghdr_bytes = 16;
const sol_socket = 1;
const scm_rights = 1;
const msg_ctrunc = 0x8;

fn cmsgAlign(n: u64) u64 {
    return (n + 7) & ~@as(u64, 7);
}

const Taken = union(enum) { ok, err: E, stray };

/// Reads the descriptors a `sendmsg` passes into `held`, each a second
/// descriptor of the simulator's own, as Linux's `__scm_send`: every
/// `SCM_RIGHTS` message adds to them (253 at most, `EINVAL` past that);
/// a message of another level is passed over; a malformed one, or one
/// of another type, is `EINVAL`; a number not open is `EBADF`, and what
/// was taken is given back. Stray: `SCM_CREDENTIALS`, and a standard
/// descriptor that is still the test's.
fn takeRights(s: *Sim, msg: *align(1) const sysnet.Msghdr, held: *Rights) Taken {
    const result = readRights(s, msg, held);
    if (result != .ok) {
        for (held.fds[0..held.count]) |fd| sysemu.dropDescriptor(s, fd);
        held.count = 0;
    }
    return result;
}

fn readRights(s: *Sim, msg: *align(1) const sysnet.Msghdr, held: *Rights) Taken {
    var off: u64 = 0;
    const len = msg.controllen;
    while (off + cmsghdr_bytes <= len) {
        const at = msg.control + off;
        const cmsg_len = @as(*align(1) const u64, @ptrFromInt(at)).*;
        const level = @as(*align(1) const i32, @ptrFromInt(at + 8)).*;
        const kind = @as(*align(1) const i32, @ptrFromInt(at + 12)).*;
        if (cmsg_len < cmsghdr_bytes or cmsg_len > len - off) return .{ .err = .INVAL };
        off += cmsgAlign(cmsg_len);
        if (level != sol_socket) continue;
        if (kind == 2) return .stray; // SCM_CREDENTIALS
        if (kind != scm_rights) return .{ .err = .INVAL };
        const n = (cmsg_len - cmsghdr_bytes) / 4;
        if (held.count + n > rights_fds_max) return .{ .err = .INVAL };
        const ints: [*]align(1) const i32 = @ptrFromInt(at + cmsghdr_bytes);
        for (ints[0..n]) |number| switch (sysemu.passDescriptor(s, number)) {
            .fd => |fd| {
                held.fds[held.count] = fd;
                held.count += 1;
                // Not a ring's, as Linux has it.
                if (isRing(fd)) return .{ .err = .INVAL };
            },
            .err => |e| return .{ .err = e },
            .stray => return .stray,
        };
    }
    return .ok;
}

/// A `sendmsg` with descriptors: they go with the message's first byte,
/// kept until a read reaches it. A message of no bytes passes nothing on
/// a stream, as Linux's (the descriptors are closed again).
fn sendRights(s: *Sim, slot: *Slot, msg: *align(1) const sysnet.Msghdr, held: *Rights, dontwait: bool) u64 {
    var all: u64 = 0;
    if (msg.iovlen > 0) {
        const iov: [*]align(1) const Iovec = @ptrFromInt(msg.iov);
        for (iov[0..msg.iovlen]) |v| all +|= v.len;
    }
    const slot_index = for (&rights, 0..) |*r, i| {
        if (!r.used) break i;
    } else null;
    if (all == 0 or slot_index == null) {
        const gen = slot.gen;
        for (held.fds[0..held.count]) |fd| sysemu.dropDescriptor(s, fd);
        if (slot.gen != gen) return fail(.BADF);
        if (all == 0) return pairWrite(s, slot, &.{}, dontwait);
        return fail(.TOOMANYREFS);
    }
    const p = &pipes[slot.out];
    const r = &rights[slot_index.?];
    r.* = held.*;
    r.used = true;
    r.pipe = slot.out;
    r.serial = p.serial;
    r.len = all;
    rights_ids +%= 1;
    r.id = rights_ids;
    r.attached = false;
    const id = r.id;
    const rc = writeAttached(s, slot, msg.iov, msg.iovlen, dontwait, .{ .r = r, .id = id });
    // Nothing sent: nothing passed. Sent in part: the message is what
    // was sent. Unless a read has taken it meanwhile (and its slot is
    // another message's now).
    if (r.used and r.id == id) {
        const sent: u64 = if (@as(i64, @bitCast(rc)) <= 0) 0 else rc;
        if (sent == 0) dropRights(s, r) else r.len = @min(r.len, sent);
    }
    return rc;
}

/// A `sendmsg`: `writev`'s rule (`vectors`), and a message's descriptors
/// are attached where its first byte is written.
fn writeAttached(s: *Sim, slot: *Slot, iov_ptr: u64, count: u64, dontwait: bool, attach: ?Attach) u64 {
    if (count > 0 and iov_ptr == 0) return fail(.FAULT);
    const iov: []align(1) const Iovec = if (count == 0) &.{} else @as([*]align(1) const Iovec, @ptrFromInt(iov_ptr))[0..count];
    var all: u64 = 0;
    for (iov) |v| all +|= v.len;
    if (all <= pipe_atomic_bytes) {
        var joined: [pipe_atomic_bytes]u8 = undefined;
        var at: usize = 0;
        for (iov) |v| {
            const buf = userBytes(v.base, v.len) orelse return fail(.FAULT);
            @memcpy(joined[at..][0..buf.len], buf);
            at += buf.len;
        }
        return pairWriteWith(s, slot, joined[0..at], dontwait, attach);
    }
    const gen = slot.gen;
    var total: u64 = 0;
    for (iov) |v| {
        const buf = userBytes(v.base, v.len) orelse return if (total > 0) total else fail(.FAULT);
        if (buf.len == 0) continue;
        const rc = pairWriteWith(s, slot, buf, dontwait, attach);
        if (slot.gen != gen) return if (total > 0) total else rc;
        if (@as(i64, @bitCast(rc)) < 0) return if (total > 0) total else rc;
        total += rc;
        if (rc < buf.len) break;
    }
    return total;
}

/// `recvmsg`'s descriptors: into its control buffer as one `SCM_RIGHTS`
/// message, each given the lowest number free, as Linux's
/// `scm_detach_fds`: as many as the buffer holds, the rest closed and
/// `MSG_CTRUNC` set; with no number free, those not yet given are closed
/// and `MSG_CTRUNC` set too.
fn giveRights(s: *Sim, r: *Rights, msg: *align(1) sysnet.Msghdr) void {
    const room: u64 = if (msg.control == 0 or msg.controllen < cmsghdr_bytes) 0 else (msg.controllen - cmsghdr_bytes) / 4;
    var given: u16 = 0;
    // The message keeps them until each has its number: what is still in
    // it does not count against the limit asked for the next.
    while (given < r.count and given < room) : (given += 1) {
        const n = sysemu.receiveDescriptor(s, r.fds[given], msg.flags & sysnet.msg_cmsg_cloexec != 0) orelse break;
        @as(*align(1) i32, @ptrFromInt(msg.control + cmsghdr_bytes + 4 * @as(u64, given))).* = @intCast(n);
    }
    const left = r.count - given;
    std.mem.copyForwards(i32, r.fds[0..left], r.fds[given..r.count]);
    r.count = left;
    dropRights(s, r);
    if (left > 0) msg.flags |= msg_ctrunc;
    if (given == 0) {
        msg.controllen = 0;
        return;
    }
    const cmsg_len: u64 = cmsghdr_bytes + 4 * @as(u64, given);
    @as(*align(1) u64, @ptrFromInt(msg.control)).* = cmsg_len;
    @as(*align(1) i32, @ptrFromInt(msg.control + 8)).* = sol_socket;
    @as(*align(1) i32, @ptrFromInt(msg.control + 12)).* = scm_rights;
    msg.controllen = @min(cmsgAlign(cmsg_len), msg.controllen);
}

/// A pair's `recvmsg` or `readv` (`receive` for the first): every vector
/// in turn, no wait after the first unless `waitall`, under one
/// `SO_RCVTIMEO`. A message with descriptors fills as many vectors as it
/// has bytes for, and the call goes no further.
fn readVectors(s: *Sim, slot: *Slot, iov_ptr: u64, count: u64, how: ReadHow, taken: *?*Rights) u64 {
    if (count > 0 and iov_ptr == 0) return fail(.FAULT);
    const iov: []align(1) const Iovec = if (count == 0) &.{} else @as([*]align(1) const Iovec, @ptrFromInt(iov_ptr))[0..count];
    var all: u64 = 0;
    for (iov) |v| all +|= v.len;
    var each = how;
    each.deadline = deadlineOf(s, slot.recv_timeout);
    each.rights = taken;
    if (all == 0) return if (how.receive) pipeRead(s, slot, &.{}, each) else 0;
    const gen = slot.gen;
    const p = &pipes[slot.object];
    var total: u64 = 0;
    for (iov) |v| {
        var buf = userBytes(v.base, v.len) orelse return partial(total, .FAULT);
        if (buf.len == 0) continue;
        if (taken.*) |r| {
            buf = buf[0..@min(buf.len, r.at + r.len - p.consumed)];
            each.dontwait = true;
            each.waitall = false;
            if (buf.len == 0) break;
        } else if (total > 0 and !how.waitall) {
            // It has something: it neither waits nor looks for an error,
            // which stays for the next call.
            if (p.len == 0) break;
            each.dontwait = true;
        }
        const rc = pipeRead(s, slot, buf, each);
        if (@as(i64, @bitCast(rc)) < 0) return if (total > 0) total else rc;
        total += rc;
        if (rc < v.len or slot.gen != gen) break;
    }
    return total;
}

/// What was done, or the error if that is nothing.
fn partial(done: usize, e: E) u64 {
    return if (done > 0) done else fail(e);
}

/// A write to a pipe, of all the vectors as one, as Linux's `pipe_write`:
/// what does not fill a page goes after the bytes written last if their
/// page has room for all of it, and otherwise every page begun is a buffer
/// more. So a write of up to a page is never split, and small writes that
/// do not fit together fill a pipe long before it holds 64 KiB.
///
/// The list of vectors is copied first, as Linux's `import_iovec` copies
/// it: the program may change its own while the call waits. A few go on
/// the stack here, more on that of a call of their own.
fn fifoWrite(s: *Sim, slot: *Slot, iov: []align(1) const Iovec) u64 {
    if (iov.len > 8) return fifoWriteMany(s, slot, iov);
    var copy: [8]Iovec = undefined;
    @memcpy(copy[0..iov.len], iov);
    return fifoWriteOf(s, slot, copy[0..iov.len]);
}

noinline fn fifoWriteMany(s: *Sim, slot: *Slot, iov: []align(1) const Iovec) u64 {
    var copy: [1024]Iovec = undefined;
    @memcpy(copy[0..iov.len], iov);
    return fifoWriteOf(s, slot, copy[0..iov.len]);
}

fn fifoWriteOf(s: *Sim, slot: *Slot, iov: []const Iovec) u64 {
    var all: u64 = 0;
    // The bytes before a vector that points nowhere: the page that would
    // hold its first is not written, and those before it are.
    var good: ?u64 = null;
    for (iov) |v| {
        if (v.base == 0 and v.len > 0 and good == null) good = all;
        all +|= v.len;
    }
    if (all == 0) return 0;
    const gen = slot.gen;
    const p = &pipes[slot.object];
    if (p.readers == 0) return fail(.PIPE);
    var from: Gather = .{ .iov = iov };
    var done: u64 = 0;
    // What `done` was when the others were last told of it.
    var told: ?u64 = null;
    const odd = all % page_bytes;
    if (odd > 0 and p.pages_used > 0 and p.lastPage().end + odd <= page_bytes) {
        if (good) |g| if (odd > g) return fail(.FAULT);
        const page = p.lastPage();
        page.end += @intCast(odd);
        page.len += @intCast(odd);
        append(slot.object, &from, odd);
        done = odd;
    }
    while (done < all) {
        if (p.readers == 0) {
            // A pipe says so also when part was written (`EPIPE` alone is
            // `sysemu.emulate`'s to raise).
            if (done > 0) syssignal.brokenPipe(s);
            return partial(done, .PIPE);
        }
        if (p.pagesFull()) {
            // Linux wakes who watches the reading end even for a write that
            // found no room: an edge.
            // Said once for each time it wrote more: two writers waiting
            // must not wake each other for ever.
            if (told != done) {
                told = done;
                touchedPipe(slot.object);
                s.wakeNetwork();
            }
            if (noWait(s, slot)) return partial(done, .AGAIN);
            if (!wait(s, null)) return partial(done, .INTR);
            if (slot.gen != gen) return partial(done, .BADF);
            continue;
        }
        const n = @min(all - done, page_bytes);
        if (good) |g| if (done + n > g) {
            touchedPipe(slot.object);
            s.wakeNetwork();
            return partial(done, .FAULT);
        };
        p.pages_used += 1;
        p.lastPage().* = .{ .end = @intCast(n), .len = @intCast(n) };
        append(slot.object, &from, n);
        done += n;
    }
    touchedPipe(slot.object);
    s.wakeNetwork();
    return done;
}

/// The bytes of a list of vectors, in order.
const Gather = struct {
    iov: []const Iovec,
    at: usize = 0,

    fn next(g: *Gather, most: usize) []const u8 {
        while (g.at == g.iov[0].len) {
            g.iov = g.iov[1..];
            g.at = 0;
        }
        const v = g.iov[0];
        const n = @min(most, v.len - g.at);
        const bytes = @as([*]const u8, @ptrFromInt(v.base + g.at))[0..n];
        g.at += n;
        return bytes;
    }
};

/// Puts the next `n` bytes of `from` at the end of the pipe, which has
/// room for them.
fn append(index: usize, from: *Gather, n: usize) void {
    const p = &pipes[index];
    const bytes = pipeBytes(index).?;
    var left = n;
    while (left > 0) {
        const tail = (p.head + p.len) % pipe_bytes;
        const part = from.next(@min(left, pipe_bytes - tail));
        @memcpy(bytes[tail..][0..part.len], part);
        p.len += @intCast(part.len);
        p.written += part.len;
        left -= part.len;
    }
}

/// A message's descriptors to attach where its first byte goes.
const Attach = struct { r: *Rights, id: u32 };

/// Writes to one of a pair of sockets.
fn pairWrite(s: *Sim, slot: *Slot, buf: []const u8, dontwait: bool) u64 {
    return pairWriteWith(s, slot, buf, dontwait, null);
}

fn pairWriteWith(s: *Sim, slot: *Slot, buf: []const u8, dontwait: bool, attach: ?Attach) u64 {
    const gen = slot.gen;
    const index = slot.out;
    const p = &pipes[index];
    // A write of nothing still finds the other end gone.
    if (p.readers == 0 or p.shut) return fail(.PIPE);
    if (buf.len == 0) return 0;
    const bytes = pipeBytes(index).?;
    // A pair's `SO_SNDTIMEO`: a write that waits that long returns what it
    // wrote, or fails if that is nothing.
    const deadline = deadlineOf(s, slot.send_timeout);
    var done: usize = 0;
    while (done < buf.len) {
        if (p.readers == 0 or p.shut) return if (done > 0) done else fail(.PIPE);
        const room = pipe_bytes - p.len;
        if (room == 0) {
            if (noWait(s, slot) or dontwait) return if (done > 0) done else fail(.AGAIN);
            if (deadline) |d| if (s.now_ns >= d) return if (done > 0) done else fail(.AGAIN);
            if (!wait(s, deadline)) return if (done > 0) done else fail(.INTR);
            if (slot.gen != gen) return if (done > 0) done else fail(.BADF);
            // A sender that waited hears of a reset before it looks
            // whether the other end is there, as Linux's does.
            if (takeError(slot.object)) |e| return partial(done, e);
            continue;
        }
        const n: u32 = @intCast(@min(buf.len - done, room));
        if (attach) |x| if (x.r.used and x.r.id == x.id and !x.r.attached) {
            x.r.at = p.written;
            x.r.attached = true;
        };
        const tail = (p.head + p.len) % pipe_bytes;
        const first = @min(n, pipe_bytes - tail);
        @memcpy(bytes[tail..][0..first], buf[done..][0..first]);
        @memcpy(bytes[0 .. n - first], buf[done + first ..][0 .. n - first]);
        p.len += n;
        p.written += n;
        done += n;
        touchedPipe(index);
        s.wakeNetwork();
    }
    return done;
}

// --- a pair of sockets ----------------------------------------------------------

const af_unix = 1;
const af_inet = 2;
const af_inet6 = 10;
const af_netlink = 16;
const sock_stream = 1;
const msg_peek = 0x2;
const msg_dontwait = 0x40;
const msg_nosignal = 0x4000;
const msg_waitall = sysnet.msg_waitall;

fn socketpair(s: *Sim, domain: u32, type_and_flags: u32, protocol: u32, out_ptr: u64) ?u64 {
    switch (domain) {
        af_unix => {},
        // As Linux: these families have no pairs. (The last two are not
        // here at all: `sysnet.socket`.)
        af_inet => return fail(.OPNOTSUPP),
        af_inet6 => return fail(if (s.config.net.ipv6) .OPNOTSUPP else .AFNOSUPPORT),
        af_netlink => return fail(.AFNOSUPPORT),
        else => return null,
    }
    if (type_and_flags & ~@as(u32, o_nonblock | o_cloexec) != sock_stream) return null; // datagrams, packets
    if (protocol != 0 and protocol != af_unix) return fail(.PROTONOSUPPORT);
    if (out_ptr == 0) return fail(.FAULT);
    const first = freePipe(s, 0) orelse return fail(.MFILE);
    const second = freePipe(s, first + 1) orelse return fail(.MFILE);
    _ = pipeBytes(second) orelse return fail(.NFILE);
    const a = take(s, .pair) orelse return fail(.MFILE);
    const b = take(s, .pair) orelse {
        slots[a] = .{};
        return fail(.MFILE);
    };
    pipes[first] = .{ .used = true, .readers = 1, .writers = 1 };
    pipes[second] = .{ .used = true, .readers = 1, .writers = 1 };
    slots[a].object = @intCast(first);
    slots[a].out = @intCast(second);
    slots[b].object = @intCast(second);
    slots[b].out = @intCast(first);
    for ([2]usize{ a, b }) |i| slots[i].nonblock = type_and_flags & o_nonblock != 0;
    const out: *align(1) [2]i32 = @ptrFromInt(out_ptr);
    out.* = .{ fdOf(a), fdOf(b) };
    return 0;
}

/// The calls only a socket has, on one of a pair.
fn onSocket(s: *Sim, slot: *Slot, number: u64, a: *const [6]u64) ?u64 {
    switch (number) {
        42 => return fail(.ISCONN), // connect
        43, 288, 50 => return fail(.INVAL), // accept, accept4, listen: not listening
        // bind of a connected socket: Linux names one from `socketpair`
        // that has no name; not emulated.
        49 => return if (slot.name.len == 0) null else fail(.INVAL),
        44 => { // sendto
            const flags: u32 = @truncate(a[3]);
            // `MSG_MORE` changes nothing on a Unix-domain stream.
            if (flags & ~@as(u32, msg_dontwait | msg_nosignal | sysnet.msg_more) != 0) return null; // out-of-band
            if (a[4] != 0) return fail(.ISCONN);
            const buf = userBytes(a[1], a[2]) orelse return fail(.FAULT);
            return pairWrite(s, slot, buf, flags & msg_dontwait != 0);
        },
        45 => { // recvfrom
            const flags: u32 = @truncate(a[3]);
            if (flags & ~@as(u32, msg_dontwait | msg_peek | msg_nosignal | msg_waitall) != 0) return null; // truncate
            // A look that waits for all; one that does not wait is a look.
            if (flags & msg_peek != 0 and flags & msg_waitall != 0 and flags & msg_dontwait == 0 and !slot.nonblock) return null;
            const buf = userBytes(a[1], a[2]) orelse return fail(.FAULT);
            const rc = pipeRead(s, slot, buf, .{ .dontwait = flags & msg_dontwait != 0, .peek = flags & msg_peek != 0, .waitall = flags & msg_waitall != 0, .receive = true });
            // The sender has no name.
            if (@as(i64, @bitCast(rc)) >= 0 and a[4] != 0 and a[5] != 0) @as(*align(1) u32, @ptrFromInt(a[5])).* = 0;
            return rc;
        },
        46 => { // sendmsg: a `writev` with flags
            if (a[1] == 0) return fail(.FAULT);
            const msg: *align(1) const sysnet.Msghdr = @ptrFromInt(a[1]);
            const flags: u32 = @truncate(a[2]);
            if (msg.name != 0 and @as(i32, @bitCast(msg.namelen)) < 0) return fail(.INVAL);
            if (msg.iovlen > 1024) return fail(.MSGSIZE);
            if (msg.controllen > std.math.maxInt(i32)) return fail(.NOBUFS);
            if (msg.controllen != 0 and msg.control == 0) return fail(.FAULT);
            if (flags & ~@as(u32, msg_dontwait | msg_nosignal | sysnet.msg_more) != 0) return null;
            // The descriptors it passes, as Linux's `scm_send` takes them,
            // before anything else is looked at.
            const gen = slot.gen;
            var held: Rights = .{};
            switch (takeRights(s, msg, &held)) {
                .ok => {},
                .err => |e| return fail(e),
                .stray => return null,
            }
            // Taking them is a scheduling point: the socket may have been
            // closed meanwhile, and its slot be another's.
            if (slot.gen != gen) {
                for (held.fds[0..held.count]) |fd| sysemu.dropDescriptor(s, fd);
                return fail(.BADF);
            }
            if (msg.name != 0 and msg.namelen != 0) {
                for (held.fds[0..held.count]) |fd| sysemu.dropDescriptor(s, fd);
                return fail(.ISCONN);
            }
            if (held.count == 0) return writeAttached(s, slot, msg.iov, msg.iovlen, flags & msg_dontwait != 0, null);
            return sendRights(s, slot, msg, &held, flags & msg_dontwait != 0);
        },
        47 => { // recvmsg: a `readv` with flags; no name, nothing ancillary
            if (a[1] == 0) return fail(.FAULT);
            const msg: *align(1) sysnet.Msghdr = @ptrFromInt(a[1]);
            const flags: u32 = @truncate(a[2]);
            if (msg.name != 0 and @as(i32, @bitCast(msg.namelen)) < 0) return fail(.INVAL);
            if (flags & ~@as(u32, msg_dontwait | msg_nosignal | msg_waitall | sysnet.msg_cmsg_cloexec) != 0) return null; // a look
            if (msg.iovlen > 1024) return fail(.MSGSIZE);
            var taken: ?*Rights = null;
            const rc = readVectors(s, slot, msg.iov, msg.iovlen, .{
                .dontwait = flags & msg_dontwait != 0,
                .waitall = flags & msg_waitall != 0,
                .receive = true,
            }, &taken);
            if (@as(i64, @bitCast(rc)) < 0) return rc;
            if (msg.name != 0) msg.namelen = 0;
            // Linux reports `MSG_CMSG_CLOEXEC` back if it was asked for.
            msg.flags = flags & sysnet.msg_cmsg_cloexec;
            if (taken) |r| {
                giveRights(s, r, msg);
            } else msg.controllen = 0;
            return rc;
        },
        48 => { // shutdown: 0 the reading, 1 the writing, 2 both
            if (a[1] > 2) return fail(.INVAL);
            if (a[1] != 1) pipes[slot.object].shut = true;
            if (a[1] != 0) pipes[slot.out].shut = true;
            touchedPipe(slot.object);
            touchedPipe(slot.out);
            s.wakeNetwork();
            return 0;
        },
        51 => return writeName(&slot.name, a[1], a[2]), // getsockname
        52 => return writeName(&slot.peer, a[1], a[2]), // getpeername
        54, 55 => return socketOption(slot, number, a),
        else => unreachable,
    }
}

/// `setsockopt` and `getsockopt` on a Unix-domain socket, connected or not.
fn socketOption(slot: *Slot, number: u64, a: *const [6]u64) ?u64 {
    switch (number) {
        54 => { // setsockopt: the timeouts; any other is accepted and changes nothing
            const which = timeoutOption(a[1], a[2]) orelse return 0;
            const timeout = switch (readTimeout(a[3], a[4])) {
                .set => |t| t,
                .err => |e| return fail(e),
            };
            // The socket's: every duplicate has it.
            for (&slots) |*other| {
                if ((other.kind != .pair and other.kind != .unix) or other.description != slot.description) continue;
                switch (which) {
                    .recv => other.recv_timeout = timeout,
                    .send => other.send_timeout = timeout,
                }
            }
            return 0;
        },
        55 => { // getsockopt
            if (timeoutOption(a[1], a[2])) |which| return writeTimeout(switch (which) {
                .recv => slot.recv_timeout,
                .send => slot.send_timeout,
            }, a[3], a[4]);
            if (a[1] != 1) return fail(.OPNOTSUPP); // not SOL_SOCKET
            if (a[2] == 17) return peerCredentials(slot, a[3], a[4]); // SO_PEERCRED
            const value: i32 = switch (a[2]) {
                4 => blk: { // SO_ERROR: said once
                    if (slot.kind != .pair) break :blk 0;
                    break :blk if (takeError(slot.object)) |e| @backingInt(e) else 0;
                },
                3 => sock_stream, // SO_TYPE
                39 => af_unix, // SO_DOMAIN
                7, 8 => pipe_bytes, // SO_SNDBUF, SO_RCVBUF
                30 => @intFromBool(slot.kind == .unix and unixes[slot.object].listening), // SO_ACCEPTCONN
                else => return null,
            };
            if (a[3] == 0 or a[4] == 0) return fail(.FAULT);
            const len: *align(1) u32 = @ptrFromInt(a[4]);
            if (@as(i32, @bitCast(len.*)) < 0) return fail(.INVAL);
            const bytes = std.mem.toBytes(value);
            const n = @min(len.*, bytes.len);
            @memcpy(@as([*]u8, @ptrFromInt(a[3]))[0..n], bytes[0..n]);
            len.* = n;
            return 0;
        },
        else => unreachable,
    }
}

/// `SO_PEERCRED`: who is at the other end. Every connection is inside
/// this process, of user `sysemu.owner_id`; a socket not connected has
/// none (pid 0, user and group -1), as Linux says.
fn peerCredentials(slot: *const Slot, value_ptr: u64, len_ptr: u64) u64 {
    if (value_ptr == 0 or len_ptr == 0) return fail(.FAULT);
    const len: *align(1) u32 = @ptrFromInt(len_ptr);
    if (@as(i32, @bitCast(len.*)) < 0) return fail(.INVAL);
    const cred: [3]u32 = if (slot.kind == .pair)
        .{ @truncate(syscalls.raw6(39, 0, 0, 0, 0, 0, 0)), sysemu.owner_id, sysemu.owner_id }
    else
        .{ 0, std.math.maxInt(u32), std.math.maxInt(u32) };
    const bytes = std.mem.asBytes(&cred);
    const n = @min(len.*, bytes.len);
    @memcpy(@as([*]u8, @ptrFromInt(value_ptr))[0..n], bytes[0..n]);
    len.* = n;
    return 0;
}

// --- named Unix-domain sockets ----------------------------------------------------

pub const unix_max = 16;
/// Connections a listener holds before it accepts them (Linux's limit is
/// the backlog, up to `somaxconn`).
pub const backlog_cap = 8;
const sun_path_max = 108;

/// A Unix-domain socket's address: a path (no terminating zero kept), an
/// abstract name (its first byte 0), or none (`len` 0).
const Name = struct {
    len: u8 = 0,
    bytes: [sun_path_max]u8 = @splat(0),

    fn slice(n: *const Name) []const u8 {
        return n.bytes[0..n.len];
    }

    fn abstract(n: *const Name) bool {
        return n.len > 0 and n.bytes[0] == 0;
    }
};

/// A connection made to a listener and not yet accepted: the two pipes
/// of its server end, and its client's name.
const Pending = struct { reads: u8, writes: u8, peer: Name };

/// What a Unix-domain socket that is not connected holds, shared by its
/// duplicates.
const UnixSock = struct {
    holders: u8 = 0,
    listening: bool = false,
    backlog: u32 = 0,
    /// Bound to a path: its file, while it is there (`socketFileGone`).
    inode: ?vfs_mod.InodeId = null,
    /// The node of the file.
    node: u16 = 0,
    pending: [backlog_cap]Pending = undefined,
    len: u8 = 0,
    /// Shut down for reading (`shutdown`): no more connections; a waiting
    /// `accept` fails with `EINVAL`.
    shut: bool = false,
};

/// Gives up a server end that was never accepted.
fn dropEnd(reads: u8, writes: u8) void {
    const r = &pipes[reads];
    r.readers -= 1;
    if (r.readers == 0 and r.writers == 0) r.* = .{};
    const w = &pipes[writes];
    w.writers -= 1;
    w.err = econnreset;
    if (w.readers == 0 and w.writers == 0) w.* = .{};
    touchedPipe(reads);
    touchedPipe(writes);
}

/// `socket(AF_UNIX, SOCK_STREAM, ...)`. A datagram or packet socket is
/// not emulated.
pub fn unixSocket(s: *Sim, type_and_flags: u32, protocol: u32) ?u64 {
    // A datagram or packet socket is refused, as before named sockets were
    // answered: `syslog` asks for one first, and goes on without it.
    if (type_and_flags & ~@as(u32, o_nonblock | o_cloexec) != sock_stream) return fail(.AFNOSUPPORT);
    if (protocol != 0 and protocol != af_unix) return fail(.PROTONOSUPPORT);
    const index = for (&unixes, 0..) |*u, n| {
        if (u.holders == 0) break n;
    } else {
        s.limitHit(.sys_unix_sockets, s.currentNode());
        return fail(.MFILE);
    };
    const i = take(s, .unix) orelse return fail(.MFILE);
    slots[i].object = @intCast(index);
    slots[i].nonblock = type_and_flags & o_nonblock != 0;
    unixes[index] = .{ .holders = 1 };
    return @intCast(fdOf(i));
}

/// A file may have lost its last name (an `unlink`, a `rename` over it):
/// a listener whose file has none can no longer be reached by a path, and
/// its inode may be given to another file. Looks at every listener of
/// the node, so a file another task removed meanwhile is not missed.
pub fn socketFilesGone(s: *Sim) void {
    const node = s.currentNode();
    for (&unixes) |*u| {
        if (u.holders == 0 or u.node != node) continue;
        const ino = u.inode orelse continue;
        if (s.vfs.inodes[ino].cur_links == 0) u.inode = null;
    }
}

const NameRead = union(enum) { name: Name, err: E };

/// The `struct sockaddr_un` given to `bind` or `connect`, as Linux reads
/// it. A length of 2 (the family alone) is `bind`'s ask for a name.
fn readName(addr_ptr: u64, len_arg: u64) NameRead {
    const len: i32 = @bitCast(@as(u32, @truncate(len_arg)));
    if (len < 2 or len > 2 + sun_path_max) return .{ .err = .INVAL };
    if (addr_ptr == 0) return .{ .err = .FAULT };
    const bytes = @as([*]const u8, @ptrFromInt(addr_ptr))[0..@intCast(len)];
    if (std.mem.readInt(u16, bytes[0..2], .little) != af_unix) return .{ .err = .INVAL };
    var name: Name = .{};
    const path = bytes[2..];
    // A path ends at its first zero; an abstract name is every byte given.
    const n = if (path.len > 0 and path[0] == 0) path.len else std.mem.indexOfScalar(u8, path, 0) orelse path.len;
    @memcpy(name.bytes[0..n], path[0..n]);
    name.len = @intCast(n);
    return .{ .name = name };
}

/// Writes a name for `getsockname`, `getpeername` or `accept`: as much as
/// the length allows, and the length it has (a path with its terminating
/// zero).
fn writeName(name: *const Name, addr_ptr: u64, len_ptr: u64) u64 {
    if (addr_ptr == 0 or len_ptr == 0) return fail(.FAULT);
    const len: *align(1) u32 = @ptrFromInt(len_ptr);
    if (@as(i32, @bitCast(len.*)) < 0) return fail(.INVAL);
    var full: [2 + sun_path_max + 1]u8 = undefined;
    std.mem.writeInt(u16, full[0..2], af_unix, .little);
    @memcpy(full[2..][0..name.len], name.slice());
    var size: usize = 2 + @as(usize, name.len);
    if (name.len > 0 and !name.abstract()) {
        full[size] = 0;
        size += 1;
    }
    const n = @min(len.*, size);
    @memcpy(@as([*]u8, @ptrFromInt(addr_ptr))[0..n], full[0..n]);
    len.* = @intCast(size);
    return 0;
}

/// Every descriptor of the socket `slot` is one of: they share its name.
fn nameAll(slot: *const Slot, name: Name) void {
    for (&slots) |*other| {
        if (other.kind != .unix or other.description != slot.description) continue;
        other.name = name;
        other.owns_name = true;
    }
}

/// An abstract name some socket of the node owns.
fn abstractTaken(node: u16, name: *const Name) bool {
    for (&slots) |*other| {
        if (other.owns_name and other.node == node and std.mem.eql(u8, other.name.slice(), name.slice())) return true;
    }
    return false;
}

const Reached = union(enum) { slot: usize, err: E, foreign };

/// The listener a `connect` to `name` reaches: a slot of one of its
/// descriptors, or the error.
fn findListener(s: *Sim, name: *const Name) Reached {
    const node = s.currentNode();
    var inode: ?vfs_mod.InodeId = null;
    if (!name.abstract()) {
        switch (sysemu.socketFileInode(s, name.slice())) {
            .inode => |i| inode = i,
            .err => |e| return .{ .err = e },
            .foreign => return .foreign,
        }
    }
    for (&slots, 0..) |*slot, i| {
        if (slot.kind != .unix or slot.node != node) continue;
        const u = &unixes[slot.object];
        if (!u.listening) continue;
        const reached = if (inode) |ino| u.inode == ino else std.mem.eql(u8, slot.name.slice(), name.slice());
        if (reached) return .{ .slot = i };
    }
    return .{ .err = .CONNREFUSED };
}

fn unixBind(s: *Sim, slot: *Slot, addr_ptr: u64, len: u64) ?u64 {
    var name = switch (readName(addr_ptr, len)) {
        .name => |n| n,
        .err => |e| return fail(e),
    };
    // The family alone, for a socket with a name already: nothing to do,
    // as Linux's.
    if (name.len == 0 and slot.name.len != 0) return 0;
    if (slot.name.len != 0) return fail(.INVAL);
    const node = s.currentNode();
    if (name.len == 0) {
        // The family alone: an abstract name of five hex digits, the next
        // one free, as Linux gives.
        name.bytes[0] = 0;
        name.len = 6;
        while (true) {
            autobinds +%= 1;
            _ = std.fmt.bufPrint(name.bytes[1..6], "{x:0>5}", .{autobinds & 0xfffff}) catch unreachable;
            if (!abstractTaken(node, &name)) break;
        }
    }
    if (name.abstract()) {
        if (abstractTaken(node, &name)) return fail(.ADDRINUSE);
    } else {
        const gen = slot.gen;
        const inode = switch (sysemu.makeSocketFile(s, name.slice())) {
            .inode => |i| i,
            .err => |e| return fail(e),
            .foreign => return null,
        };
        // Making the file is a scheduling point: the socket may have been
        // closed, or named through a duplicate, meanwhile.
        if (slot.gen != gen or slot.kind != .unix) return fail(.BADF);
        if (slot.name.len != 0) return fail(.INVAL);
        unixes[slot.object].inode = inode;
        unixes[slot.object].node = node;
    }
    nameAll(slot, name);
    return 0;
}

fn unixListen(s: *Sim, slot: *Slot, backlog_arg: u64) u64 {
    if (slot.name.len == 0) return fail(.INVAL);
    const u = &unixes[slot.object];
    const backlog: i32 = @bitCast(@as(u32, @truncate(backlog_arg)));
    // As Linux's: a negative backlog, taken unsigned, is the most.
    u.backlog = if (backlog < 0) std.math.maxInt(u32) else @intCast(backlog);
    u.listening = true;
    s.wakeNetwork();
    return 0;
}

fn unixConnect(s: *Sim, slot: *Slot, addr_ptr: u64, len: u64) ?u64 {
    const name = switch (readName(addr_ptr, len)) {
        .name => |n| n,
        .err => |e| return fail(e),
    };
    if (name.len == 0) return fail(.INVAL);
    const gen = slot.gen;
    const deadline = deadlineOf(s, slot.send_timeout);
    // Linux's queue is full once it holds more than the backlog.
    const listener = while (true) {
        // Looking the path up is a scheduling point, as is a wait: the
        // socket may have been closed, or connected through a duplicate,
        // meanwhile.
        const found = findListener(s, &name);
        if (slot.gen != gen) return fail(.BADF);
        // As Linux's: the name is looked up before the socket's state.
        const at = switch (found) {
            .slot => |i| i,
            .err => |e| return fail(e),
            .foreign => return null,
        };
        if (slot.kind == .pair) return fail(.ISCONN);
        if (unixes[slot.object].listening) return fail(.INVAL);
        const l = &unixes[slots[at].object];
        if (l.shut) return fail(.CONNREFUSED);
        if (l.len < backlog_cap and l.len <= l.backlog) break at;
        // Linux's queue would have room: only this table is full.
        if (l.len <= l.backlog) s.limitHit(.sys_unix_backlog, s.currentNode());
        if (noWait(s, slot)) return fail(.AGAIN);
        if (deadline) |d| if (s.now_ns >= d) return fail(.AGAIN);
        if (!wait(s, deadline)) return fail(.INTR);
    };
    const to_server = freePipe(s, 0) orelse return fail(.MFILE);
    const to_client = freePipe(s, to_server + 1) orelse return fail(.MFILE);
    _ = pipeBytes(to_client) orelse return fail(.NFILE);
    // Every descriptor of the client becomes one of the connection.
    var holders: u8 = 0;
    for (&slots) |*other| {
        if (other.kind == .unix and other.description == slot.description) holders += 1;
    }
    pipes[to_server] = .{ .used = true, .readers = 1, .writers = holders };
    pipes[to_client] = .{ .used = true, .readers = holders, .writers = 1 };
    const l = &unixes[slots[listener].object];
    l.pending[l.len] = .{ .reads = @intCast(to_server), .writes = @intCast(to_client), .peer = slot.name };
    l.len += 1;
    const peer = slots[listener].name;
    const mine = slot.object;
    const description = slot.description;
    for (&slots) |*other| {
        if (other.kind != .unix or other.description != description) continue;
        other.kind = .pair;
        other.object = @intCast(to_client);
        other.out = @intCast(to_server);
        other.peer = peer;
    }
    unixes[mine] = .{};
    touchedListener(slots[listener].object);
    s.wakeNetwork();
    return 0;
}

/// A connection came to the listener `index`: an edge for whoever
/// watches any of its descriptors.
fn touchedListener(index: usize) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .unix and slot.object == index) touched(fdOf(i));
    }
}

fn unixAccept(s: *Sim, slot: *Slot, addr_ptr: u64, len_ptr: u64, flags: u32) u64 {
    if (flags & ~@as(u32, o_nonblock | o_cloexec) != 0) return fail(.INVAL);
    if (!unixes[slot.object].listening) return fail(.INVAL);
    // Linux takes the connection and loses it; this says so first.
    if (addr_ptr != 0 and len_ptr == 0) return fail(.FAULT);
    const gen = slot.gen;
    const deadline = deadlineOf(s, slot.recv_timeout);
    while (unixes[slot.object].len == 0) {
        if (unixes[slot.object].shut) return fail(.INVAL);
        if (noWait(s, slot)) return fail(.AGAIN);
        if (deadline) |d| if (s.now_ns >= d) return fail(.AGAIN);
        if (!wait(s, deadline)) return fail(.INTR);
        if (slot.gen != gen) return fail(.BADF);
    }
    const u = &unixes[slot.object];
    const i = take(s, .pair) orelse return fail(.MFILE);
    const p = u.pending[0];
    std.mem.copyForwards(Pending, u.pending[0 .. u.len - 1], u.pending[1..u.len]);
    u.len -= 1;
    slots[i].object = p.reads;
    slots[i].out = p.writes;
    slots[i].nonblock = flags & o_nonblock != 0;
    slots[i].name = slot.name;
    slots[i].peer = p.peer;
    // The connection is taken whatever becomes of the address.
    if (addr_ptr != 0) _ = writeName(&p.peer, addr_ptr, len_ptr);
    s.wakeNetwork();
    return @intCast(fdOf(i));
}

/// `shutdown` of a socket that is not connected: Linux's looks at no
/// state and says 0. Of a listener, for reading, it ends the connections
/// it takes: a waiting `accept` fails with `EINVAL`, a `connect` is
/// refused.
fn unixShutdown(s: *Sim, slot: *Slot, how: u64) u64 {
    if (how > 2) return fail(.INVAL);
    const u = &unixes[slot.object];
    if (how != 1) u.shut = true;
    s.wakeNetwork();
    return 0;
}

/// The socket calls on a Unix-domain socket that is not connected.
fn onUnix(s: *Sim, slot: *Slot, number: u64, a: *const [6]u64) ?u64 {
    return switch (number) {
        49 => unixBind(s, slot, a[1], a[2]),
        50 => unixListen(s, slot, a[1]),
        42 => unixConnect(s, slot, a[1], a[2]),
        43 => unixAccept(s, slot, a[1], a[2], 0),
        288 => unixAccept(s, slot, a[1], a[2], @truncate(a[3])),
        51 => writeName(&slot.name, a[1], a[2]), // getsockname
        52 => fail(.NOTCONN), // getpeername
        48 => unixShutdown(s, slot, a[1]),
        // A destination named on a stream socket is not supported;
        // without one there is no peer.
        44 => if (a[4] != 0) fail(.OPNOTSUPP) else fail(.NOTCONN), // sendto
        46 => blk: { // sendmsg
            if (a[1] == 0) break :blk fail(.FAULT);
            const msg: *align(1) const sysnet.Msghdr = @ptrFromInt(a[1]);
            break :blk if (msg.name != 0 and msg.namelen != 0) fail(.OPNOTSUPP) else fail(.NOTCONN);
        },
        45, 47 => fail(.INVAL), // recvfrom, recvmsg
        54, 55 => socketOption(slot, number, a),
        else => unreachable,
    };
}

// --- eventfd --------------------------------------------------------------------

const efd_semaphore = 1;
const counter_max = std.math.maxInt(u64) - 1;

fn eventfd(s: *Sim, initial: u64, flags: u32) ?u64 {
    if (flags & ~@as(u32, efd_semaphore | o_nonblock | o_cloexec) != 0) return fail(.INVAL);
    const index = for (&counters, 0..) |*c, n| {
        if (c.holders == 0) break n;
    } else {
        // As many as descriptors: they are what is full.
        s.limitHit(.sys_descriptors, s.currentNode());
        return fail(.MFILE);
    };
    const i = take(s, .eventfd) orelse return fail(.MFILE);
    slots[i].object = @intCast(index);
    counters[index] = .{ .holders = 1, .value = @as(u32, @truncate(initial)) };
    slots[i].semaphore = flags & efd_semaphore != 0;
    slots[i].nonblock = flags & o_nonblock != 0;
    return @intCast(fdOf(i));
}

fn eventRead(s: *Sim, slot: *Slot, buf: []u8) u64 {
    if (buf.len < 8) return fail(.INVAL);
    const gen = slot.gen;
    const counter = &counters[slot.object].value;
    while (counter.* == 0) {
        if (noWait(s, slot)) return fail(.AGAIN);
        if (!wait(s, null)) return fail(.INTR);
        if (slot.gen != gen) return fail(.BADF);
    }
    const value: u64 = if (slot.semaphore) 1 else counter.*;
    counter.* -= value;
    std.mem.writeInt(u64, buf[0..8], value, .little);
    touchedCounter(slot.object);
    s.wakeNetwork();
    return 8;
}

fn eventWrite(s: *Sim, slot: *Slot, buf: []const u8) u64 {
    if (buf.len < 8) return fail(.INVAL);
    const value = std.mem.readInt(u64, buf[0..8], .little);
    if (value == std.math.maxInt(u64)) return fail(.INVAL);
    const gen = slot.gen;
    const counter = &counters[slot.object].value;
    while (value > counter_max - counter.*) {
        if (noWait(s, slot)) return fail(.AGAIN);
        if (!wait(s, null)) return fail(.INTR);
        if (slot.gen != gen) return fail(.BADF);
    }
    counter.* += value;
    touchedCounter(slot.object);
    s.wakeNetwork();
    return 8;
}

// --- timerfd --------------------------------------------------------------------

const tfd_timer_abstime = 1;
const tfd_timer_cancel_on_set = 2;

fn timerfdCreate(s: *Sim, clock: u32, flags: u32) ?u64 {
    // CLOCK_REALTIME, CLOCK_MONOTONIC, CLOCK_BOOTTIME; the two alarm
    // clocks need a capability the program does not have.
    const known = clock == 0 or clock == 1 or clock == 7 or clock == 8 or clock == 9;
    if (!known or flags & ~@as(u32, o_nonblock | o_cloexec) != 0) return fail(.INVAL);
    if (clock == 8 or clock == 9) return fail(.PERM);
    const index = for (&timers, 0..) |*t, n| {
        if (t.holders == 0) break n;
    } else {
        // As many as descriptors: they are what is full.
        s.limitHit(.sys_descriptors, s.currentNode());
        return fail(.MFILE);
    };
    const i = take(s, .timerfd) orelse return fail(.MFILE);
    slots[i].object = @intCast(index);
    slots[i].nonblock = flags & o_nonblock != 0;
    timers[index] = .{ .holders = 1, .clock = clock };
    return @intCast(fdOf(i));
}

/// A `struct timespec`'s nanoseconds, or null for one Linux refuses.
pub fn specNs(sec: i64, nsec: i64) ?u64 {
    if (sec < 0 or nsec < 0 or nsec >= std.time.ns_per_s) return null;
    return @as(u64, @intCast(sec)) *| std.time.ns_per_s +| @as(u64, @intCast(nsec));
}

/// Writes a timer's `struct itimerspec`: its interval, and the time on
/// its clock to its next expiry (0 while disarmed). Its clock reads
/// `clock_now`, which `settle` gave.
pub fn writeSpec(t: *const Timer, clock_now: i128, out_ptr: u64) void {
    const left: u64 = if (t.next) |next| @intCast(@min(next - clock_now, std.math.maxInt(i64))) else 0;
    const out: *align(1) [4]i64 = @ptrFromInt(out_ptr);
    out.* = .{
        @intCast(t.interval_ns / std.time.ns_per_s), @intCast(t.interval_ns % std.time.ns_per_s),
        @intCast(left / std.time.ns_per_s),          @intCast(left % std.time.ns_per_s),
    };
}

fn timerfdSettime(s: *Sim, slot: *Slot, flags: u32, new_ptr: u64, old_ptr: u64) u64 {
    if (slot.kind != .timerfd) return fail(.INVAL);
    if (flags & ~@as(u32, tfd_timer_abstime | tfd_timer_cancel_on_set) != 0) return fail(.INVAL);
    if (new_ptr == 0) return fail(.FAULT);
    const new: *align(1) const [4]i64 = @ptrFromInt(new_ptr);
    const interval = specNs(new[0], new[1]) orelse return fail(.INVAL);
    const value = specNs(new[2], new[3]) orelse return fail(.INVAL);
    const t = &timers[slot.object];
    const now = t.settle(s);
    if (old_ptr != 0) writeSpec(t, now, old_ptr);
    t.ticks = 0;
    t.since = 0;
    t.interval_ns = interval;
    t.next = if (value == 0) null else if (flags & tfd_timer_abstime == 0) now + value else @as(i128, value);
    // An absolute time already past: the expiries it missed count at
    // once, as Linux's do.
    _ = t.settle(s);
    touchedTimer(slot.object);
    s.wakeNetwork();
    return 0;
}

fn timerfdGettime(s: *Sim, slot: *Slot, out_ptr: u64) u64 {
    if (slot.kind != .timerfd) return fail(.INVAL);
    if (out_ptr == 0) return fail(.FAULT);
    const t = &timers[slot.object];
    writeSpec(t, t.settle(s), out_ptr);
    return 0;
}

/// A read: how many times the timer expired since the last, as 8 bytes;
/// it waits for the next expiry when there was none.
fn timerRead(s: *Sim, slot: *Slot, buf: []u8) u64 {
    if (buf.len < 8) return fail(.INVAL);
    const gen = slot.gen;
    const t = &timers[slot.object];
    while (true) {
        const now = t.settle(s);
        if (t.ticks > 0) break;
        if (noWait(s, slot)) return fail(.AGAIN);
        // Until it is due, or another task sets it.
        if (!wait(s, t.due(s, now))) return fail(.INTR);
        if (slot.gen != gen) return fail(.BADF);
    }
    std.mem.writeInt(u64, buf[0..8], t.ticks, .little);
    t.ticks = 0;
    t.since = 0;
    touchedTimer(slot.object);
    return 8;
}

fn inotifyInit(s: *Sim, flags: u32) ?u64 {
    if (flags & ~@as(u32, o_nonblock | o_cloexec) != 0) return fail(.INVAL);
    const i = take(s, .inotify) orelse return fail(.MFILE);
    const index = sysnotify.create(s) orelse {
        slots[i] = .{};
        return fail(.MFILE);
    };
    slots[i].object = index;
    slots[i].nonblock = flags & o_nonblock != 0;
    return @intCast(fdOf(i));
}

fn inotifyAdd(s: *Sim, slot: *Slot, path_ptr: u64, mask: u32) ?u64 {
    if (sysnotify.contradicts(mask)) return fail(.INVAL);
    if (slot.kind != .inotify) return fail(.INVAL);
    const ino = switch (sysemu.inodeAt(s, path_ptr, sysnotify.follows(mask), sysnotify.onlyDir(mask))) {
        .inode => |ino| ino,
        .err => |e| return fail(e),
        .foreign => return null,
    };
    const wd = sysnotify.add(s, slot.object, ino, mask) catch |err| return fail(switch (err) {
        error.Exists => .EXIST,
        error.NoRoom => .NOSPC,
    });
    return @intCast(wd);
}

/// A read: whole events, as many as fit; it waits for the first.
fn inotifyRead(s: *Sim, slot: *Slot, buf: []u8) u64 {
    const gen = slot.gen;
    while (true) {
        const n = sysnotify.take(slot.object, buf) orelse return fail(.INVAL);
        if (n > 0) return n;
        if (noWait(s, slot)) return fail(.AGAIN);
        if (!wait(s, null)) return fail(.INTR);
        if (slot.gen != gen) return fail(.BADF);
    }
}

/// An instance has another event: an edge for whoever watches it.
pub fn notifyChanged(index: u8) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .inotify and slot.object == index) touched(fdOf(i));
    }
}

const signalfd_bytes = 128;

/// `signalfd4`: a new descriptor, or (`fd` not -1) other signals for one.
fn signalfd(s: *Sim, fd: i32, mask_ptr: u64, size: u64, flags: u32) ?u64 {
    if (size != 8) return fail(.INVAL);
    if (mask_ptr == 0) return fail(.FAULT);
    if (flags & ~@as(u32, o_nonblock | o_cloexec) != 0) return fail(.INVAL);
    const mask = @as(*align(1) const u64, @ptrFromInt(mask_ptr)).* & ~@as(u64, 1 << 8 | 1 << 18); // not KILL, not STOP
    if (fd != -1) {
        if (!isFd(fd)) return switch (sysemu.descriptorKind(s, fd)) {
            .real => null,
            .closed => fail(.BADF),
            .file, .pollable => fail(.INVAL),
        };
        const slot = slotOf(fd) orelse return fail(.BADF);
        if (slot.kind != .signalfd) return fail(.INVAL);
        signal_sets[slot.object].mask = mask;
        s.wakeNetwork();
        return @as(u32, @bitCast(fd));
    }
    const index = for (&signal_sets, 0..) |*x, n| {
        if (x.holders == 0) break n;
    } else {
        s.limitHit(.sys_descriptors, s.currentNode());
        return fail(.MFILE);
    };
    const i = take(s, .signalfd) orelse return fail(.MFILE);
    slots[i].object = @intCast(index);
    slots[i].nonblock = flags & o_nonblock != 0;
    signal_sets[index] = .{ .holders = 1, .mask = mask };
    signal_sets_used += 1;
    return @intCast(fdOf(i));
}

/// A read: each signal of the set that waits for the reader's thread or
/// process, as a `struct signalfd_siginfo`; it waits for the first.
fn signalRead(s: *Sim, slot: *Slot, buf: []u8) u64 {
    if (buf.len < signalfd_bytes) return fail(.INVAL);
    const gen = slot.gen;
    var done: usize = 0;
    while (done + signalfd_bytes <= buf.len) {
        const info = syssignal.takeFrom(s, signal_sets[slot.object].mask) orelse {
            if (done > 0) break;
            if (noWait(s, slot)) return fail(.AGAIN);
            if (!wait(s, null)) return fail(.INTR);
            if (slot.gen != gen) return fail(.BADF);
            continue;
        };
        const out = buf[done..][0..signalfd_bytes];
        @memset(out, 0);
        std.mem.writeInt(i32, out[0..4], info.signo, .little);
        std.mem.writeInt(i32, out[4..8], info.errno, .little);
        std.mem.writeInt(i32, out[8..12], info.code, .little);
        const value: u32 = @truncate(info.value);
        if (info.code == -2) { // SI_TIMER
            std.mem.writeInt(i32, out[24..28], info.pid, .little);
            std.mem.writeInt(u32, out[32..36], info.uid, .little);
        } else {
            std.mem.writeInt(i32, out[12..16], info.pid, .little);
            std.mem.writeInt(u32, out[16..20], info.uid, .little);
        }
        // How a child ended, or what was sent along.
        if (info.signo == 17 and info.code > 0) std.mem.writeInt(u32, out[40..44], value, .little) else if (info.code < 0 and info.code != -6) {
            std.mem.writeInt(u32, out[44..48], value, .little);
            std.mem.writeInt(u64, out[48..56], info.value, .little);
        }
        done += signalfd_bytes;
    }
    return done;
}

/// When, in the simulator's time, the next armed timer of the run that
/// is not yet due expires: a wait for readiness (`poll`, `epoll_wait`)
/// wakes then.
pub fn nextTimerAfter(s: *Sim) ?u64 {
    var best: ?u64 = null;
    for (&timers) |*t| {
        if (t.holders == 0) continue;
        const next = t.next orelse continue;
        const now = t.clockNow(s);
        if (next <= now) continue;
        const at = t.due(s, now).?;
        best = if (best) |b| @min(b, at) else at;
    }
    return best;
}

/// The expiries ever of the timer `fd` is for; null for another kind.
fn timerExpiries(fd: i32) ?u64 {
    const slot = slotOf(fd) orelse return null;
    return if (slot.kind == .timerfd) timers[slot.object].expiries else null;
}

// --- read, write and the rest -----------------------------------------------------

/// `dontwait` is `MSG_DONTWAIT`, which only a pair is given.
fn read(s: *Sim, slot: *Slot, buf: []u8, dontwait: bool) u64 {
    return switch (slot.kind) {
        .pipe_read => pipeRead(s, slot, buf, .{}),
        .pair => pipeRead(s, slot, buf, .{ .dontwait = dontwait }),
        .eventfd => eventRead(s, slot, buf),
        .timerfd => timerRead(s, slot, buf),
        .signalfd => signalRead(s, slot, buf),
        .inotify => inotifyRead(s, slot, buf),
        .unix => fail(.INVAL), // not connected
        .pipe_write => fail(.BADF),
        .epoll, .uring => fail(.INVAL),
        .text => textRead(s, slot, buf, null),
        .free => unreachable,
    };
}

fn write(s: *Sim, slot: *Slot, buf: []const u8, dontwait: bool) u64 {
    return switch (slot.kind) {
        .pipe_write => fifoWrite(s, slot, &.{.{ .base = @intFromPtr(buf.ptr), .len = buf.len }}),
        .pair => pairWrite(s, slot, buf, dontwait),
        .eventfd => eventWrite(s, slot, buf),
        .pipe_read, .text, .inotify => fail(.BADF),
        .epoll, .timerfd, .signalfd, .uring => fail(.INVAL),
        .unix => fail(.NOTCONN),
        .free => unreachable,
    };
}

const Iovec = extern struct { base: u64, len: u64 };

/// `readv`: vector by vector, stopping at the first that is short, and
/// not waiting after the first. `writev`: a pipe's is one write
/// (`fifoWrite`), a counter's a write for each vector. To a pair, up to
/// 4096 bytes in all go in together; a longer one goes vector by vector,
/// each waiting for room unless the descriptor is non-blocking
/// or the call said not to wait (`dontwait`: a pair's `MSG_DONTWAIT`).
fn vectors(s: *Sim, slot: *Slot, iov_ptr: u64, count: u64, comptime direction: enum { read, write }, dontwait: bool) u64 {
    // What cannot be read or written at all says so before its vectors
    // are looked at.
    if (slot.kind == .epoll or slot.kind == .uring or ((slot.kind == .timerfd or slot.kind == .signalfd) and direction == .write)) return fail(.INVAL);
    if (slot.kind == if (direction == .read) Kind.pipe_write else .pipe_read) return fail(.BADF);
    if (slot.kind == .inotify and direction == .write) return fail(.BADF);
    if (count > 1024) return fail(.INVAL);
    if (count > 0 and iov_ptr == 0) return fail(.FAULT);
    const iov: []align(1) const Iovec = if (count == 0) &.{} else @as([*]align(1) const Iovec, @ptrFromInt(iov_ptr))[0..count];
    const gen = slot.gen;
    if (direction == .write and slot.kind == .pipe_write) return fifoWrite(s, slot, iov);
    if (direction == .write) {
        var all: u64 = 0;
        for (iov) |v| all +|= v.len;
        if (all == 0 and slot.kind == .pair) return 0;
        // Not a counter's: Linux writes each of its vectors by itself.
        if (all <= pipe_atomic_bytes and slot.kind != .eventfd) {
            var joined: [pipe_atomic_bytes]u8 = undefined;
            var at: usize = 0;
            for (iov) |v| {
                const buf = userBytes(v.base, v.len) orelse return fail(.FAULT);
                @memcpy(joined[at..][0..buf.len], buf);
                at += buf.len;
            }
            return write(s, slot, joined[0..at], dontwait);
        }
    }
    // A pair's `readv` is a `recvmsg` with no room for descriptors: it
    // stops at a message that holds some, and closes them.
    if (direction == .read and slot.kind == .pair) {
        var taken: ?*Rights = null;
        const rc = readVectors(s, slot, iov_ptr, count, .{ .dontwait = dontwait }, &taken);
        if (taken) |r| dropRights(s, r);
        return rc;
    }
    if (direction == .read and slot.kind == .signalfd) {
        var all: u64 = 0;
        for (iov) |v| all +|= v.len;
        var infos: [16 * signalfd_bytes]u8 = undefined;
        const rc = read(s, slot, infos[0..@min(all, infos.len)], dontwait);
        if (@as(i64, @bitCast(rc)) < 0) return rc;
        var at: usize = 0;
        for (iov) |v| {
            const n = @min(v.len, rc - at);
            if (n > 0) @memcpy(@as([*]u8, @ptrFromInt(v.base))[0..n], infos[at..][0..n]);
            at += n;
        }
        return rc;
    }
    // A counter's or a timer's 8 bytes go over the vectors as they come,
    // as Linux's: it is their sum that must be 8.
    if (direction == .read and (slot.kind == .eventfd or slot.kind == .timerfd)) {
        var all: u64 = 0;
        for (iov) |v| all +|= v.len;
        if (all == 0) return 0;
        var value: [8]u8 = undefined;
        const rc = read(s, slot, value[0..@min(all, 8)], dontwait);
        if (@as(i64, @bitCast(rc)) < 0) return rc;
        var at: usize = 0;
        for (iov) |v| {
            const n = @min(v.len, 8 - at);
            if (n == 0) continue;
            const buf = userBytes(v.base, n) orelse return fail(.FAULT);
            @memcpy(buf, value[at..][0..n]);
            at += n;
        }
        return rc;
    }
    var total: u64 = 0;
    for (iov) |v| {
        const buf = userBytes(v.base, v.len) orelse return if (total > 0) total else fail(.FAULT);
        if (buf.len == 0) continue;
        // After the first vector a read does not wait. Only then is the
        // flag put back: a call that waited may come back to a flag that
        // another task changed through a duplicate.
        const forced = direction == .read and total > 0 and !slot.nonblock;
        if (forced) slot.nonblock = true;
        const rc = if (direction == .read) read(s, slot, buf, dontwait) else write(s, slot, buf, dontwait);
        if (slot.gen != gen) return if (total > 0) total else rc;
        if (forced) slot.nonblock = false;
        if (@as(i64, @bitCast(rc)) < 0) return if (total > 0) total else rc;
        total += rc;
        if (rc < buf.len) break;
    }
    return total;
}

/// The kind, and nothing else: `st_mode` of a zeroed `struct stat`.
fn fstat(slot: *const Slot, out_ptr: u64) u64 {
    if (out_ptr == 0) return fail(.FAULT);
    const out: *[144]u8 = @ptrFromInt(out_ptr);
    out.* = @splat(0);
    const mode: u32 = switch (slot.kind) {
        .pipe_read, .pipe_write => 0o010600, // S_IFIFO
        .pair, .unix => 0o140777, // S_IFSOCK
        .text => sysemu.procMode(texts[slot.object].which), // S_IFREG, with no size
        else => 0o600, // an anonymous inode
    };
    std.mem.writeInt(u32, out[24..28], mode, .little);
    // A `/proc` file's inode is its own: two of them are not one file.
    if (slot.kind == .text) std.mem.writeInt(u64, out[8..16], 0xF000_0000 + @as(u64, texts[slot.object].which), .little);
    std.mem.writeInt(u64, out[16..24], 1, .little); // st_nlink
    std.mem.writeInt(u64, out[56..64], 4096, .little); // st_blksize
    return 0;
}

/// `dup`: another descriptor for what `slot` is one for.
fn duplicate(s: *Sim, slot: *Slot) u64 {
    const from = slot.*;
    const i = takeAny(s, from.kind) orelse return fail(.MFILE);
    slots[i].nonblock = from.nonblock;
    slots[i].semaphore = from.semaphore;
    slots[i].object = from.object;
    slots[i].out = from.out;
    slots[i].description = from.description;
    slots[i].recv_timeout = from.recv_timeout;
    slots[i].send_timeout = from.send_timeout;
    slots[i].name = from.name;
    slots[i].peer = from.peer;
    slots[i].owns_name = from.owns_name;
    switch (from.kind) {
        .free => unreachable,
        .pipe_read => pipes[from.object].readers += 1,
        .pipe_write => pipes[from.object].writers += 1,
        .pair => {
            pipes[from.object].readers += 1;
            pipes[from.out].writers += 1;
        },
        .eventfd => counters[from.object].holders += 1,
        .timerfd => timers[from.object].holders += 1,
        .unix => unixes[from.object].holders += 1,
        .epoll => epolls[from.object].holders += 1,
        .text => texts[from.object].holders += 1,
        .signalfd => signal_sets[from.object].holders += 1,
        .uring => sysuring.duplicated(from.object),
        .inotify => sysnotify.duplicated(from.object),
    }
    return @intCast(fdOf(i));
}

/// `O_NONBLOCK` is the open file description's: every duplicate has it.
fn setNonblock(slot: *Slot, on: bool) void {
    const description = slot.description;
    for (&slots) |*other| {
        if (other.kind != .free and other.description == description) other.nonblock = on;
    }
}

fn fcntl(s: *Sim, slot: *Slot, cmd: u32, arg: u64) ?u64 {
    return switch (cmd) {
        0, 1030 => duplicate(s, slot), // F_DUPFD, F_DUPFD_CLOEXEC
        1 => 0, // F_GETFD
        2 => 0, // F_SETFD
        3 => blk: { // F_GETFL
            const access: u64 = switch (slot.kind) {
                .pipe_read, .text, .inotify => 0,
                .pipe_write => 1,
                else => 2,
            };
            break :blk access | (if (slot.nonblock) @as(u64, o_nonblock) else 0);
        },
        4 => blk: { // F_SETFL: only O_NONBLOCK changes anything
            setNonblock(slot, arg & o_nonblock != 0);
            break :blk 0;
        },
        1032 => if (slot.kind == .pipe_read or slot.kind == .pipe_write) pipe_bytes else fail(.BADF), // F_GETPIPE_SZ
        else => null,
    };
}

fn ioctl(s: *Sim, slot: *Slot, request: u32, arg: u64) ?u64 {
    if (slot.kind == .text) return switch (request) {
        0x5401, 0x802C542A, 0x5413 => fail(.NOTTY), // not a terminal
        0x541B => blk: { // FIONREAD: what is left of the text
            if (arg == 0) break :blk fail(.FAULT);
            const t = &texts[slot.object];
            @as(*align(1) i32, @ptrFromInt(arg)).* = @intCast(if (t.pos >= t.len) 0 else t.len - t.pos);
            break :blk 0;
        },
        0x5421 => blk: { // FIONBIO
            if (arg == 0) break :blk fail(.FAULT);
            setNonblock(slot, @as(*align(1) const i32, @ptrFromInt(arg)).* != 0);
            break :blk 0;
        },
        else => null,
    };
    switch (request) {
        0x40085400 => { // TFD_IOC_SET_TICKS
            if (slot.kind != .timerfd) return null;
            if (arg == 0) return fail(.FAULT);
            const ticks = @as(*align(1) const u64, @ptrFromInt(arg)).*;
            if (ticks == 0) return fail(.INVAL);
            const t = &timers[slot.object];
            // Linux's timer counts its first expiry since the last read as
            // it fires and stops; the count set replaces that one, and the
            // read adds the periods since, which the timer here counted
            // as they passed (`since`).
            _ = t.settle(s);
            t.ticks = ticks +| (t.since -| 1);
            touchedTimer(slot.object);
            s.wakeNetwork();
            return 0;
        },
        0x5421 => { // FIONBIO
            if (arg == 0) return fail(.FAULT);
            setNonblock(slot, @as(*align(1) const i32, @ptrFromInt(arg)).* != 0);
            return 0;
        },
        0x541B => { // FIONREAD
            // Not connected: nothing to read; a listener: EINVAL, as Linux.
            if (slot.kind == .unix) {
                if (unixes[slot.object].listening) return fail(.INVAL);
                if (arg == 0) return fail(.FAULT);
                @as(*align(1) i32, @ptrFromInt(arg)).* = 0;
                return 0;
            }
            if (slot.kind == .inotify) {
                if (arg == 0) return fail(.FAULT);
                @as(*align(1) i32, @ptrFromInt(arg)).* = @intCast(sysnotify.pending(slot.object));
                return 0;
            }
            if (slot.kind != .pipe_read and slot.kind != .pipe_write and slot.kind != .pair) return fail(.NOTTY);
            if (arg == 0) return fail(.FAULT);
            @as(*align(1) i32, @ptrFromInt(arg)).* = @intCast(pipes[slot.object].len);
            return 0;
        },
        else => return null,
    }
}

// --- readiness -------------------------------------------------------------------

pub const poll_in = 0x1;
pub const poll_pri = 0x2;
pub const poll_out = 0x4;
pub const poll_err = 0x8;
pub const poll_hup = 0x10;
pub const poll_nval = 0x20;
pub const rdnorm = 0x40;
pub const wrnorm = 0x100;
pub const poll_rdhup = 0x2000;

/// The events one of these descriptors has now, as `poll` names them.
pub fn pollMask(s: *Sim, fd: i32) u16 {
    const slot = slotOf(fd) orelse return poll_nval;
    var m: u16 = 0;
    switch (slot.kind) {
        .free => unreachable,
        .pipe_read => {
            const p = &pipes[slot.object];
            if (p.len > 0) m |= poll_in | rdnorm;
            if (p.writers == 0) m |= poll_hup;
        },
        .pipe_write => {
            const p = &pipes[slot.object];
            // Writable while it has a page free, whoever reads it.
            if (p.readers == 0) m |= poll_err;
            if (!p.pagesFull()) m |= poll_out | wrnorm;
        },
        .pair => {
            const in = &pipes[slot.object];
            const out = &pipes[slot.out];
            const in_over = in.writers == 0 or in.shut;
            const out_over = out.readers == 0 or out.shut;
            // The end of what there is to read is readable, as Linux's.
            if (in.len > 0 or in_over) m |= poll_in | rdnorm;
            if (in_over) m |= poll_rdhup;
            if (in_over and out_over) m |= poll_hup;
            if (in.err != 0) m |= poll_err;
            // Writable while no more than a quarter is in use, as
            // Linux's, or when a write would fail at once.
            if (out_over or out.len * 4 <= pipe_bytes) m |= poll_out | wrnorm;
        },
        .eventfd => {
            const value = counters[slot.object].value;
            // These two alone, as Linux's: no `POLLRDNORM`, no `POLLWRNORM`.
            if (value > 0) m |= poll_in;
            if (value < counter_max) m |= poll_out;
        },
        .timerfd => {
            const t = &timers[slot.object];
            _ = t.settle(s);
            if (t.ticks > 0) m |= poll_in;
        },
        // Listening: a connection to accept. Otherwise, as Linux's, an
        // unconnected stream socket is writable and hung up.
        .unix => {
            const u = &unixes[slot.object];
            if (u.listening) {
                if (u.len > 0) m |= poll_in | rdnorm;
            } else m |= poll_out | wrnorm | poll_hup;
        },
        // An epoll set inside a `poll` is not emulated: the caller makes
        // the call a stray before asking.
        .epoll => m |= poll_nval,
        .text => m |= poll_in | rdnorm | poll_out | wrnorm, // a regular file's
        .signalfd => if (syssignal.readable(s, signal_sets[slot.object].mask)) {
            m |= poll_in;
        },
        .uring => m |= sysuring.pollMask(slot.object),
        .inotify => if (sysnotify.readable(slot.object)) {
            m |= poll_in | rdnorm;
        },
    }
    return m;
}

/// The ring descriptor `raw`, the program's or the simulator's, is for.
pub fn ringOf(s: *Sim, raw: i32) ?u8 {
    const slot = slotOf(sysemu.internalOf(s, raw)) orelse return null;
    return if (slot.kind == .uring) slot.object else null;
}

/// A descriptor for ring `index`; null with no room for one.
pub fn newRing(s: *Sim, index: u8) ?i32 {
    const i = take(s, .uring) orelse return null;
    slots[i].object = index;
    return fdOf(i);
}

/// A ring has another completion: an edge for whoever watches it.
pub fn ringChanged(index: u8) void {
    if (epoll_count == 0) return;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .uring and slot.object == index) touched(fdOf(i));
    }
}

pub fn isSocket(fd: i32) bool {
    const slot = slotOf(fd) orelse return false;
    return slot.kind == .pair or slot.kind == .unix;
}

pub fn isRing(fd: i32) bool {
    const slot = slotOf(fd) orelse return false;
    return slot.kind == .uring;
}

pub fn isEvent(fd: i32) bool {
    const slot = slotOf(fd) orelse return false;
    return slot.kind == .eventfd;
}

/// One more on an eventfd's counter, from the kernel, which never waits.
pub fn signalEvent(s: *Sim, fd: i32) void {
    const slot = slotOf(fd) orelse return;
    const value = &counters[slot.object].value;
    if (value.* < counter_max) value.* += 1;
    touchedCounter(slot.object);
    s.wakeNetwork();
}

/// What changes with everything that happens on `fd`: how often it has
/// been written, or expired, where that can be told.
pub fn activityOf(fd: i32) u64 {
    const slot = slotOf(fd) orelse return net_changes;
    return switch (slot.kind) {
        .pipe_read, .pair => pipes[slot.object].written,
        .pipe_write => pipes[slot.object].consumed,
        .eventfd => counters[slot.object].value,
        .timerfd => timers[slot.object].expiries,
        .inotify => sysnotify.activity(slot.object),
        else => 0,
    };
}

pub fn isEpoll(fd: i32) bool {
    const slot = slotOf(fd) orelse return false;
    return slot.kind == .epoll;
}

// --- epoll ----------------------------------------------------------------------

const epoll_et: u32 = 1 << 31;
const epoll_oneshot: u32 = 1 << 30;
/// `EPOLLWAKEUP`: accepted, changes nothing here.
const epoll_wakeup: u32 = 1 << 29;
/// `EPOLLEXCLUSIVE`: here too it wakes every set, which Linux may; what it
/// may be combined with is checked.
const epoll_exclusive: u32 = 1 << 28;
const epoll_exclusive_with: u32 = poll_in | poll_out | poll_err | poll_hup | epoll_wakeup | epoll_et | epoll_exclusive;
/// What is always reported, asked for or not.
const epoll_always: u32 = poll_err | poll_hup;

const EpollEvent = extern struct { events: u32 align(1), data: u64 align(1) };

fn epollCreate(s: *Sim, flags: u32) ?u64 {
    if (flags & ~@as(u32, o_cloexec) != 0) return fail(.INVAL);
    const index = for (&epolls, 0..) |*e, i| {
        if (!e.used) break i;
    } else {
        s.limitHit(.sys_epoll_sets, s.currentNode());
        return fail(.MFILE);
    };
    const i = take(s, .epoll) orelse return fail(.MFILE);
    slots[i].object = @intCast(index);
    epolls[index] = .{ .used = true, .holders = 1 };
    epoll_count += 1;
    return @intCast(fdOf(i));
}

fn epollCtl(s: *Sim, slot: *Slot, op: u32, fd: i32, event_ptr: u64) ?u64 {
    // The order of Linux's checks: the event, the target, then the set.
    if (op != 2 and event_ptr == 0) return fail(.FAULT);
    // What may be in a set: a socket, a pipe, an eventfd, a timerfd.
    switch (sysemu.descriptorKind(s, fd)) {
        .real => return null,
        .closed => return fail(.BADF),
        .file => return fail(.PERM),
        .pollable => {},
    }
    if (slot.kind != .epoll) return fail(.INVAL);
    const e = &epolls[slot.object];
    // Itself: Linux says EINVAL. Another set: nesting is not emulated.
    if (slotOf(fd)) |other| if (other.kind == .epoll) return if (other.object == slot.object) fail(.INVAL) else null;
    const at: ?usize = for (e.entries[0..e.len], 0..) |entry, i| {
        if (entry.fd == fd) break i;
    } else null;
    switch (op) {
        1, 3 => { // EPOLL_CTL_ADD, EPOLL_CTL_MOD
            const ev: *const EpollEvent = @ptrFromInt(event_ptr);
            const entry: Entry = .{ .fd = fd, .events = ev.events & ~epoll_wakeup, .data = ev.data };
            // Exclusive: only as it is added, with few other flags, and
            // never changed after.
            if (ev.events & epoll_exclusive != 0 and (op == 3 or ev.events & ~epoll_exclusive_with != 0)) return fail(.INVAL);
            if (op == 1) {
                if (at != null) return fail(.EXIST);
                if (e.len == interest_max) {
                    s.limitHit(.sys_epoll_entries, s.currentNode());
                    return fail(.NOSPC);
                }
                e.entries[e.len] = entry;
                e.len += 1;
            } else {
                const i = at orelse return fail(.NOENT);
                if (e.entries[i].events & epoll_exclusive != 0) return fail(.INVAL);
                e.entries[i] = entry;
            }
            // A waiter sees the new interest.
            s.wakeNetwork();
            return 0;
        },
        2 => { // EPOLL_CTL_DEL
            const i = at orelse return fail(.NOENT);
            e.len -= 1;
            e.entries[i] = e.entries[e.len];
            return 0;
        },
        else => return fail(.INVAL),
    }
}

fn epollWait(s: *Sim, slot: *Slot, events_ptr: u64, max_events: u64, deadline: ?u64) ?u64 {
    if (slot.kind != .epoll) return fail(.INVAL);
    const max: i32 = @bitCast(@as(u32, @truncate(max_events)));
    if (max <= 0) return fail(.INVAL);
    if (events_ptr == 0) return fail(.FAULT);
    const out_events = @as([*]EpollEvent, @ptrFromInt(events_ptr))[0..@intCast(max)];
    const gen = slot.gen;
    const e = &epolls[slot.object];
    while (true) {
        // Something may have arrived on a socket since the last scan: the
        // network changed, or time passed (a delivery is due at a time).
        const maybe_arrived = e.seen_ns != s.now_ns or e.seen_changes != net_changes;
        e.seen_ns = s.now_ns;
        e.seen_changes = net_changes;
        var n: usize = 0;
        const len: usize = e.len;
        const begin: usize = if (len == 0) 0 else e.rotor % len;
        for (0..len) |step| {
            const i = (begin + step) % len;
            const entry = &e.entries[i];
            const mask: u32 = sysemu.descriptorMask(s, entry.fd);
            // What is not ready now is an edge when it next is.
            entry.armed |= ~mask;
            if (maybe_arrived and sysnet.isSocketFd(entry.fd)) entry.armed = ~@as(u32, 0);
            // A timer's expiry is an edge: one since the last scan.
            if (timerExpiries(entry.fd)) |count| {
                if (count != entry.expiries) entry.armed = ~@as(u32, 0);
                entry.expiries = count;
            }
            if (entry.disabled or n == out_events.len) continue;
            const ready = mask & ((entry.events & 0xFFFF) | epoll_always);
            if (ready == 0) continue;
            // One edge, and all that is ready is reported, as Linux's.
            if (entry.events & epoll_et != 0 and ready & entry.armed == 0) continue;
            entry.armed &= ~ready;
            if (entry.events & epoll_oneshot != 0) entry.disabled = true;
            out_events[n] = .{ .events = ready, .data = entry.data };
            n += 1;
            // The next scan begins after the last one reported.
            e.rotor = @intCast((i + 1) % len);
        }
        if (n > 0) return n;
        if (deadline) |d| if (s.now_ns >= d) return 0;
        // Past its time it does not look at signals, unlike `poll`.
        if (syssignal.interrupts(s)) {
            s.setSignaled();
            return fail(.INTR);
        }
        // Wake for the next network event too, a delivery due later, and
        // for the next timer to expire.
        var until = deadline;
        if (s.net.nextEventAfter(s.now_ns)) |t| until = if (until) |d| @min(d, t) else t;
        if (nextTimerAfter(s)) |t| until = if (until) |d| @min(d, t) else t;
        s.waitNetwork(until) catch return fail(.INTR);
        // Closed by another task while this one waited.
        if (slot.gen != gen) return fail(.BADF);
    }
}
