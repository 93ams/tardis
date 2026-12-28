//! `io_uring` in system-call mode (`plan5.md` item 14; revision 221):
//! `io_uring_setup`, `io_uring_enter` and `io_uring_register`, for std's
//! `IoUring`, liburing, or a program's own rings.
//!
//! **The rings are real memory.** A ring's queues are a memory file the
//! program maps with the offsets it expects; the simulator maps it too, and
//! reads and writes it as the kernel does.
//!
//! **A request runs in a task of its own**, a worker, whenever the schedule
//! gives it a turn: `io_uring_enter` returns before it has begun. So
//! requests complete in any order the kernel may complete them in, and
//! none is complete when the submission returns, which on Linux most
//! that need not wait are: a program may rely on neither.
//!
//! **No attempt waits.** A worker makes a request's call as on a
//! descriptor that does not block (`Sim.neverWaits`). If it says `EAGAIN`
//! the request is armed, and tried again once its descriptor is ready, as
//! the kernel does it (`io_arm_poll_handler`), whether or not the
//! descriptor is `O_NONBLOCK`. One task per ring looks after what is armed,
//! the timeouts and the links; it hands that on before it runs a request,
//! when others wait. `FUTEX_WAIT` and `WAITID` wait in their call, each in
//! its worker.
//!
//! **What a request names** it holds, from its submission to its end: a
//! descriptor closed meanwhile stays open for it (`holds`), as do the
//! registered files. Paths, addresses, times and vectors are copied when it
//! is submitted (`IORING_FEAT_SUBMIT_STABLE`).
//!
//! What is there, and what is not, is in docs/threads.md, "io_uring".

const std = @import("std");
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const sysemu = @import("sysemu.zig");
const sysfd = @import("sysfd.zig");
const sysnet = @import("sysnet.zig");
const syscalls = @import("syscalls.zig");
const syssignal = @import("syssignal.zig");
const systhread = @import("systhread.zig");

const E = linux.E;
const Op = linux.IORING_OP;

pub const rings_max = 16;
/// Requests not yet complete, over the run.
pub const requests_max = 1024;
const files_max = 1024;
pub const buffers_max = 1024;
const groups_max = 32;
/// Buffers given with `PROVIDE_BUFFERS` and not yet used, over the run.
const provided_max = 4096;
/// Completions with no room in their ring.
pub const waiting_max = 4096;
const orphans_max = 2048;
const entries_max = 32768;
const none = std.math.maxInt(u16);

const Sqe = extern struct {
    opcode: u8,
    flags: u8,
    ioprio: u16,
    fd: i32,
    off: u64,
    addr: u64,
    len: u32,
    op_flags: u32,
    user_data: u64,
    buf_index: u16,
    personality: u16,
    file_index: u32,
    addr3: u64,
    resv: u64,
};
const Cqe = extern struct { user_data: u64, res: i32, flags: u32 };

const sqe_fixed_file = 1;
const sqe_drain = 2;
const sqe_link = 4;
const sqe_hardlink = 8;
const sqe_buffer_select = 32;
const sqe_skip = 64;

const cqe_buffer = 1;
const cqe_more = 2;
const cqe_nonempty = 4;
const cqe_notif = 8;
const cqe_buf_more = 16;

const setup_iopoll = 1 << 0;
const setup_sqpoll = 1 << 1;
const setup_sq_aff = 1 << 2;
const setup_cqsize = 1 << 3;
const setup_clamp = 1 << 4;
const setup_attach_wq = 1 << 5;
const setup_disabled = 1 << 6;
const setup_submit_all = 1 << 7;
const setup_coop = 1 << 8;
const setup_taskrun_flag = 1 << 9;
const setup_sqe128 = 1 << 10;
const setup_cqe32 = 1 << 11;
const setup_single_issuer = 1 << 12;
const setup_defer = 1 << 13;
const setup_no_sqarray = 1 << 16;
const setup_known = setup_sqpoll | setup_sq_aff | setup_cqsize | setup_clamp | setup_attach_wq | setup_disabled | setup_submit_all |
    setup_coop | setup_taskrun_flag | setup_sqe128 | setup_cqe32 | setup_single_issuer | setup_defer | setup_no_sqarray;

/// Those of Linux 6.0: what came later (`IORING_FEAT_LINKED_FILE` too) is
/// told only where it is so here.
const features = linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP | linux.IORING_FEAT_SUBMIT_STABLE |
    linux.IORING_FEAT_RW_CUR_POS | linux.IORING_FEAT_CUR_PERSONALITY | linux.IORING_FEAT_FAST_POLL |
    linux.IORING_FEAT_POLL_32BITS | linux.IORING_FEAT_SQPOLL_NONFIXED | linux.IORING_FEAT_EXT_ARG |
    linux.IORING_FEAT_NATIVE_WORKERS | linux.IORING_FEAT_RSRC_TAGS | linux.IORING_FEAT_CQE_SKIP | linux.IORING_FEAT_LINKED_FILE;

const sq_need_wakeup = 1;
const sq_overflow = 2;
const sq_taskrun = 4;

/// Where in the rings' memory each word is.
const at = struct {
    const sq_head = 0;
    const sq_tail = 64;
    const cq_head = 128;
    const cq_tail = 192;
    const sq_mask = 256;
    const cq_mask = 260;
    const sq_entries = 264;
    const cq_entries = 268;
    const sq_dropped = 272;
    const sq_flags = 276;
    const cq_flags = 280;
    const cq_overflow = 284;
    const cqes = 320;
};

const Mapping = struct { at: u64, len: u64, from: usize };

const Ring = struct {
    used: bool = false,
    node: u8 = 0,
    proc: u8 = 0,
    gen: u32 = 0,
    /// Descriptors for it.
    holders: u8 = 0,
    memfd: u64 = 0,
    memory: [*]u8 = undefined,
    memory_len: usize = 0,
    /// Where the submission entries begin in it, and where it ends without
    /// the buffer rings the program had it make.
    sqes_at: usize = 0,
    base_len: usize = 0,
    flags: u32 = 0,
    sq_entries: u32 = 0,
    cq_entries: u32 = 0,
    enabled: bool = false,
    /// The one thread that may submit (`IORING_SETUP_SINGLE_ISSUER`).
    issuer: ?i32 = null,
    /// A task looks after what is armed.
    watched: bool = false,
    /// Requests not complete.
    live: u32 = 0,
    /// Completions ever, but for the timeouts' own.
    events: u64 = 0,
    /// Completions that wait for room, or to be asked for.
    waiting: u32 = 0,
    eventfd: i32 = -1,
    files: [files_max]i32 = @splat(-1),
    files_len: u32 = 0,
    /// Where a slot is looked for when the program names none.
    alloc_from: u32 = 0,
    /// Where the next free place is looked for.
    alloc_next: u32 = 0,
    alloc_len: u32 = 0,
    has_files: bool = false,
    buffers: [buffers_max]Vec = @splat(.{}),
    buffers_len: u32 = 0,
    has_buffers: bool = false,
    groups: [groups_max]Group = @splat(.{}),
    /// Where the program has it mapped, as far as was noted (`unmap`).
    maps: [4]Mapping = undefined,
    maps_len: u8 = 0,

    fn word(r: *const Ring, offset: usize) *u32 {
        return @ptrCast(@alignCast(r.memory + offset));
    }
    fn load(r: *const Ring, offset: usize) u32 {
        return @atomicLoad(u32, r.word(offset), .acquire);
    }
    fn store(r: *const Ring, offset: usize, value: u32) void {
        @atomicStore(u32, r.word(offset), value, .release);
    }
    fn setFlag(r: *const Ring, flag: u32, on: bool) void {
        if (on) _ = @atomicRmw(u32, r.word(at.sq_flags), .Or, flag, .acq_rel) else _ = @atomicRmw(u32, r.word(at.sq_flags), .And, ~flag, .acq_rel);
    }
    fn cqeBytes(r: *const Ring) usize {
        return if (r.flags & setup_cqe32 != 0) 32 else 16;
    }
    fn sqeBytes(r: *const Ring) usize {
        return if (r.flags & setup_sqe128 != 0) 128 else 64;
    }
    fn arrayAt(r: *const Ring) usize {
        return at.cqes + r.cq_entries * r.cqeBytes();
    }
    /// Completions the program has not taken.
    fn ready(r: *const Ring) u32 {
        return r.load(at.cq_tail) -% r.load(at.cq_head);
    }
};

const Vec = extern struct { base: u64 = 0, len: u64 = 0 };

/// A group of buffers a request picks one of.
const Group = struct {
    used: bool = false,
    id: u16 = 0,
    /// `IORING_REGISTER_PBUF_RING`: where the program puts them.
    mapped: ?[*]align(8) linux.io_uring_buf = null,
    entries: u32 = 0,
    /// Each is used from where the last use ended.
    partly: bool = false,
    head: u16 = 0,
    /// Given one by one: the first and the last.
    first: u16 = none,
    last: u16 = none,

    fn tail(g: *const Group) u16 {
        // Over the last word of the first entry.
        return @atomicLoad(u16, &g.mapped.?[0].resv, .acquire);
    }
};

const Provided = struct { used: bool = false, bid: u16 = 0, next: u16 = none, addr: u64 = 0, len: u32 = 0 };

const Picked = struct { group: u16, bid: u16, addr: u64, len: u32, mapped: bool, partly: bool };

const Waiting = struct { ring: u8, cqe: Cqe, order: u64 };

const State_ = enum {
    /// Until what was submitted before it is complete (`IOSQE_IO_DRAIN`).
    queued,
    /// Until the one before it in its chain is complete.
    linked,
    armed,
    running,
    /// A link's timeout, while the one before it runs.
    guarding,
};

const Request = struct {
    used: bool = false,
    state: State_ = .queued,
    ring: u8 = 0,
    begun: u64 = 0,
    /// Its file is looked for only as it begins.
    late: bool = false,
    /// Begins only after others: it is chained to one, or drains.
    after: bool = false,
    seq: u64 = 0,
    sqe: Sqe = undefined,
    /// The simulator's descriptors it is on; -1 for none.
    fd: i32 = -1,
    fd_in: i32 = -1,
    task: Sim.TaskId = 0,
    /// The thread that submitted it.
    issuer: i32 = 0,
    drain: bool = false,
    /// To be cancelled when its worker comes back.
    canceled: bool = false,
    failed: bool = false,
    skip: bool = false,
    skip_links: bool = false,
    next: u16 = none,
    /// Whom a link's timeout is for.
    guards: u16 = none,
    /// Its ring was closed: whoever runs it drops it.
    dead: bool = false,
    /// The thread that submitted it is gone.
    orphaned: bool = false,
    tried: bool = false,
    /// When it was last tried, and would have waited: no use before the
    /// time or something else has changed.
    stale: ?Moment = null,
    waits_for: u16 = 0,
    connecting: bool = false,
    timer: sysfd.Timer = .{},
    target: ?u64 = null,
    repeats: u32 = 0,
    /// Bytes of it done, when all are asked for.
    done: u64 = 0,
    picked: ?Picked = null,
    /// Of a poll that goes on: what was ready, and what had happened.
    seen: u16 = 0,
    activity: u64 = 0,
    user_msg: u64 = 0,
    copied: u32 = 0,
    copy: [6144]u8 align(16) = undefined,
    /// For what does not fit there; made when needed, and kept.
    big: []align(16) u8 = &.{},
    big_used: u32 = 0,

    fn op(r: *const Request) Op {
        return @fromBackingInt(r.sqe.opcode);
    }
    fn timed(r: *const Request) bool {
        return r.op() == .TIMEOUT or r.op() == .LINK_TIMEOUT;
    }
};

const Moment = struct {
    ns: u64,
    changes: u64,

    fn now(s: *const Sim) Moment {
        return .{ .ns = s.now_ns, .changes = sysfd.changes() };
    }
    fn same(a: ?Moment, b: Moment) bool {
        return if (a) |x| x.ns == b.ns and x.changes == b.changes else false;
    }
};

/// A descriptor to be closed by a task of its node.
const Orphan = struct { fd: i32, node: u16 };

/// A place in the order the requests came in; over when the request there
/// is another.
const Place = struct { seq: u64, i: u16 };

const State = struct {
    rings: [rings_max]Ring,
    requests: [requests_max]Request,
    /// None in use from here on.
    high: u32,
    provided: [provided_max]Provided,
    waiting: [waiting_max]Waiting,
    waiting_len: u32,
    /// What closed rings held, still to be closed.
    orphans: [orphans_max]Orphan,
    orphans_len: u32,
    /// Requests begun.
    begun: u64,
    /// Tasks that are closing one.
    closers: [16]Sim.TaskId,
    closers_len: u32,
    /// The requests by age.
    order: [requests_max * 2]Place,
    order_len: u32,
    seq: u64,
    /// Whether any request of this run waits for those before it.
    drains: bool,
};

/// Made for the thread's first ring, and kept.
threadlocal var state: ?*State = null;
threadlocal var rings_used: u32 = 0;
threadlocal var gens: u32 = 0;
threadlocal var order: u64 = 0;

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

fn err(e: E) i32 {
    return -@as(i32, @backingInt(e));
}

/// A run begins or ends: no ring.
pub fn reset() void {
    dropNode(null);
}

/// A node's rings are gone (null: all), and their requests; what they held
/// goes with the node.
pub fn dropNode(node: ?u16) void {
    const st = state orelse return;
    if (node) |n| {
        var i: usize = 0;
        while (i < st.orphans_len) if (st.orphans[i].node == n) {
            st.orphans_len -= 1;
            st.orphans[i] = st.orphans[st.orphans_len];
        } else {
            i += 1;
        };
    }
    for (&st.rings, 0..) |*ring, i| {
        if (!ring.used or (node != null and ring.node != node.?)) continue;
        for (st.requests[0..st.high]) |*r| if (r.used and r.ring == i) {
            r.used = false;
        };
        unmap(ring);
        free(st, ring, @intCast(i));
    }
    if (node == null) {
        // A ring that was closed may have left requests on their way out.
        for (st.requests[0..st.high]) |*r| r.used = false;
        st.orphans_len = 0;
        st.begun = 0;
        st.closers_len = 0;
        rings_used = 0;
        st.high = 0;
        st.order_len = 0;
        st.drains = false;
    }
}

/// The program that mapped the ring is gone without `munmap`: its mappings
/// go too, where they still are the ring's.
fn unmap(ring: *Ring) void {
    if (ring.maps_len == 0) return;
    for (ring.maps[0..ring.maps_len], 0..) |m, i| {
        // Said through the simulator's own mapping, and read through the
        // program's, by a call that says when nothing is there.
        const own: *align(1) u64 = @ptrCast(ring.memory + m.from);
        const mark = 0x7a5d_1e6b_0c39_f284 +% @as(u64, i) +% (own.* *% 3);
        own.* = mark;
        var got: u64 = 0;
        var to: Vec = .{ .base = @intFromPtr(&got), .len = 8 };
        var there: Vec = .{ .base = m.at, .len = 8 };
        // process_vm_readv(getpid(), ...)
        const rc = sysemu.real(310, sysemu.real(39, 0, 0, 0, 0, 0, 0), @intFromPtr(&to), 1, @intFromPtr(&there), 1, 0);
        if (rc == 8 and got == mark) _ = sysemu.real(11, m.at, m.len, 0, 0, 0, 0);
    }
    ring.maps_len = 0;
}

/// The simulator is gone: what this thread keeps for the next run is too.
pub fn forget() void {
    const st = state orelse return;
    if (rings_used != 0) return;
    for (&st.requests) |*r| if (r.big.len != 0) std.heap.page_allocator.free(r.big);
    std.heap.page_allocator.destroy(st);
    state = null;
}

/// Its memory goes; the program's own mapping of it stays, as on Linux.
fn free(st: *State, ring: *Ring, index: u8) void {
    for (&ring.groups) |*g| dropGroup(st, g);
    var i: usize = 0;
    while (i < st.waiting_len) {
        if (st.waiting[i].ring == index) {
            st.waiting_len -= 1;
            st.waiting[i] = st.waiting[st.waiting_len];
        } else i += 1;
    }
    _ = sysemu.real(11, @intFromPtr(ring.memory), ring.memory_len, 0, 0, 0, 0);
    _ = sysemu.real(3, ring.memfd, 0, 0, 0, 0, 0);
    ring.used = false;
    rings_used -= 1;
}

/// Whether a request or a table of a ring on `node` holds `internal`.
pub fn holds(node: u16, internal: i32) bool {
    if (rings_used == 0) return false;
    const st = state.?;
    for (st.requests[0..st.high]) |*r| {
        if (r.used and st.rings[r.ring].node == node and (r.fd == internal or r.fd_in == internal)) return true;
    }
    for (&st.rings) |*ring| {
        if (!ring.used or ring.node != node) continue;
        if (ring.eventfd == internal) return true;
        if (ring.has_files) for (ring.files[0..ring.files_len]) |f| if (f == internal) return true;
    }
    return false;
}

/// Closes what nobody has any more. Other tasks may run meanwhile, and
/// the ring may be gone after it.
pub fn purge(s: *Sim) void {
    const st = state orelse return;
    const node = s.currentNode();
    while (true) {
        const n = for (st.orphans[0..st.orphans_len], 0..) |o, i| {
            if (o.node == node) break i;
        } else return;
        const fd = st.orphans[n].fd;
        st.orphans_len -= 1;
        st.orphans[n] = st.orphans[st.orphans_len];
        if (sysemu.hasNumber(node, fd) or holds(node, fd)) continue;
        const counted = st.closers_len < st.closers.len;
        if (counted) {
            st.closers[st.closers_len] = s.current;
            st.closers_len += 1;
        }
        sysemu.closeInternal(s, fd);
        if (counted) notClosing(st, s.current);
        s.wakeNetwork();
    }
}

fn notClosing(st: *State, id: Sim.TaskId) void {
    for (st.closers[0..st.closers_len], 0..) |c, i| if (c == id) {
        st.closers_len -= 1;
        st.closers[i] = st.closers[st.closers_len];
        return;
    };
}

/// A descriptor was closed, perhaps a ring's: what that let go of is closed
/// when the call returns.
pub fn settle(s: *Sim) void {
    const st = state orelse return;
    purge(s);
    while (st.closers_len > 0 and !(st.closers_len == 1 and st.closers[0] == s.current)) if (!sysfd.wait(s, null)) return;
}

fn dropGroup(st: *State, g: *Group) void {
    var i = g.first;
    while (i != none) {
        const p = &st.provided[i];
        i = p.next;
        p.* = .{};
    }
    g.* = .{};
}

// --- the descriptor ---------------------------------------------------------------

pub fn duplicated(index: u8) void {
    state.?.rings[index].holders += 1;
}

/// A descriptor for the ring is closed. With the last the ring goes, and
/// what it had not done is cancelled.
pub fn closed(index: u8) void {
    const st = state orelse return;
    const ring = &st.rings[index];
    if (!ring.used) return;
    ring.holders -= 1;
    if (ring.holders > 0) return;
    const s = Sim.activeOrNull();
    for (st.requests[0..st.high]) |*r| {
        if (!r.used or r.ring != index) continue;
        orphan(st, ring.node, r.fd);
        orphan(st, ring.node, r.fd_in);
        r.fd = -1;
        r.fd_in = -1;
        if (r.state == .running) {
            r.dead = true;
            if (s) |x| x.interruptTask(r.task);
        } else r.used = false;
    }
    orphan(st, ring.node, ring.eventfd);
    if (ring.has_files) for (ring.files[0..ring.files_len]) |f| orphan(st, ring.node, f);
    free(st, ring, index);
}

/// What a ring held is no longer held: `purge` closes it, unless a number
/// or another request still has it.
fn orphan(st: *State, node: u16, fd: i32) void {
    if (fd <= 2 or st.orphans_len == orphans_max) return;
    for (st.orphans[0..st.orphans_len]) |o| if (o.fd == fd and o.node == node) return;
    st.orphans[st.orphans_len] = .{ .fd = fd, .node = node };
    st.orphans_len += 1;
}

/// A task is dropped: the request it ran goes with it.
pub fn taskEnded(id: Sim.TaskId) void {
    const st = state orelse return;
    notClosing(st, id);
    for (st.requests[0..st.high]) |*r| if (r.used and r.state == .running and r.task == id) {
        const ring = &st.rings[r.ring];
        orphan(st, ring.node, r.fd);
        orphan(st, ring.node, r.fd_in);
        r.used = false;
        if (!r.dead and ring.used) ring.live -= 1;
    };
}

/// A thread ends: what it submitted and waits for something is cancelled
/// once that comes, as nobody is there to do it; its timeouts go on.
pub fn threadEnded(s: *Sim, tid: i32) void {
    if (rings_used == 0) return;
    const st = state.?;
    for (st.requests[0..st.high]) |*r| {
        if (!r.used or r.dead or r.issuer != tid or st.rings[r.ring].node != s.currentNode()) continue;
        if (st.rings[r.ring].flags & setup_sqpoll != 0) continue;
        r.orphaned = true;
    }
}

/// The events of a ring's descriptor.
pub fn pollMask(index: u8) u16 {
    const ring = &state.?.rings[index];
    var m: u16 = 0;
    if (ring.ready() > 0 or ring.waiting > 0) m |= sysfd.poll_in | sysfd.rdnorm;
    if (ring.load(at.sq_tail) -% ring.load(at.sq_head) < ring.sq_entries) m |= sysfd.poll_out | sysfd.wrnorm;
    return m;
}

/// `mmap` of a ring's descriptor.
pub fn map(index: u8, a: *const [6]u64) u64 {
    const ring = &state.?.rings[index];
    const from: usize, const room: usize = switch (a[5]) {
        linux.IORING_OFF_SQ_RING, linux.IORING_OFF_CQ_RING => .{ 0, ring.sqes_at },
        linux.IORING_OFF_SQES => .{ ring.sqes_at, ring.base_len - ring.sqes_at },
        else => return fail(.INVAL),
    };
    if (a[1] == 0 or std.mem.alignForward(u64, a[1], page) > room) return fail(.INVAL);
    const rc = sysemu.real(9, a[0], a[1], a[2], a[3], ring.memfd, from);
    if (@as(i64, @bitCast(rc)) > 0 and a[2] & 1 != 0 and ring.maps_len < ring.maps.len) {
        ring.maps[ring.maps_len] = .{ .at = rc, .len = a[1], .from = from };
        ring.maps_len += 1;
    }
    return rc;
}

const page = 4096;

// --- the calls ----------------------------------------------------------------------

/// Entry point from `sysemu.zig`, for the three calls.
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    s.yieldPoint();
    if (number == 425) return setup(s, a[0], a[1]);
    const fd: i32 = @bitCast(@as(u32, @truncate(a[0])));
    if (number == 426 and @as(u32, @truncate(a[3])) & ~@as(u32, enter_known) != 0) return fail(.INVAL);
    if (number == 426 and a[3] & linux.IORING_ENTER_REGISTERED_RING != 0) return fail(.INVAL);
    if (number == 427 and a[1] & (1 << 31) != 0) return fail(.INVAL);
    if (sysemu.descriptorKind(s, fd) == .closed) return fail(.BADF);
    const index = sysfd.ringOf(s, fd) orelse return fail(.OPNOTSUPP);
    const st = state.?;
    const ring = &st.rings[index];
    // Another process would run the first one's requests as its own.
    if (ring.proc != s.currentProc()) return null;
    defer purge(s);
    if (number == 427) return register(s, st, ring, @truncate(a[1]), a[2], @truncate(a[3]));
    return enter(s, st, ring, index, a);
}

const enter_known = linux.IORING_ENTER_GETEVENTS | linux.IORING_ENTER_SQ_WAKEUP | linux.IORING_ENTER_SQ_WAIT |
    linux.IORING_ENTER_EXT_ARG | linux.IORING_ENTER_REGISTERED_RING;

/// The thread, as `gettid` numbers it.
fn threadId(s: *Sim) i32 {
    return systhread.currentTid(s) orelse 0;
}

fn setup(s: *Sim, entries_arg: u64, params_ptr: u64) u64 {
    if (params_ptr == 0) return fail(.FAULT);
    const p: *align(1) linux.io_uring_params = @ptrFromInt(params_ptr);
    if (p.resv[0] | p.resv[1] | p.resv[2] != 0) return fail(.INVAL);
    const flags = p.flags;
    if (flags & ~@as(u32, setup_known) != 0) return fail(.INVAL);
    var entries: u32 = @truncate(entries_arg);
    if (entries == 0) return fail(.INVAL);
    if (entries > entries_max) {
        if (flags & setup_clamp == 0) return fail(.INVAL);
        entries = entries_max;
    }
    const polls = flags & setup_sqpoll != 0;
    if (flags & setup_sq_aff != 0 and !polls) return fail(.INVAL);
    if (polls and flags & (setup_coop | setup_taskrun_flag | setup_defer) != 0) return fail(.INVAL);
    if (flags & setup_taskrun_flag != 0 and flags & (setup_coop | setup_defer) == 0) return fail(.INVAL);
    if (flags & setup_defer != 0 and flags & setup_single_issuer == 0) return fail(.INVAL);
    if (flags & setup_attach_wq != 0) {
        const other: i32 = @bitCast(p.wq_fd);
        if (sysemu.descriptorKind(s, other) == .closed) return fail(.NXIO);
        if (sysfd.ringOf(s, other) == null) return fail(.INVAL);
    }
    const sq_entries = std.math.ceilPowerOfTwoAssert(u32, entries);
    var cq_entries = sq_entries * 2;
    if (flags & setup_cqsize != 0) {
        if (p.cq_entries == 0) return fail(.INVAL);
        var wanted = p.cq_entries;
        if (wanted > 2 * entries_max) {
            if (flags & setup_clamp == 0) return fail(.INVAL);
            wanted = 2 * entries_max;
        }
        cq_entries = std.math.ceilPowerOfTwoAssert(u32, wanted);
        if (cq_entries < sq_entries) return fail(.INVAL);
    }
    if (state == null) {
        const st = std.heap.page_allocator.create(State) catch return fail(.NOMEM);
        @memset(std.mem.asBytes(&st.high), 0);
        for (&st.rings) |*r| r.used = false;
        for (&st.requests) |*r| {
            r.used = false;
            r.big = &.{};
        }
        st.order_len = 0;
        st.seq = 0;
        st.drains = false;
        st.provided = @splat(.{});
        st.waiting_len = 0;
        st.orphans_len = 0;
        st.begun = 0;
        st.closers_len = 0;
        state = st;
    }
    const st = state.?;
    const index: u8 = for (&st.rings, 0..) |*r, i| {
        if (!r.used) break @intCast(i);
    } else {
        s.limitHit(.sys_rings, s.currentNode());
        return fail(.NOMEM);
    };
    const ring = &st.rings[index];
    ring.* = .{ .flags = flags, .sq_entries = sq_entries, .cq_entries = cq_entries };
    ring.sqes_at = std.mem.alignForward(usize, ring.arrayAt() + sq_entries * 4, page);
    ring.base_len = ring.sqes_at + std.mem.alignForward(usize, sq_entries * ring.sqeBytes(), page);
    ring.memory_len = ring.base_len;
    ring.memfd = sysemu.real(319, @intFromPtr("tardis-ring"), 1, 0, 0, 0, 0); // memfd_create, MFD_CLOEXEC
    if (sysemu.failed(ring.memfd)) return fail(.NOMEM);
    _ = sysemu.real(77, ring.memfd, ring.memory_len, 0, 0, 0, 0);
    const memory = sysemu.real(9, 0, ring.memory_len, 3, 1, ring.memfd, 0);
    if (sysemu.failed(memory)) {
        _ = sysemu.real(3, ring.memfd, 0, 0, 0, 0, 0);
        return fail(.NOMEM);
    }
    ring.memory = @ptrFromInt(memory);
    gens +%= 1;
    ring.used = true;
    ring.gen = gens;
    ring.holders = 1;
    ring.node = s.currentNode();
    ring.proc = s.currentProc();
    ring.enabled = flags & setup_disabled == 0;
    if (flags & setup_single_issuer != 0 and ring.enabled) ring.issuer = threadId(s);
    rings_used += 1;
    const fd = sysfd.newRing(s, index) orelse {
        free(st, ring, index);
        return fail(.MFILE);
    };
    ring.store(at.sq_mask, sq_entries - 1);
    ring.store(at.cq_mask, cq_entries - 1);
    ring.store(at.sq_entries, sq_entries);
    ring.store(at.cq_entries, cq_entries);
    // Its thread sleeps whenever the program looks: it may at any time.
    if (polls) ring.store(at.sq_flags, sq_need_wakeup);
    p.sq_entries = sq_entries;
    p.cq_entries = cq_entries;
    p.features = features;
    p.sq_off = .{
        .head = at.sq_head,
        .tail = at.sq_tail,
        .ring_mask = at.sq_mask,
        .ring_entries = at.sq_entries,
        .flags = at.sq_flags,
        .dropped = at.sq_dropped,
        .array = if (flags & setup_no_sqarray != 0) 0 else @intCast(ring.arrayAt()),
        .resv1 = 0,
        .user_addr = 0,
    };
    p.cq_off = .{
        .head = at.cq_head,
        .tail = at.cq_tail,
        .ring_mask = at.cq_mask,
        .ring_entries = at.cq_entries,
        .overflow = at.cq_overflow,
        .cqes = at.cqes,
        .flags = at.cq_flags,
        .resv = 0,
        .user_addr = 0,
    };
    return @as(u32, @bitCast(fd));
}

fn enter(s: *Sim, st: *State, ring: *Ring, index: u8, a: *const [6]u64) u64 {
    const flags: u32 = @truncate(a[3]);
    if (!ring.enabled) return fail(.BADFD);
    const to_submit: u32 = @truncate(a[1]);
    var submitted: u64 = 0;
    if (ring.flags & setup_sqpoll != 0) {
        // The kernel's thread takes them, now that it is awake.
        if (flags & linux.IORING_ENTER_SQ_WAKEUP != 0) _ = submit(s, st, ring, index, std.math.maxInt(u32));
        submitted = to_submit;
    } else if (to_submit > 0) {
        if (ring.issuer) |id| if (id != threadId(s)) return fail(.EXIST);
        submitted = submit(s, st, ring, index, to_submit);
        // No room for the first of them.
        if (submitted == 0 and ring.load(at.sq_tail) != ring.load(at.sq_head)) return fail(.AGAIN);
        if (submitted != to_submit) {
            if (flags & linux.IORING_ENTER_GETEVENTS != 0) flush(s, st, ring, index);
            return submitted;
        }
    }
    if (flags & linux.IORING_ENTER_GETEVENTS == 0) return submitted;
    const rc = waitFor(s, st, ring, index, @truncate(a[2]), flags, a[4], a[5]);
    return if (submitted > 0) submitted else rc;
}

fn waitFor(s: *Sim, st: *State, ring: *Ring, index: u8, wanted: u32, flags: u32, arg: u64, size: u64) u64 {
    if (ring.issuer) |id| if (ring.flags & setup_defer != 0 and id != threadId(s)) return fail(.EXIST);
    var deadline: ?u64 = null;
    var mask = arg;
    var mask_size = size;
    if (flags & linux.IORING_ENTER_EXT_ARG != 0) {
        if (size != @sizeOf(linux.io_uring_getevents_arg)) return fail(.INVAL);
        if (arg == 0) return fail(.FAULT);
        const x: *align(1) const linux.io_uring_getevents_arg = @ptrFromInt(arg);
        if (x.pad != 0) return fail(.INVAL);
        mask = x.sigmask;
        mask_size = x.sigmask_sz;
        if (x.ts != 0) {
            const ts: *align(1) const [2]i64 = @ptrFromInt(x.ts);
            const ns = @as(i128, ts[0]) * std.time.ns_per_s + ts[1];
            deadline = sysfd.after(s, @intCast(std.math.clamp(ns, 0, std.math.maxInt(i64))));
        }
    }
    const min = @min(wanted, ring.cq_entries);
    const gen = ring.gen;
    flush(s, st, ring, index);
    if (ring.ready() >= min) return 0;
    if (mask != 0) if (syssignal.under(s, mask, mask_size)) |e| return e;
    while (true) {
        const over = if (deadline) |d| s.now_ns >= d else false;
        const interrupted = !over and !sysfd.wait(s, deadline);
        if (!ring.used or ring.gen != gen) return fail(.BADF);
        flush(s, st, ring, index);
        if (ring.ready() >= min) return 0;
        if (over or interrupted) return if (ring.ready() > 0) 0 else fail(if (over) .TIME else .INTR);
    }
}

// --- completions -----------------------------------------------------------------------

/// A completion for the program: into the ring, or, with no room there or
/// a ring whose program asks for its completions, kept until it does.
fn post(s: *Sim, st: *State, ring: *Ring, index: u8, cqe: Cqe, timeouts: bool) void {
    if (!timeouts) ring.events += 1;
    const asked = ring.flags & setup_defer != 0;
    if (!asked and ring.waiting == 0 and put(ring, cqe)) {} else {
        if (st.waiting_len == waiting_max) {
            s.limitHit(.sys_ring_completions, ring.node);
            ring.store(at.cq_overflow, ring.load(at.cq_overflow) +% 1);
            return;
        }
        order += 1;
        st.waiting[st.waiting_len] = .{ .ring = index, .cqe = cqe, .order = order };
        st.waiting_len += 1;
        ring.waiting += 1;
        if (!asked) ring.setFlag(sq_overflow, true) else if (ring.flags & setup_taskrun_flag != 0) ring.setFlag(sq_taskrun, true);
    }
    if (ring.eventfd >= 0 and ring.load(at.cq_flags) & 1 == 0) sysfd.signalEvent(s, ring.eventfd);
    sysfd.ringChanged(index);
    s.wakeNetwork();
}

fn put(ring: *Ring, cqe: Cqe) bool {
    if (ring.ready() >= ring.cq_entries) return false;
    const tail = ring.load(at.cq_tail);
    const to = ring.memory + at.cqes + (tail & (ring.cq_entries - 1)) * ring.cqeBytes();
    @memset(to[0..ring.cqeBytes()], 0);
    @memcpy(to[0..16], std.mem.asBytes(&cqe));
    ring.store(at.cq_tail, tail +% 1);
    return true;
}

/// The program is in the kernel to get its completions.
fn flush(s: *Sim, st: *State, ring: *Ring, index: u8) void {
    _ = s;
    while (ring.waiting > 0) {
        var first: ?usize = null;
        for (st.waiting[0..st.waiting_len], 0..) |*w, i| {
            if (w.ring == index and (first == null or w.order < st.waiting[first.?].order)) first = i;
        }
        const i = first.?;
        if (!put(ring, st.waiting[i].cqe)) {
            ring.setFlag(sq_overflow, true);
            ring.setFlag(sq_taskrun, false);
            return;
        }
        st.waiting_len -= 1;
        st.waiting[i] = st.waiting[st.waiting_len];
        ring.waiting -= 1;
    }
    ring.setFlag(sq_overflow | sq_taskrun, false);
}

/// Request `r` is complete: said, unless it is not to be, and the next of
/// its chain begins.
fn finish(s: *Sim, st: *State, r: *Request, res: i32, flags_: u32) void {
    var flags = flags_;
    if (r.picked) |p| if (res == err(.CANCELED) and !p.mapped) {
        // Still its own, it is gone with it.
        flags |= cqe_buffer | @as(u32, p.bid) << 16;
        r.picked = null;
    };
    // One whose file was not open was not begun.
    if (res < 0 and (breaksChain(r.op()) or needsFile(r.op()) and r.fd < 0 or res == err(.NOTSOCK)) and !(r.op() == .SOCKET and res == err(.NFILE))) setFailed(r);
    end(s, st, r, res, flags);
}

/// Whether a failure of it ends its chain. The kernel's is not one for
/// these, whose functions do not call `req_set_fail`.
fn breaksChain(op: Op) bool {
    return switch (op) {
        .RENAMEAT, .UNLINKAT, .MKDIRAT, .LINKAT, .STATX, .FSYNC, .FTRUNCATE, .SHUTDOWN => false,
        else => true,
    };
}

fn setFailed(r: *Request) void {
    r.failed = true;
    if (r.skip) {
        r.skip = false;
        r.skip_links = true;
    }
}

fn end(s: *Sim, st: *State, r: *Request, res: i32, flags_: u32) void {
    endAs(s, st, r, res, flags_, true);
}

/// `more`: that a notification follows is said with the result.
fn endAs(s: *Sim, st: *State, r: *Request, res: i32, flags_: u32, more: bool) void {
    const ring = &st.rings[r.ring];
    // Never sent, it says all the same that its bytes are free.
    const notifies = flags_ == 0 and (r.op() == .SEND_ZC or r.op() == .SENDMSG_ZC);
    const flags = if (notifies and more) cqe_more else flags_;
    const cqe: Cqe = .{ .user_data = r.sqe.user_data, .res = res, .flags = flags };
    const chain = r.next;
    const failed = r.failed and r.sqe.flags & sqe_hardlink == 0;
    const skip_links = r.skip_links;
    const skip = r.skip;
    // One that never began counts as any other completion, and so does one
    // that was taken back.
    const timed = r.timed() and r.begun != 0 and res != err(.CANCELED);
    // A link's timeout that ends lets go of the one it was for.
    if (r.guards != none and st.requests[r.guards].used) {
        st.requests[r.guards].next = r.next;
        drop(st, r);
        if (!skip) post(s, st, ring, r.ring, cqe, true);
        return;
    }
    drop(st, r);
    if (!skip) post(s, st, ring, r.ring, cqe, timed);
    if (notifies) post(s, st, ring, r.ring, .{ .user_data = cqe.user_data, .res = 0, .flags = cqe_notif }, false);
    var i = chain;
    if (i != none and st.requests[i].state == .guarding) {
        const t = &st.requests[i];
        i = t.next;
        t.next = none;
        t.guards = none;
        end(s, st, t, err(.CANCELED), 0);
    }
    if (i == none) return;
    if (!failed) return begin(s, st, i);
    while (i != none) {
        const link = &st.requests[i];
        i = link.next;
        link.next = none;
        link.skip = skip_links;
        endAs(s, st, link, err(.CANCELED), 0, false);
    }
}

fn drop(st: *State, r: *Request) void {
    const fds = [2]i32{ r.fd, r.fd_in };
    if (r.picked) |p| putBack(st, &st.rings[r.ring], p);
    r.used = false;
    st.rings[r.ring].live -= 1;
    for (fds) |fd| orphan(st, st.rings[r.ring].node, fd);
}

/// Request `i` may run.
fn begin(s: *Sim, st: *State, i: u16) void {
    const r = &st.requests[i];
    r.state = .armed;
    st.begun += 1;
    r.begun = st.begun;
    if (r.late) r.fd = hold(s, &st.rings[r.ring], r.sqe.fd, r.sqe.flags & sqe_fixed_file != 0);
    if (r.op() == .TIMEOUT) startTimer(s, st, r);
    if (r.next != none) {
        const t = &st.requests[r.next];
        if (t.op() == .LINK_TIMEOUT) {
            t.state = .guarding;
            t.guards = i;
            startTimer(s, st, t);
        }
    }
    s.wakeNetwork();
}

fn startTimer(s: *Sim, st: *State, r: *Request) void {
    const spec: *const [2]i64 = @ptrCast(&r.copy);
    setTimer(s, r, spec.*, r.sqe.op_flags);
    if (r.sqe.opcode == @backingInt(Op.TIMEOUT) and r.sqe.off != 0) {
        if (r.sqe.op_flags & timeout_multishot != 0) r.repeats = @truncate(r.sqe.off) else r.target = st.rings[r.ring].events + @as(u32, @truncate(r.sqe.off));
    }
}

const timeout_abs = 1;
const timeout_update = 2;
const timeout_boot = 4;
const timeout_real = 8;
const timeout_link_update = 16;
const timeout_success = 32;
const timeout_multishot = 64;

fn setTimer(s: *Sim, r: *Request, spec: [2]i64, flags: u32) void {
    const clock: u32 = if (flags & timeout_real != 0) 0 else if (flags & timeout_boot != 0) 7 else 1;
    const ns = @as(i128, spec[0]) * std.time.ns_per_s + spec[1];
    r.timer = .{ .clock = clock };
    const now = sysemu.clockNs(s, clock).?;
    r.timer.next = if (flags & timeout_abs != 0) ns else now + ns;
    if (flags & timeout_multishot != 0) r.timer.interval_ns = @intCast(std.math.clamp(ns, 1, std.math.maxInt(i64)));
}

// --- cancelling ----------------------------------------------------------------------------

/// 0, or why it could not be: it runs.
fn cancelOne(s: *Sim, st: *State, r: *Request) i32 {
    if (r.state != .running) {
        // What it has done it says; its chain ends all the same.
        setFailed(r);
        finish(s, st, r, if (r.done > 0) @intCast(r.done) else err(.CANCELED), 0);
        return 0;
    }
    r.canceled = true;
    s.interruptTask(r.task);
    return switch (r.op()) {
        .FUTEX_WAIT, .WAITID => 0,
        else => err(.ALREADY),
    };
}

const cancel_all = 1;
const cancel_fd = 2;
const cancel_any = 4;
const cancel_fd_fixed = 8;
const cancel_user_data = 16;
const cancel_op = 32;

fn cancelMatching(s: *Sim, st: *State, index: u8, me: ?*Request, user_data: u64, fd: i32, flags: u32, opcode: u32) i32 {
    const every = flags & (cancel_all | cancel_any) != 0;
    var found: i32 = 0;
    // What follows one that is cancelled begins only later.
    const limit = st.begun;
    const by_data = flags & cancel_user_data != 0 or flags & (cancel_fd | cancel_op | cancel_any) == 0;
    while (true) {
        const r: *Request = for (st.requests[0..st.high]) |*r| {
            if (!r.used or r.dead or r.ring != index or r == me or r.canceled or r.begun > limit or r.state == .linked or r.state == .guarding) continue;
            if (flags & cancel_any == 0) {
                if (by_data and r.sqe.user_data != user_data) continue;
                if (flags & cancel_fd != 0 and r.fd != fd) continue;
                if (flags & cancel_op != 0 and r.sqe.opcode != opcode) continue;
            }
            // Another cancellation is not one to cancel.
            if (r.op() == .ASYNC_CANCEL) continue;
            break r;
        } else break;
        const rc = cancelOne(s, st, r);
        if (!every) return rc;
        found += 1;
    }
    return if (every) found else err(.NOENT);
}

// --- submission -------------------------------------------------------------------------------

fn submit(s: *Sim, st: *State, ring: *Ring, index: u8, most: u32) u32 {
    const head = ring.load(at.sq_head);
    const n = @min(ring.load(at.sq_tail) -% head, ring.sq_entries, most);
    var chain: ?u16 = null;
    var last: u16 = none;
    var done: u32 = 0;
    while (done < n) {
        const place = (head +% done) & (ring.sq_entries - 1);
        const entry = if (ring.flags & setup_no_sqarray != 0) place else ring.load(ring.arrayAt() + place * 4);
        done += 1;
        if (entry >= ring.sq_entries) {
            ring.store(at.sq_dropped, ring.load(at.sq_dropped) +% 1);
            continue;
        }
        var sqe: Sqe = undefined;
        @memcpy(std.mem.asBytes(&sqe), (ring.memory + ring.sqes_at + entry * ring.sqeBytes())[0..64]);
        const i: u16 = for (&st.requests, 0..) |*r, i| {
            if (!r.used) break @intCast(i);
        } else {
            s.limitHit(.sys_ring_requests, ring.node);
            done -= 1;
            break;
        };
        st.high = @max(st.high, @as(u32, i) + 1);
        const r = &st.requests[i];
        initRequest(st, r, s, index, ring, sqe);
        const bad = prepare(s, st, ring, r, last != none);
        if (sqe.flags & sqe_drain != 0) {
            r.drain = true;
            st.drains = true;
        }
        if (chain) |first| {
            st.requests[last].next = i;
            r.state = .linked;
            if (r.drain) st.requests[first].drain = true;
        } else chain = i;
        last = i;
        const goes_on = sqe.flags & (sqe_link | sqe_hardlink) != 0;
        if (bad) |e| {
            const first = chain.?;
            r.sqe.opcode = @backingInt(Op.NOP);
            r.timer = .{};
            if (first == i and !goes_on) {
                finish(s, st, r, err(e), 0);
            } else {
                // The rest of the chain is read, and none of it is done.
                r.canceled = true;
                r.done = @backingInt(e);
                st.requests[first].failed = true;
            }
        }
        if (!goes_on) {
            submitChain(s, st, chain.?, bad != null and chain.? == i);
            chain = null;
            last = none;
        }
        // One in the middle of a chain does not stop the rest being read.
        if (bad != null and !goes_on and ring.flags & setup_submit_all == 0) break;
    }
    if (chain) |first| submitChain(s, st, first, false);
    ring.store(at.sq_head, head +% done);
    if (ring.live > 0) watch(s, ring, index);
    return done;
}

fn submitChain(s: *Sim, st: *State, first: u16, over: bool) void {
    if (over) return;
    const r = &st.requests[first];
    if (!r.failed) return;
    // One of them was refused: it says why, the others that they are not
    // done.
    r.failed = false;
    var i = first;
    const skip = r.skip;
    while (i != none) {
        const x = &st.requests[i];
        i = x.next;
        x.next = none;
        x.guards = none;
        const res = if (x.canceled) -@as(i32, @intCast(x.done)) else err(.CANCELED);
        // By the first: it says so, and the others are as it asked.
        x.skip = skip and x != r;
        endAs(s, st, x, res, 0, x == r);
    }
}

fn initRequest(st: *State, r: *Request, s: *Sim, index: u8, ring: *Ring, sqe: Sqe) void {
    st.seq += 1;
    if (st.order_len == st.order.len) tidy(st);
    st.order[st.order_len] = .{ .seq = st.seq, .i = @intCast((@intFromPtr(r) - @intFromPtr(&st.requests)) / @sizeOf(Request)) };
    st.order_len += 1;
    ring.live += 1;
    r.used = true;
    r.state = .queued;
    r.ring = index;
    r.seq = st.seq;
    r.sqe = sqe;
    r.fd = -1;
    r.fd_in = -1;
    r.task = 0;
    r.issuer = threadId(s);
    r.drain = false;
    r.canceled = false;
    r.failed = false;
    r.skip = sqe.flags & sqe_skip != 0;
    r.skip_links = false;
    r.next = none;
    r.guards = none;
    r.dead = false;
    r.orphaned = false;
    r.begun = 0;
    r.late = false;
    r.after = false;
    r.tried = false;
    r.stale = null;
    r.waits_for = 0;
    r.connecting = false;
    r.timer = .{};
    r.target = null;
    r.repeats = 0;
    r.done = 0;
    r.picked = null;
    r.seen = 0;
    r.activity = 0;
    r.user_msg = 0;
    r.copied = 0;
    r.big_used = 0;
}

/// Memory of the program's as it is now. What does not fit is read where
/// it is, when it is needed.
fn keep(r: *Request, ptr: u64, len: usize) u64 {
    if (ptr == 0 or len == 0) return ptr;
    const from = std.mem.alignForward(u32, r.copied, 16);
    if (from + len > r.copy.len) return keepBig(r, ptr, len);
    @memcpy(r.copy[from..][0..len], @as([*]const u8, @ptrFromInt(ptr))[0..len]);
    r.copied = from + @as(u32, @intCast(len));
    return @intFromPtr(&r.copy[from]);
}

/// The most one names: 1,024 vectors, a message with its address and 4,096
/// bytes of control data.
const big_bytes = 24 * 1024;

fn keepBig(r: *Request, ptr: u64, len: usize) u64 {
    const from = std.mem.alignForward(u32, r.big_used, 16);
    if (from + len > big_bytes) return ptr;
    if (r.big.len == 0) r.big = std.heap.page_allocator.alignedAlloc(u8, .@"16", big_bytes) catch return ptr;
    @memcpy(r.big[from..][0..len], @as([*]const u8, @ptrFromInt(ptr))[0..len]);
    r.big_used = from + @as(u32, @intCast(len));
    return @intFromPtr(&r.big[from]);
}

fn keepPath(r: *Request, ptr: u64) u64 {
    if (ptr == 0) return ptr;
    const text = std.mem.span(@as([*:0]const u8, @ptrFromInt(ptr)));
    return keep(r, ptr, text.len + 1);
}

/// What the kernel looks at as it takes an entry: the error it refuses it
/// with, or null. What it names is held and copied.
fn prepare(s: *Sim, st: *State, ring: *Ring, r: *Request, linked: bool) ?E {
    const q = &r.sqe;
    if (q.opcode >= ops_known) return .INVAL;
    if (q.flags & 0x80 != 0) return .INVAL;
    const op = r.op();
    if (!emulated(op)) {
        syscalls.noteStray(425);
        return .INVAL;
    }
    if (q.flags & sqe_buffer_select != 0) switch (op) {
        .READ, .READV, .RECV, .RECVMSG, .SEND => {},
        else => return .OPNOTSUPP,
    };
    if (q.ioprio != 0) switch (op) {
        .READ, .WRITE, .READV, .WRITEV, .READ_FIXED, .WRITE_FIXED, .ACCEPT, .SEND, .RECV, .SENDMSG, .RECVMSG, .SEND_ZC, .SENDMSG_ZC => {},
        else => return .INVAL,
    };
    if (q.personality != 0) return .INVAL;
    const fixed = q.flags & sqe_fixed_file != 0;
    switch (op) {
        .NOP => if (q.op_flags & ~@as(u32, 1) != 0) return .INVAL,
        .READ, .WRITE, .READ_FIXED, .WRITE_FIXED => {},
        .READV, .WRITEV => {
            if (q.len > 1024) return .INVAL;
            if (q.flags & sqe_buffer_select != 0 and q.len != 1) return .INVAL;
            if (q.len > 0 and q.addr == 0) return .FAULT;
            q.addr = keep(r, q.addr, @as(usize, q.len) * 16);
        },
        .FSYNC => {
            if (q.addr != 0 or q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (q.op_flags & ~@as(u32, 1) != 0) return .INVAL;
        },
        .FTRUNCATE => if (q.op_flags != 0 or q.addr != 0 or q.len != 0 or q.buf_index != 0 or q.file_index != 0 or q.addr3 != 0) return .INVAL,
        .POLL_ADD => {
            if (q.buf_index != 0 or q.off != 0) return .INVAL;
            if (q.len & ~@as(u32, 1) != 0) return .INVAL;
            if (q.len & 1 != 0 and q.flags & sqe_skip != 0) return .INVAL;
        },
        .POLL_REMOVE => {
            if (q.buf_index != 0 or q.file_index != 0 or q.len & ~@as(u32, 7) != 0) return .INVAL;
            if (q.len == 1) return .INVAL;
            if (q.len & 4 == 0 and q.off != 0) return .INVAL;
            if (q.len & 2 == 0 and q.op_flags != 0) return .INVAL;
        },
        .TIMEOUT, .LINK_TIMEOUT => {
            if (q.buf_index != 0 or q.len != 1 or q.file_index != 0) return .INVAL;
            if (q.off != 0 and op == .LINK_TIMEOUT) return .INVAL;
            const allowed: u32 = timeout_abs | timeout_boot | timeout_real | timeout_success | timeout_multishot;
            if (q.op_flags & ~allowed != 0) return .INVAL;
            if (q.op_flags & (timeout_boot | timeout_real) == timeout_boot | timeout_real) return .INVAL;
            if (q.op_flags & timeout_multishot != 0 and q.op_flags & timeout_abs != 0) return .INVAL;
            if (q.addr == 0) return .FAULT;
            _ = keep(r, q.addr, 16);
            const spec: *const [2]i64 = @ptrCast(&r.copy);
            if (spec[0] < 0 or spec[1] < 0) return .INVAL;
            if (op == .LINK_TIMEOUT and !linked) return .INVAL;
        },
        .TIMEOUT_REMOVE => {
            if (fixed) return .INVAL;
            if (q.buf_index != 0 or q.len != 0 or q.file_index != 0) return .INVAL;
            if (q.op_flags & (timeout_update | timeout_link_update) != 0) {
                if (q.op_flags & (timeout_boot | timeout_real) == timeout_boot | timeout_real) return .INVAL;
                if (q.op_flags & ~@as(u32, timeout_abs | timeout_update | timeout_boot | timeout_real | timeout_link_update) != 0) return .INVAL;
                if (q.off == 0) return .FAULT;
                _ = keep(r, q.off, 16);
                const spec: *const [2]i64 = @ptrCast(&r.copy);
                if (spec[0] < 0 or spec[1] < 0) return .INVAL;
            } else if (q.op_flags != 0) return .INVAL;
        },
        .ASYNC_CANCEL => {
            if (q.off != 0 or q.file_index != 0) return .INVAL;
            if (q.op_flags & ~@as(u32, 63) != 0) return .INVAL;
            if (q.op_flags & cancel_any != 0 and q.op_flags & (cancel_fd | cancel_op) != 0) return .INVAL;
        },
        .ACCEPT => {
            if (q.len != 0 or q.buf_index != 0) return .INVAL;
            if (q.ioprio & ~@as(u16, 7) != 0) return .INVAL;
            if (q.file_index != 0 and q.op_flags & o_cloexec != 0) return .INVAL;
            if (q.op_flags & ~@as(u32, o_cloexec | 0o4000) != 0) return .INVAL;
            if (q.ioprio & 1 != 0 and q.file_index != 0 and q.file_index != alloc_slot) return .INVAL;
        },
        .CONNECT => {
            if (q.len != 0 or q.buf_index != 0 or q.op_flags != 0 or q.file_index != 0) return .INVAL;
            if (q.off > 128) return .INVAL;
            q.addr = keep(r, q.addr, @intCast(q.off));
        },
        .BIND => {
            if (q.len != 0 or q.buf_index != 0 or q.op_flags != 0 or q.file_index != 0) return .INVAL;
            if (q.off > 128) return .INVAL;
            q.addr = keep(r, q.addr, @intCast(q.off));
        },
        .LISTEN => if (q.addr != 0 or q.buf_index != 0 or q.op_flags != 0 or q.file_index != 0 or q.off != 0) return .INVAL,
        .SHUTDOWN => if (q.off != 0 or q.addr != 0 or q.op_flags != 0 or q.buf_index != 0 or q.file_index != 0) return .INVAL,
        .SOCKET => {
            if (q.addr != 0 or q.op_flags != 0 or q.buf_index != 0) return .INVAL;
            if (q.file_index != 0 and q.off & o_cloexec != 0) return .INVAL;
        },
        .SEND, .SEND_ZC => {
            const allowed: u16 = if (op == .SEND_ZC) 1 | 4 | 8 else 1;
            if (q.ioprio & ~allowed != 0) return .INVAL;
            if (op == .SEND_ZC and q.flags & sqe_skip != 0) return .INVAL;
            // Where to: the length is in the upper half of what `file_index` is of.
            const to_len: u16 = @truncate(q.file_index);
            if (q.off != 0) q.off = keep(r, q.off, @min(to_len, 128));
        },
        .RECV => {
            if (q.ioprio & ~@as(u16, 3) != 0) return .INVAL;
            if (q.off != 0 or q.file_index != 0) return .INVAL;
            if (q.ioprio & 2 != 0) {
                if (q.flags & sqe_buffer_select == 0) return .INVAL;
                if (q.op_flags & 0x100 != 0) return .INVAL; // MSG_WAITALL
            }
        },
        .SENDMSG, .SENDMSG_ZC, .RECVMSG => {
            if (q.off != 0 or q.file_index != 0) return .INVAL;
            const allowed: u16 = if (op == .SENDMSG_ZC) 1 | 8 else 1;
            if (op == .SENDMSG_ZC and q.flags & sqe_skip != 0) return .INVAL;
            if (q.ioprio & ~allowed != 0) return .INVAL;
            if (q.addr == 0) return .FAULT;
            r.user_msg = q.addr;
            q.addr = keep(r, q.addr, 56);
            const m: *align(1) Msghdr = @ptrFromInt(q.addr);
            if (m.iovlen > 1024) return .MSGSIZE;
            m.iov = keep(r, m.iov, @intCast(m.iovlen * 16));
            if (op != .RECVMSG) {
                if (m.namelen <= 128) m.name = keep(r, m.name, m.namelen);
                if (m.controllen <= 4096) m.control = keep(r, m.control, @intCast(m.controllen));
            }
        },
        .OPENAT, .OPENAT2 => {
            if (q.buf_index != 0) return .INVAL;
            if (fixed) return .BADF;
            var how: u64 = q.op_flags;
            if (op == .OPENAT2) {
                if (q.off == 0) return .FAULT;
                const h: *align(1) const [3]u64 = @ptrFromInt(q.off);
                if (q.len < 24 or h[2] != 0) return .INVAL;
                how = h[0];
                q.off = h[1];
            } else q.off = q.len;
            q.op_flags = @truncate(how);
            if (q.file_index != 0 and how & o_cloexec != 0) return .INVAL;
            if (q.addr == 0) return .FAULT;
            q.addr = keepPath(r, q.addr);
        },
        .CLOSE => {
            if (q.off != 0 or q.addr != 0 or q.len != 0 or q.op_flags != 0 or q.buf_index != 0) return .INVAL;
            if (fixed) return .BADF;
            if (q.file_index != 0 and q.fd != 0) return .INVAL;
        },
        .STATX => {
            if (q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (fixed) return .BADF;
            if (q.addr == 0) return .FAULT;
            q.addr = keepPath(r, q.addr);
        },
        .UNLINKAT => {
            if (q.off != 0 or q.len != 0 or q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (fixed) return .BADF;
            if (q.op_flags & ~@as(u32, 0x200) != 0) return .INVAL;
            if (q.addr == 0) return .FAULT;
            q.addr = keepPath(r, q.addr);
        },
        .RENAMEAT, .LINKAT => {
            if (q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (fixed) return .BADF;
            if (q.addr == 0) return .FAULT;
            q.addr = keepPath(r, q.addr);
            if (q.off == 0) return .FAULT;
            q.off = keepPath(r, q.off);
        },
        .MKDIRAT => {
            if (q.off != 0 or q.op_flags != 0 or q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (fixed) return .BADF;
            if (q.addr == 0) return .FAULT;
            q.addr = keepPath(r, q.addr);
        },
        .EPOLL_CTL => {
            if (q.buf_index != 0 or q.file_index != 0) return .INVAL;
            if (q.len != 2) {
                if (q.addr == 0) return .FAULT;
                q.addr = keep(r, q.addr, 12);
            }
        },
        .PROVIDE_BUFFERS => {
            if (q.op_flags != 0 or q.file_index != 0) return .INVAL;
            if (q.fd <= 0 or q.fd > 65536) return .@"2BIG";
            if (q.len == 0) return .INVAL;
            if (q.off > 65535 or q.off + @as(u64, @intCast(q.fd)) > 65536) return .@"2BIG";
        },
        .REMOVE_BUFFERS => {
            if (q.op_flags != 0 or q.addr != 0 or q.len != 0 or q.off != 0 or q.file_index != 0) return .INVAL;
            if (q.fd <= 0 or q.fd > 65536) return .INVAL;
        },
        .FILES_UPDATE => {
            if (q.flags & (sqe_fixed_file | sqe_buffer_select) != 0) return .INVAL;
            if (q.op_flags != 0 or q.file_index != 0 or q.len == 0) return .INVAL;
        },
        .MSG_RING => {
            if (q.buf_index != 0 or q.personality != 0) return .INVAL;
            if (q.op_flags & ~@as(u32, 3) != 0) return .INVAL;
        },
        .URING_CMD => if (q.op_flags & ~@as(u32, 1) != 0) return .INVAL,
        .FUTEX_WAIT, .FUTEX_WAKE => {
            if (q.len != 0 or q.op_flags != 0 or q.buf_index != 0 or q.file_index != 0) return .INVAL;
            const flags: u32 = @bitCast(q.fd);
            if (flags & ~@as(u32, 0x83) != 0) return .INVAL;
            if (flags & 3 != 2) return .INVAL;
            if (q.off > std.math.maxInt(u32) or q.addr3 > std.math.maxInt(u32) or q.addr3 == 0) return .INVAL;
        },
        .WAITID => if (q.addr != 0 or q.buf_index != 0 or q.addr3 != 0 or q.op_flags != 0) return .INVAL,
        else => {},
    }
    // The file is looked for as the request begins, which for one that waits
    // for no other is now.
    r.after = linked or q.flags & sqe_drain != 0;
    if (needsFile(op)) {
        r.late = r.after;
        if (!r.late) r.fd = hold(s, ring, q.fd, fixed);
    }
    if (op == .MSG_RING and q.addr == 1) return .INVAL;
    _ = st;
    return null;
}

const Msghdr = extern struct { name: u64, namelen: u32, pad: u32, iov: u64, iovlen: u64, control: u64, controllen: u64, flags: u32, pad2: u32 };

const o_cloexec = 0o2000000;
const alloc_slot = std.math.maxInt(u32);
const closed_fd = -9;

fn hold(s: *Sim, ring: *const Ring, fd: i32, fixed: bool) i32 {
    if (fixed) {
        const n: u32 = @bitCast(fd);
        if (!ring.has_files or n >= ring.files_len or ring.files[n] < 0) return closed_fd;
        return ring.files[n];
    }
    if (fd < 0) return closed_fd;
    const internal = sysemu.internalOf(s, fd);
    if (internal > 2 and sysemu.descriptorKind(s, fd) == .closed) return closed_fd;
    return internal;
}

fn needsFile(op: Op) bool {
    return switch (op) {
        .READV, .WRITEV, .FSYNC, .READ_FIXED, .WRITE_FIXED, .POLL_ADD, .SENDMSG, .RECVMSG, .ACCEPT, .CONNECT, .READ, .WRITE, .SEND, .RECV, .SHUTDOWN, .MSG_RING, .URING_CMD, .SEND_ZC, .SENDMSG_ZC, .FTRUNCATE, .BIND, .LISTEN => true,
        else => false,
    };
}

fn needsSocket(op: Op) bool {
    return switch (op) {
        .SENDMSG, .RECVMSG, .ACCEPT, .CONNECT, .SEND, .RECV, .SHUTDOWN, .SEND_ZC, .SENDMSG_ZC, .BIND, .LISTEN => true,
        else => false,
    };
}

/// The kernel's operations up to `IORING_OP_LISTEN` (6.11).
const ops_known = @backingInt(Op.LISTEN) + 1;

fn emulated(op: Op) bool {
    return switch (op) {
        .SYMLINKAT, .SYNC_FILE_RANGE, .FALLOCATE, .FADVISE, .MADVISE, .SPLICE, .TEE, .FSETXATTR, .SETXATTR, .FGETXATTR, .GETXATTR, .READ_MULTISHOT, .FUTEX_WAITV, .FIXED_FD_INSTALL => false,
        else => true,
    };
}

// --- the workers ---------------------------------------------------------------------------------

const Which = struct { ring: u8, gen: u32 };

fn watch(s: *Sim, ring: *Ring, index: u8) void {
    if (ring.watched) return s.wakeNetwork();
    const which: Which = .{ .ring = index, .gen = ring.gen };
    ring.watched = s.spawnWorker(work, std.mem.asBytes(&which)) != null;
}

fn work(context: *const anyopaque) void {
    const which = @as(*align(1) const Which, @ptrCast(context)).*;
    const s = Sim.activeOrNull() orelse return;
    s.emulating().* += 1;
    const st = state orelse return;
    defer purge(s);
    const ring = &st.rings[which.ring];
    while (ring.used and ring.gen == which.gen) {
        var deadline: ?u64 = null;
        purge(s);
        if (!ring.used or ring.gen != which.gen) return;
        const r = step(s, st, ring, which.ring, &deadline) orelse {
            if (ring.used and ring.gen == which.gen and ring.live == runningOf(st, which.ring)) {
                ring.watched = false;
                return;
            }
            _ = sysfd.wait(s, deadline);
            _ = s.wasSignaled();
            continue;
        };
        r.state = .running;
        r.task = s.current;
        ring.watched = false;
        if (ring.live > runningOf(st, which.ring)) watch(s, ring, which.ring);
        attempt(s, st, ring, r, which);
        // Another worker may have looked while this one had the request, or
        // waits for one to be done.
        s.wakeNetwork();
        if (!ring.used or ring.gen != which.gen or ring.watched) return;
        ring.watched = true;
    }
}

/// Waits in its worker for as long as it takes.
fn blocks(r: *const Request) bool {
    return r.op() == .FUTEX_WAIT or r.op() == .WAITID;
}

/// Tasks that do requests that end by themselves: half of what there is at
/// most, the rest is the program's.
fn workers(st: *State) usize {
    var n: usize = 0;
    for (st.requests[0..st.high]) |*r| n += @intFromBool(r.used and r.state == .running and !blocks(r));
    return n;
}

fn runningOf(st: *State, index: u8) u32 {
    var n: u32 = 0;
    for (st.requests[0..st.high]) |*r| n += @intFromBool(r.used and !r.dead and r.ring == index and r.state == .running);
    return n;
}

/// Does what can be done without a call, and gives the next request to
/// run; with none, when a timeout is due.
fn step(s: *Sim, st: *State, ring: *Ring, index: u8, deadline: *?u64) ?*Request {
    var again = true;
    var ready: ?*Request = null;
    while (again) {
        again = false;
        ready = null;
        deadline.* = null;
        // By age: a cancellation comes after what it is for.
        var from: u64 = 0;
        while (next(st, index, from)) |r| {
            from = r.seq + 1;
            const gen = ring.gen;
            switch (r.state) {
                .queued => if (mayBegin(st, r)) {
                    begin(s, st, @intCast((@intFromPtr(r) - @intFromPtr(&st.requests)) / @sizeOf(Request)));
                    from = r.seq;
                },
                .guarding => again = expired(s, st, ring, r, deadline) or again,
                .linked, .running => {},
                .armed => switch (r.op()) {
                    .TIMEOUT => again = expired(s, st, ring, r, deadline) or again,
                    .POLL_ADD => again = polled(s, st, ring, r, deadline) or again,
                    else => {
                        // Polls first: they see what woke them, whoever takes
                        // it then.
                        if (ready != null) continue;
                        if (!r.tried) {
                            ready = r;
                            continue;
                        }
                        const mask = sysemu.descriptorMask(s, r.fd);
                        if (!Moment.same(r.stale, .now(s)) and mask & (r.waits_for | sysfd.poll_err | sysfd.poll_hup | sysfd.poll_nval) != 0) ready = r;
                    },
                },
            }
            if (!ring.used or ring.gen != gen) return null;
        }
    }
    if (ready) |r| if (blocks(r) or workers(st) < @max(1, (s.tasks.len - 1) / 2)) return r;
    // A timer's descriptor that is waited on is ready at a time.
    // What is on its way to a socket is there at one.
    deadline.* = sysfd.earliest(deadline.*, sysfd.earliest(sysfd.nextTimerAfter(s), s.net.nextEventAfter(s.now_ns)));
    return null;
}

/// The oldest of a ring's from `seq` on.
fn next(st: *State, index: u8, seq: u64) ?*Request {
    const list = st.order[0..st.order_len];
    var from = std.sort.lowerBound(Place, list, seq, struct {
        fn f(want: u64, p: Place) std.math.Order {
            return std.math.order(want, p.seq);
        }
    }.f);
    while (from < list.len) : (from += 1) {
        const r = &st.requests[list[from].i];
        if (r.used and !r.dead and r.ring == index and r.seq == list[from].seq) return r;
    }
    return null;
}

/// Forgets the places of requests that are over.
fn tidy(st: *State) void {
    var n: u32 = 0;
    for (st.order[0..st.order_len]) |p| {
        const r = &st.requests[p.i];
        if (!r.used or r.seq != p.seq) continue;
        st.order[n] = p;
        n += 1;
    }
    st.order_len = n;
}

fn mayBegin(st: *State, r: *const Request) bool {
    if (!st.drains) return true;
    for (st.requests[0..st.high]) |*o| {
        if (o.used and !o.dead and o.ring == r.ring and o.seq < r.seq and (r.drain or o.drain)) return false;
    }
    return true;
}

/// Ends the timeouts that have seen the completions they were waiting for.
fn expireCounted(s: *Sim, st: *State, ring: *Ring, index: u8) void {
    var from: u64 = 0;
    while (next(st, index, from)) |r| {
        from = r.seq + 1;
        if (r.state != .armed or r.op() != .TIMEOUT) continue;
        if (r.target) |t| if (ring.events >= t) finish(s, st, r, 0, 0);
    }
}

/// A timeout whose time has come, or whose completions have.
fn expired(s: *Sim, st: *State, ring: *Ring, r: *Request, deadline: *?u64) bool {
    if (r.target) |t| if (ring.events >= t) {
        finish(s, st, r, 0, 0);
        return true;
    };
    const now = r.timer.settle(s);
    if (r.timer.ticks == 0) {
        deadline.* = sysfd.earliest(deadline.*, r.timer.due(s, now));
        return false;
    }
    r.timer.ticks -= 1;
    if (r.op() == .LINK_TIMEOUT) {
        const for_whom = &st.requests[r.guards];
        r.guards = none;
        for_whom.next = r.next;
        r.next = none;
        const rc = cancelOne(s, st, for_whom);
        finish(s, st, r, if (rc == 0) err(.TIME) else rc, 0);
        return true;
    }
    if (r.sqe.op_flags & timeout_multishot != 0 and r.repeats != 1) {
        if (r.repeats > 0) r.repeats -= 1;
        post(s, st, ring, r.ring, .{ .user_data = r.sqe.user_data, .res = err(.TIME), .flags = cqe_more }, true);
        return true;
    }
    if (r.sqe.op_flags & timeout_success != 0) end(s, st, r, err(.TIME), 0) else finish(s, st, r, err(.TIME), 0);
    return true;
}

fn polled(s: *Sim, st: *State, ring: *Ring, r: *Request, deadline: *?u64) bool {
    _ = deadline;
    if (r.fd < 0) {
        finish(s, st, r, err(.BADF), 0);
        return true;
    }
    if (sysfd.isEpoll(r.fd)) {
        syscalls.noteStray(425);
        finish(s, st, r, err(.INVAL), 0);
        return true;
    }
    const wanted: u16 = @truncate(r.sqe.op_flags | sysfd.poll_err | sysfd.poll_hup | sysfd.poll_rdhup);
    var mask = sysemu.descriptorMask(s, r.fd) & wanted;
    const activity = sysemu.activityOf(r.fd);
    if (mask == 0) {
        // A file has nothing to wait on.
        if (!sysfd.isFd(r.fd) and !sysnet.isSocketFd(r.fd)) {
            finish(s, st, r, err(.INVAL), 0);
            return true;
        }
        r.seen = 0;
        r.tried = true;
        return false;
    }
    if (r.orphaned and r.tried) {
        finish(s, st, r, err(.CANCELED), 0);
        return true;
    }
    // A ring that wakes one says no more than this.
    if (r.tried and sysfd.isRing(r.fd)) mask &= sysfd.poll_in;
    if (r.sqe.len & 1 == 0) {
        finish(s, st, r, mask, 0);
        return true;
    }
    if (mask & ~r.seen == 0 and r.activity == activity) return false;
    r.seen = mask;
    r.activity = activity;
    post(s, st, ring, r.ring, .{ .user_data = r.sqe.user_data, .res = mask, .flags = cqe_more }, false);
    return true;
}

/// One attempt at a request, and what comes of it.
fn attempt(s: *Sim, st: *State, ring: *Ring, r: *Request, which: Which) void {
    // Others may be done first.
    s.yieldPoint();
    while (true) {
        const before: Moment = .now(s);
        const o: Outcome = if (r.dead or r.canceled or r.orphaned and r.tried) .{ .res = err(.CANCELED) } else run(s, st, ring, r);
        _ = s.wasSignaled();
        if (r.dead or !ring.used or ring.gen != which.gen) {
            r.used = false;
            purge(s);
            return;
        }
        const waits = o.res == err(.AGAIN) and !o.last or o.res == err(.INTR);
        if (waits and !r.canceled) {
            r.tried = true;
            r.stale = before;
            r.waits_for = o.waits_for;
            // Others may have a receive's buffer meanwhile, not a read's.
            if (r.done == 0) if (r.picked) |p| if (p.mapped or r.op() == .RECV or r.op() == .RECVMSG) {
                putBack(st, ring, p);
                r.picked = null;
            };
            r.state = .armed;
            r.task = 0;
            return;
        }
        if (o.more and !r.canceled) {
            post(s, st, ring, r.ring, .{ .user_data = r.sqe.user_data, .res = o.res, .flags = o.flags | cqe_more }, false);
            if (o.empty) {
                r.tried = true;
                // The stream's end is something too.
                r.stale = if (sysemu.descriptorMask(s, r.fd) & sysfd.poll_in == 0) .now(s) else null;
                r.waits_for = sysfd.poll_in;
                r.state = .armed;
                r.task = 0;
                return;
            }
            s.yieldPoint();
            continue;
        }
        const res = if (waits) err(.CANCELED) else o.res;
        if (o.short) setFailed(r);
        if (res != err(.CANCELED)) r.picked = null;
        if (o.notifies) {
            const cqe: Cqe = .{ .user_data = r.sqe.user_data, .res = 0, .flags = cqe_notif };
            const index = r.ring;
            finish(s, st, r, res, o.flags | cqe_more);
            // The bytes are gone out only now.
            s.yieldPoint();
            if (ring.used and ring.gen == which.gen) post(s, st, ring, index, cqe, false);
            return;
        }
        return finish(s, st, r, res, o.flags);
    }
}

const Outcome = struct {
    res: i32,
    flags: u32 = 0,
    /// Another comes.
    more: bool = false,
    /// Not before there is something again.
    empty: bool = false,
    /// `EAGAIN` is the answer.
    last: bool = false,
    /// Less than was asked for: a chain ends there.
    short: bool = false,
    notifies: bool = false,
    waits_for: u16 = sysfd.poll_in,
};

fn call(number: u64, args: [6]u64) i64 {
    const rc = sysemu.emulate(number, &args) orelse {
        syscalls.noteStray(number);
        return err(.INVAL);
    };
    if (rc == syscalls.refused) {
        syscalls.noteStray(number);
        return err(.INVAL);
    }
    return @bitCast(rc);
}

fn word(fd: i32) u64 {
    return @as(u32, @bitCast(fd));
}

fn plain(number: u64, args: [6]u64) Outcome {
    return .{ .res = @intCast(call(number, args)) };
}

fn run(s: *Sim, st: *State, ring: *Ring, r: *Request) Outcome {
    const q = &r.sqe;
    const op = r.op();
    if (needsFile(op) and r.fd == closed_fd) return .{ .res = err(.BADF) };
    const fd = word(r.fd);
    if (needsSocket(op) and !sysfd.isFd(r.fd) and !sysnet.isSocketFd(r.fd)) return .{ .res = err(.NOTSOCK) };
    switch (op) {
        .NOP => return .{ .res = if (q.op_flags & 1 != 0) @bitCast(q.len) else 0 },
        .READ, .WRITE, .READV, .WRITEV, .READ_FIXED, .WRITE_FIXED => return transfer(s, st, ring, r),
        .FSYNC => return plain(if (q.op_flags & 1 != 0) 75 else 74, .{ fd, 0, 0, 0, 0, 0 }),
        .FTRUNCATE => return plain(77, .{ fd, q.off, 0, 0, 0, 0 }),
        .ASYNC_CANCEL => {
            var target: i32 = -1;
            if (q.op_flags & cancel_fd != 0) {
                target = hold(s, ring, q.fd, q.op_flags & cancel_fd_fixed != 0 or q.flags & sqe_fixed_file != 0);
                if (target == closed_fd) return .{ .res = err(.BADF) };
            }
            return .{ .res = cancelMatching(s, st, r.ring, r, q.addr, target, q.op_flags, q.len) };
        },
        .POLL_REMOVE, .TIMEOUT_REMOVE => {
            // What came before it in its chain has been counted.
            if (r.after) expireCounted(s, st, ring, r.ring);
            return change(s, st, r);
        },
        .ACCEPT => return accept(s, ring, r),
        .CONNECT => {
            if (!r.connecting) {
                const rc = call(42, .{ fd, q.addr, q.off, 0, 0, 0 });
                if (rc != err(.INPROGRESS) and rc != err(.AGAIN)) return .{ .res = @intCast(rc) };
                r.connecting = true;
                return .{ .res = err(.AGAIN), .waits_for = sysfd.poll_out };
            }
            var value: i32 = 0;
            var len: u32 = 4;
            const rc = call(55, .{ fd, 1, 4, @intFromPtr(&value), @intFromPtr(&len), 0 }); // SO_ERROR
            return .{ .res = if (rc < 0) @intCast(rc) else -value };
        },
        .SEND, .SEND_ZC, .SENDMSG, .SENDMSG_ZC => return sends(s, st, ring, r),
        .RECV, .RECVMSG => return receives(s, st, ring, r),
        .SHUTDOWN => return plain(48, .{ fd, q.len, 0, 0, 0, 0 }),
        .BIND => return plain(49, .{ fd, q.addr, q.off, 0, 0, 0 }),
        .LISTEN => return plain(50, .{ fd, q.len, 0, 0, 0, 0 }),
        .SOCKET => return makes(s, ring, r, 41, .{ word(q.fd), q.off, q.len, 0, 0, 0 }),
        .OPENAT, .OPENAT2 => return makes(s, ring, r, 257, .{ word(q.fd), q.addr, q.op_flags, q.off, 0, 0 }),
        .CLOSE => {
            if (q.file_index == 0) {
                if (sysfd.ringOf(s, q.fd) != null) return .{ .res = err(.BADF) };
                return plain(3, .{ word(q.fd), 0, 0, 0, 0, 0 });
            }
            const n = q.file_index - 1;
            if (!ring.has_files) return .{ .res = err(.NXIO) };
            if (n >= ring.files_len) return .{ .res = err(.INVAL) };
            if (ring.files[n] < 0) return .{ .res = err(.BADF) };
            replace(ring, n, -1);
            return .{ .res = 0 };
        },
        .STATX => return plain(332, .{ word(q.fd), q.addr, q.op_flags, q.len, q.off, 0 }),
        .UNLINKAT => return plain(263, .{ word(q.fd), q.addr, q.op_flags, 0, 0, 0 }),
        .RENAMEAT => return plain(316, .{ word(q.fd), q.addr, q.len, q.off, q.op_flags, 0 }),
        .LINKAT => return plain(265, .{ word(q.fd), q.addr, q.len, q.off, q.op_flags, 0 }),
        .MKDIRAT => return plain(258, .{ word(q.fd), q.addr, q.len, 0, 0, 0 }),
        .EPOLL_CTL => if (!sysfd.isEpoll(sysemu.internalOf(s, q.fd))) {
            const on: i32 = @bitCast(@as(u32, @truncate(q.off)));
            const kind = sysemu.descriptorKind(s, on);
            if (sysemu.descriptorKind(s, q.fd) == .closed or q.fd < 0 or kind == .closed or on < 0) return .{ .res = err(.BADF) };
            return .{ .res = err(if (kind == .file) .PERM else .INVAL) };
        } else return plain(233, .{ word(q.fd), q.len, q.off, q.addr, 0, 0 }),
        .PROVIDE_BUFFERS => return .{ .res = provide(s, st, ring, q) },
        .REMOVE_BUFFERS => {
            const g = groupOf(ring, q.buf_index) orelse return .{ .res = err(.NOENT) };
            if (g.mapped != null) return .{ .res = err(.INVAL) };
            var n: i32 = 0;
            while (n < q.fd) : (n += 1) if (takeProvided(st, g) == null) break;
            return .{ .res = n };
        },
        .FILES_UPDATE => {
            if (!ring.has_files) return .{ .res = err(.NXIO) };
            if (q.off != alloc_slot and @as(u64, @as(u32, @truncate(q.off))) + q.len > ring.files_len) return .{ .res = err(.INVAL) };
            if (q.addr == 0) return .{ .res = err(.FAULT) };
            const list: [*]align(1) i32 = @ptrFromInt(q.addr);
            if (q.off != alloc_slot) return .{ .res = @intCast(@as(i64, @bitCast(updateFiles(s, ring, @truncate(q.off), list[0..q.len])))) };
            // Each into a slot that is free, whose number takes its place.
            if (!ring.has_files) return .{ .res = err(.NXIO) };
            for (list[0..q.len], 0..) |*f, i| {
                const got = hold(s, ring, f.*, false);
                const n = if (got == closed_fd) null else freeSlot(ring);
                if (n == null) return .{ .res = if (i > 0) @intCast(i) else err(if (got == closed_fd) .BADF else .NFILE) };
                replace(ring, n.?, got);
                f.* = @intCast(n.?);
            }
            return .{ .res = @intCast(q.len) };
        },
        .MSG_RING => {
            const to = sysfd.ringOf(s, r.fd) orelse return .{ .res = err(.BADFD) };
            if (q.addr != 0) return .{ .res = err(.INVAL) };
            const other = &st.rings[to];
            if (!other.enabled) return .{ .res = err(.BADFD) };
            const flags: u32 = if (q.op_flags & 2 != 0) q.file_index else 0;
            if (q.file_index != 0 and q.op_flags & 2 == 0) return .{ .res = err(.INVAL) };
            post(s, st, other, to, .{ .user_data = q.off, .res = @bitCast(q.len), .flags = flags }, false);
            return .{ .res = 0 };
        },
        .URING_CMD => {
            // On a socket: `cmd_op` is the lower half of `off`.
            const which: u32 = @truncate(q.off);
            const level: u32 = @truncate(q.addr);
            const name: u32 = @truncate(q.addr >> 32);
            switch (which) {
                0 => {
                    // Not of a Unix-domain socket.
                    if (sysfd.isFd(r.fd)) return .{ .res = err(.OPNOTSUPP) };
                    var value: i32 = 0;
                    const rc = call(16, .{ fd, 0x541B, @intFromPtr(&value), 0, 0, 0 });
                    return .{ .res = if (rc < 0) @intCast(rc) else value };
                },
                2 => {
                    var len: u32 = q.file_index;
                    const rc = call(55, .{ fd, level, name, q.addr3, @intFromPtr(&len), 0 });
                    return .{ .res = if (rc < 0) @intCast(rc) else @intCast(len) };
                },
                3 => return plain(54, .{ fd, level, name, q.addr3, q.file_index, 0 }),
                else => return .{ .res = err(.OPNOTSUPP) },
            }
        },
        .FUTEX_WAIT => {
            const private: u64 = word(q.fd) & 0x80;
            const rc = call(202, .{ q.addr, 9 | private, q.off, 0, 0, q.addr3 });
            return .{ .res = @intCast(rc), .last = true };
        },
        .FUTEX_WAKE => {
            const private: u64 = word(q.fd) & 0x80;
            return plain(202, .{ q.addr, 10 | private, @min(q.off, std.math.maxInt(i32)), 0, 0, q.addr3 });
        },
        .WAITID => return plain(247, .{ q.len, word(q.fd), q.off, q.file_index, 0, 0 }),
        else => return .{ .res = err(.INVAL) },
    }
}

/// `read` and `write` and their kin.
fn transfer(s: *Sim, st: *State, ring: *Ring, r: *Request) Outcome {
    const q = &r.sqe;
    const reads = switch (r.op()) {
        .READ, .READV, .READ_FIXED => true,
        else => false,
    };
    if (q.op_flags != 0) {
        syscalls.noteStray(if (reads) 327 else 328);
        return .{ .res = err(.OPNOTSUPP) };
    }
    const waits_for: u16 = if (reads) sysfd.poll_in else sysfd.poll_out;
    var one = [1]Vec{.{ .base = q.addr, .len = q.len }};
    var list: []align(1) const Vec = &one;
    switch (r.op()) {
        .READV, .WRITEV => list = if (q.len == 0) &.{} else @as([*]align(1) const Vec, @ptrFromInt(q.addr))[0..q.len],
        .READ_FIXED, .WRITE_FIXED => if (!registered(ring, q.buf_index, q.addr, q.len)) return .{ .res = err(.FAULT) },
        else => {},
    }
    if (q.flags & sqe_buffer_select != 0) {
        if (list.len == 1 and r.op() == .READV) one[0].len = list[0].len;
        list = &one;
        const p = pick(s, st, ring, r, &one[0].len) orelse return .{ .res = err(.NOBUFS) };
        one[0].base = p.addr;
    }
    var asked: u64 = 0;
    for (list) |v| asked += v.len;
    const seeks = sysemu.descriptorKind(s, r.fd) == .file;
    if (q.off != 0 and q.off != std.math.maxInt(u64) and (sysnet.isSocketFd(r.fd) or sysfd.isSocket(r.fd))) return .{ .res = err(.SPIPE) };
    var rc: i64 = 0;
    if (r.fd <= 2 and r.fd >= 0) {
        // The test's own output, as `write` of it.
        if (reads) {
            syscalls.noteStray(0);
            return .{ .res = err(.INVAL) };
        }
        rc = @bitCast(sysemu.real(20, word(r.fd), @intFromPtr(list.ptr), list.len, 0, 0, 0));
    } else if (seeks and q.off != std.math.maxInt(u64)) {
        rc = call(if (reads) 295 else 296, .{ word(r.fd), @intFromPtr(list.ptr), list.len, q.off, 0, 0 });
    } else if (list.len == 1) {
        rc = call(if (reads) 0 else 1, .{ word(r.fd), list[0].base, list[0].len, 0, 0, 0 });
    } else rc = call(if (reads) 19 else 20, .{ word(r.fd), @intFromPtr(list.ptr), list.len, 0, 0, 0 });
    // Of a file all is done, as the kernel does it, short of its end or an
    // error.
    if (seeks and rc > 0 and rc < asked) rc = rest(r, list, reads, @intCast(rc));
    if (rc == err(.PIPE) and !reads) syssignal.brokenPipeOf(s);
    var flags: u32 = 0;
    if (r.picked != null and rc != err(.AGAIN)) flags = usePicked(st, ring, r, rc, true);
    return .{ .res = @intCast(rc), .flags = flags, .waits_for = waits_for, .short = rc >= 0 and rc != asked };
}

/// Goes on after the first `begun` bytes of `list`, and gives how many
/// there are in all.
fn rest(r: *Request, list: []align(1) const Vec, reads: bool, begun: u64) i64 {
    var done = begun;
    var before: u64 = 0;
    for (list) |v| {
        defer before += v.len;
        while (done < before + v.len) {
            const into = done - before;
            const rc = if (r.sqe.off != std.math.maxInt(u64))
                call(if (reads) 17 else 18, .{ word(r.fd), v.base + into, v.len - into, r.sqe.off + done, 0, 0 })
            else
                call(if (reads) 0 else 1, .{ word(r.fd), v.base + into, v.len - into, 0, 0, 0 });
            if (rc <= 0) return @intCast(done);
            done += @intCast(rc);
        }
    }
    return @intCast(done);
}

fn registered(ring: *const Ring, index: u16, addr: u64, len: u64) bool {
    if (!ring.has_buffers or index >= ring.buffers_len) return false;
    const b = ring.buffers[index];
    return addr >= b.base and addr +| len <= b.base + b.len;
}

/// Unread bytes behind what was just received.
fn moreThere(r: *Request) bool {
    var n: i32 = 0;
    const rc = sysemu.emulate(16, &.{ word(r.fd), 0x541B, @intFromPtr(&n), 0, 0, 0 }) orelse return false;
    return rc == 0 and n > 0;
}

const msg_dontwait = 0x40;
const msg_waitall = 0x100;
const msg_nosignal = 0x4000;

fn sends(s: *Sim, st: *State, ring: *Ring, r: *Request) Outcome {
    const q = &r.sqe;
    const zero_copy = r.op() == .SEND_ZC or r.op() == .SENDMSG_ZC;
    const flags = (q.op_flags | msg_nosignal | msg_dontwait) & ~@as(u32, msg_waitall);
    const all = q.op_flags & msg_waitall != 0;
    // Not of a Unix-domain socket.
    if (zero_copy and sysfd.isFd(r.fd)) return .{ .res = err(.OPNOTSUPP), .notifies = true };
    var asked: u64 = 0;
    var rc: i64 = 0;
    if (r.op() == .SEND or r.op() == .SEND_ZC) {
        if (q.ioprio & 4 != 0 and !registered(ring, q.buf_index, q.addr, q.len)) return .{ .res = err(.FAULT), .notifies = zero_copy };
        asked = q.len;
        var addr = q.addr;
        if (q.flags & sqe_buffer_select != 0) {
            const p = pick(s, st, ring, r, &asked) orelse return .{ .res = err(.NOBUFS) };
            addr = p.addr;
        }
        rc = call(44, .{ word(r.fd), addr + r.done, asked - r.done, flags, q.off, if (q.off != 0) q.file_index & 0xffff else 0 });
    } else {
        const m: *align(1) Msghdr = @ptrFromInt(q.addr);
        const list = if (m.iovlen == 0) &.{} else @as([*]align(1) Vec, @ptrFromInt(m.iov))[0..@intCast(m.iovlen)];
        for (list) |v| asked += v.len;
        rc = call(46, .{ word(r.fd), q.addr, flags, 0, 0, 0 });
        if (all and rc > 0) advance(m, @intCast(rc));
        asked += r.done;
    }
    if (rc > 0) {
        r.done += @intCast(rc);
        if (all and r.done < asked) return sends(s, st, ring, r);
        rc = @intCast(r.done);
    } else if (rc == err(.AGAIN) and q.op_flags & msg_dontwait == 0) {
        return .{ .res = err(.AGAIN), .waits_for = sysfd.poll_out };
    } else if (r.done > 0) rc = @intCast(r.done);
    var out: Outcome = .{ .res = @intCast(rc), .last = true, .short = all and rc >= 0 and rc != asked, .notifies = zero_copy };
    if (r.picked != null) out.flags = usePicked(st, ring, r, rc, true);
    return out;
}

/// The first `n` bytes of a message's vectors are done.
fn advance(m: *align(1) Msghdr, n: u64) void {
    var left = n;
    while (m.iovlen > 0) {
        const v: *align(1) Vec = @ptrFromInt(m.iov);
        if (left < v.len) {
            v.base += left;
            v.len -= left;
            return;
        }
        left -= v.len;
        m.iov += 16;
        m.iovlen -= 1;
    }
}

fn receives(s: *Sim, st: *State, ring: *Ring, r: *Request) Outcome {
    const q = &r.sqe;
    const multishot = r.op() == .RECV and q.ioprio & 2 != 0;
    const all = q.op_flags & msg_waitall != 0;
    const flags = (q.op_flags | msg_dontwait) & ~@as(u32, msg_waitall);
    // The kernel tries under the ring's lock, and gives a buffer back before
    // another request could miss it: with nothing to receive none is taken,
    // but one must be there.
    const comes = sysfd.poll_in | sysfd.poll_err | sysfd.poll_hup | sysfd.poll_nval | sysfd.poll_rdhup;
    if (q.flags & sqe_buffer_select != 0 and r.picked == null and q.op_flags & msg_dontwait == 0 and
        sysemu.descriptorMask(s, r.fd) & comes == 0) return .{ .res = err(if (hasBuffer(ring, q.buf_index)) .AGAIN else .NOBUFS) };
    var asked: u64 = 0;
    var rc: i64 = 0;
    if (r.op() == .RECV) {
        var addr = q.addr + r.done;
        var len: u64 = q.len - r.done;
        if (q.flags & sqe_buffer_select != 0) {
            len = q.len;
            const p = pick(s, st, ring, r, &len) orelse return .{ .res = err(.NOBUFS) };
            addr = p.addr + r.done;
            len -= r.done;
        }
        asked = len + r.done;
        rc = call(45, .{ word(r.fd), addr, len, flags, 0, 0 });
    } else {
        var m = @as(*align(1) Msghdr, @ptrFromInt(q.addr)).*;
        var one: [1]Vec = undefined;
        if (q.flags & sqe_buffer_select != 0) {
            if (m.iovlen > 1) return .{ .res = err(.INVAL) };
            var len: u64 = if (m.iovlen == 1) @as(*align(1) const Vec, @ptrFromInt(m.iov)).len else 0;
            const p = pick(s, st, ring, r, &len) orelse return .{ .res = err(.NOBUFS) };
            one[0] = .{ .base = p.addr + r.done, .len = len - r.done };
            asked = len;
            m.iov = @intFromPtr(&one);
            m.iovlen = 1;
        } else for (0..@intCast(m.iovlen)) |i| {
            asked += @as([*]align(1) const Vec, @ptrFromInt(m.iov))[i].len;
        }
        rc = call(47, .{ word(r.fd), @intFromPtr(&m), flags, 0, 0, 0 });
        if (rc >= 0) {
            const user: *align(1) Msghdr = @ptrFromInt(r.user_msg);
            user.namelen = m.namelen;
            user.controllen = m.controllen;
            user.flags = m.flags;
            if (r.picked == null and all) {
                advance(@ptrFromInt(q.addr), @intCast(rc));
                asked += r.done;
            }
        }
    }
    if (rc > 0) {
        r.done += @intCast(rc);
        if (all and r.done < asked) return receives(s, st, ring, r);
        rc = @intCast(r.done);
    } else if (rc == err(.AGAIN) and q.op_flags & msg_dontwait == 0) {
        return .{ .res = err(.AGAIN) };
    } else if (r.done > 0) rc = @intCast(r.done);
    var out: Outcome = .{ .res = @intCast(rc), .last = true, .short = all and rc >= 0 and rc != asked };
    if (r.picked != null) out.flags = usePicked(st, ring, r, rc, false);
    if (rc > 0 and moreThere(r)) out.flags |= cqe_nonempty;
    if (multishot and rc > 0) {
        out.more = true;
        out.empty = out.flags & cqe_nonempty == 0;
        r.done = 0;
    }
    return out;
}

const accept_multishot = 1;
const accept_dontwait = 2;

fn accept(s: *Sim, ring: *Ring, r: *Request) Outcome {
    const q = &r.sqe;
    const multishot = q.ioprio & accept_multishot != 0;
    var o = makes(s, ring, r, 288, .{ word(r.fd), q.addr, q.off, q.op_flags, 0, 0 });
    if (o.res == err(.AGAIN)) o.last = q.ioprio & accept_dontwait != 0;
    o.more = multishot and o.res >= 0;
    return o;
}

/// A call that makes a descriptor: given a number, or put into the ring's
/// table (`file_index`).
fn makes(s: *Sim, ring: *Ring, r: *Request, number: u64, args: [6]u64) Outcome {
    const q = &r.sqe;
    if (q.file_index == 0) return plain(number, args);
    if (!ring.has_files) return .{ .res = err(.NXIO) };
    if (q.file_index != alloc_slot and q.file_index - 1 >= ring.files_len) return .{ .res = err(.INVAL) };
    const rc: i64 = @bitCast(sysemu.unnumbered(s, number, &args) orelse {
        syscalls.noteStray(number);
        return .{ .res = err(.INVAL) };
    });
    if (rc < 0) return .{ .res = @intCast(rc) };
    const fd: i32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(rc)))));
    if (r.dead) {
        // The ring was closed meanwhile, and another may be in its place.
        sysemu.closeInternal(s, fd);
        return .{ .res = err(.CANCELED) };
    }
    if (q.file_index != alloc_slot) {
        replace(ring, q.file_index - 1, fd);
        return .{ .res = 0 };
    }
    const n = freeSlot(ring) orelse {
        sysemu.closeInternal(s, fd);
        return .{ .res = err(.NFILE) };
    };
    replace(ring, n, fd);
    return .{ .res = @intCast(n) };
}

fn freeSlot(ring: *Ring) ?u32 {
    const end_ = ring.alloc_from + ring.alloc_len;
    if (ring.alloc_next < end_) for (ring.alloc_next..end_) |n| if (ring.files[n] < 0) return @intCast(n);
    for (ring.alloc_from..end_) |n| if (ring.files[n] < 0) return @intCast(n);
    return null;
}

fn replace(ring: *Ring, n: u32, fd: i32) void {
    const old = ring.files[n];
    ring.files[n] = fd;
    if (old >= 0) {
        ring.alloc_next = n;
        orphan(state.?, ring.node, old);
    }
    if (fd >= 0) ring.alloc_next = n + 1;
}

/// `POLL_REMOVE` and `TIMEOUT_REMOVE`: ends one, or gives it other events,
/// another time, another name.
fn change(s: *Sim, st: *State, r: *Request) Outcome {
    const q = &r.sqe;
    const polls = r.op() == .POLL_REMOVE;
    const links = !polls and q.op_flags & timeout_link_update != 0;
    const x: *Request = for (st.requests[0..st.high]) |*x| {
        if (!x.used or x.dead or x.ring != r.ring or x.sqe.user_data != q.addr) continue;
        if (polls and x.op() == .POLL_ADD and x.state == .armed) break x;
        if (!polls and !links and x.op() == .TIMEOUT and x.state == .armed) break x;
        if (links and x.op() == .LINK_TIMEOUT and x.state == .guarding) break x;
    } else return .{ .res = err(.NOENT) };
    if (polls) {
        if (q.len & 6 == 0) {
            finish(s, st, x, err(.CANCELED), 0);
            return .{ .res = 0 };
        }
        if (q.len & 2 != 0) {
            x.sqe.op_flags = q.op_flags;
            x.sqe.len = q.len & 1;
            x.seen = 0;
        }
        if (q.len & 4 != 0) x.sqe.user_data = q.off;
    } else if (q.op_flags & (timeout_update | timeout_link_update) == 0) {
        finish(s, st, x, err(.CANCELED), 0);
    } else {
        const spec: *const [2]i64 = @ptrCast(&r.copy);
        setTimer(s, x, spec.*, q.op_flags & ~@as(u32, timeout_multishot));
        x.target = null;
    }
    s.wakeNetwork();
    return .{ .res = 0 };
}

// --- buffers the kernel picks ----------------------------------------------------------------------

fn groupOf(ring: *Ring, id: u16) ?*Group {
    for (&ring.groups) |*g| if (g.used and g.id == id) return g;
    return null;
}

fn newGroup(s: *Sim, ring: *Ring, id: u16) ?*Group {
    if (groupOf(ring, id)) |g| return g;
    for (&ring.groups) |*g| if (!g.used) {
        g.* = .{ .used = true, .id = id };
        return g;
    };
    s.limitHit(.sys_ring_buffers, ring.node);
    return null;
}

fn provide(s: *Sim, st: *State, ring: *Ring, q: *const Sqe) i32 {
    const g = newGroup(s, ring, q.buf_index) orelse return err(.NOMEM);
    if (g.mapped != null) return err(.INVAL);
    for (0..@intCast(q.fd)) |i| {
        const n: u16 = for (&st.provided, 0..) |*p, n| {
            if (!p.used) break @intCast(n);
        } else {
            s.limitHit(.sys_ring_buffers, ring.node);
            return if (i > 0) 0 else err(.NOMEM);
        };
        st.provided[n] = .{ .used = true, .bid = @truncate(q.off + i), .addr = q.addr + i * @as(u64, q.len), .len = q.len };
        if (g.last == none) g.first = n else st.provided[g.last].next = n;
        g.last = n;
    }
    return 0;
}

fn takeProvided(st: *State, g: *Group) ?Provided {
    if (g.first == none) return null;
    const p = st.provided[g.first];
    st.provided[g.first] = .{};
    g.first = p.next;
    if (p.next == none) g.last = none;
    return p;
}

/// The buffer a request reads into, which stays its own until it is used
/// or given back. `len`: how much is asked for (0 for as much as there is
/// room), and what it comes to.
fn pick(s: *Sim, st: *State, ring: *Ring, r: *Request, len: *u64) ?Picked {
    if (r.dead) return null;
    if (r.picked == null) {
        const g = groupOf(ring, r.sqe.buf_index) orelse return null;
        if (g.mapped) |bufs| {
            if (g.head == g.tail()) return null;
            const b = &bufs[g.head & (g.entries - 1)];
            r.picked = .{ .group = g.id, .bid = b.bid, .addr = b.addr, .len = b.len, .mapped = true, .partly = g.partly };
            g.head +%= 1;
        } else {
            const p = takeProvided(st, g) orelse return null;
            r.picked = .{ .group = g.id, .bid = p.bid, .addr = p.addr, .len = p.len, .mapped = false, .partly = false };
        }
        _ = s;
    }
    const p = r.picked.?;
    len.* = if (len.* == 0) p.len else @min(len.*, p.len);
    return p;
}

fn hasBuffer(ring: *Ring, group: u16) bool {
    const g = groupOf(ring, group) orelse return false;
    return if (g.mapped != null) g.head != g.tail() else g.first != none;
}

/// The call is made: the completion's flags for its buffer. `kept`: one
/// that got nothing is used up all the same.
fn usePicked(st: *State, ring: *Ring, r: *Request, rc: i64, kept: bool) u32 {
    const p = r.picked.?;
    r.picked = null;
    if (r.dead) return 0;
    if (rc < 0 or (rc == 0 and !kept)) {
        putBack(st, ring, p);
        return 0;
    }
    const flags = cqe_buffer | @as(u32, p.bid) << 16;
    if (!p.partly) return flags;
    // Its rest stays where it is, for the next.
    const g = groupOf(ring, p.group) orelse return flags;
    const bufs = g.mapped orelse return flags;
    if (@as(u64, @intCast(rc)) >= p.len) return flags;
    const b = &bufs[(g.head -% 1) & (g.entries - 1)];
    if (b.bid != p.bid) return flags;
    b.addr += @intCast(rc);
    b.len -= @intCast(rc);
    g.head -%= 1;
    return flags | cqe_buf_more;
}

fn putBack(st: *State, ring: *Ring, p: Picked) void {
    const g = groupOf(ring, p.group) orelse return;
    if (p.mapped) {
        const bufs = g.mapped orelse return;
        // Not if others took one after it: it is lost to the ring.
        if (bufs[(g.head -% 1) & (g.entries - 1)].bid == p.bid) g.head -%= 1;
        return;
    }
    for (&st.provided, 0..) |*x, n| if (!x.used) {
        x.* = .{ .used = true, .bid = p.bid, .addr = p.addr, .len = p.len, .next = g.first };
        g.first = @intCast(n);
        if (g.last == none) g.last = @intCast(n);
        return;
    };
}

// --- io_uring_register -------------------------------------------------------------------------------

fn register(s: *Sim, st: *State, ring: *Ring, op: u32, arg: u64, nr: u32) ?u64 {
    const R = linux.IORING_REGISTER;
    if (ring.issuer) |id| if (id != threadId(s)) return fail(.EXIST);
    switch (@as(R, @fromBackingInt(op))) {
        .REGISTER_BUFFERS => {
            if (arg == 0) return fail(.FAULT);
            if (ring.has_buffers) return fail(.BUSY);
            if (nr == 0) return fail(.INVAL);
            const list: [*]align(1) const Vec = @ptrFromInt(arg);
            return setBuffers(s, ring, list[0..nr]);
        },
        .UNREGISTER_BUFFERS => {
            if (arg != 0 or nr != 0) return fail(.INVAL);
            if (!ring.has_buffers) return fail(.NXIO);
            ring.has_buffers = false;
            return 0;
        },
        .REGISTER_FILES => {
            if (arg == 0) return fail(.FAULT);
            const list: [*]align(1) const i32 = @ptrFromInt(arg);
            if (ring.has_files) return fail(.BUSY);
            if (nr == 0) return fail(.INVAL);
            return setFiles(s, ring, list, nr);
        },
        .REGISTER_FILES2, .REGISTER_BUFFERS2 => {
            if (nr != @sizeOf(linux.io_uring_rsrc_register)) return fail(.INVAL);
            if (arg == 0) return fail(.FAULT);
            const x: *align(1) const linux.io_uring_rsrc_register = @ptrFromInt(arg);
            if (x.nr == 0 or x.resv2 != 0 or x.flags & ~@as(u32, 1) != 0) return fail(.INVAL);
            if (x.tags != 0) return null; // told of by completions: not emulated
            const sparse = x.flags & 1 != 0;
            if (sparse and x.data != 0) return fail(.INVAL);
            if (op == @backingInt(R.REGISTER_FILES2)) {
                if (ring.has_files) return fail(.BUSY);
                return setFiles(s, ring, if (sparse) null else @ptrFromInt(x.data), x.nr);
            }
            if (ring.has_buffers) return fail(.BUSY);
            if (!sparse) return setBuffers(s, ring, @as([*]align(1) const Vec, @ptrFromInt(x.data))[0..x.nr]);
            if (x.nr > buffers_max) return null;
            ring.buffers = @splat(.{});
            ring.buffers_len = x.nr;
            ring.has_buffers = true;
            return 0;
        },
        .UNREGISTER_FILES => {
            if (arg != 0 or nr != 0) return fail(.INVAL);
            if (!ring.has_files) return fail(.NXIO);
            ring.has_files = false;
            for (ring.files[0..ring.files_len]) |f| orphan(st, ring.node, f);
            return 0;
        },
        .REGISTER_FILES_UPDATE, .REGISTER_FILES_UPDATE2, .REGISTER_BUFFERS_UPDATE => {
            if (arg == 0) return if (nr == 0) fail(.INVAL) else fail(.FAULT);
            const x: *align(1) const linux.io_uring_rsrc_update = @ptrFromInt(arg);
            var n = nr;
            if (op != @backingInt(R.REGISTER_FILES_UPDATE)) {
                if (nr != @sizeOf(linux.io_uring_rsrc_update2)) return fail(.INVAL);
                const y: *align(1) const linux.io_uring_rsrc_update2 = @ptrFromInt(arg);
                if (y.resv != 0 or y.resv2 != 0) return fail(.INVAL);
                if (y.tags != 0) return null;
                n = y.nr;
            }
            if (n == 0 or x.resv != 0) return fail(.INVAL);
            if (op == @backingInt(R.REGISTER_BUFFERS_UPDATE)) {
                if (!ring.has_buffers) return fail(.NXIO);
                if (@as(u64, x.offset) + n > ring.buffers_len) return fail(.INVAL);
                const list: [*]align(1) const Vec = @ptrFromInt(x.data);
                for (list[0..n], 0..) |v, i| ring.buffers[x.offset + i] = v;
                return n;
            }
            return updateFiles(s, ring, x.offset, @as([*]align(1) const i32, @ptrFromInt(x.data))[0..n]);
        },
        .REGISTER_EVENTFD, .REGISTER_EVENTFD_ASYNC => {
            if (nr != 1) return fail(.INVAL);
            if (ring.eventfd >= 0) return fail(.BUSY);
            if (arg == 0) return fail(.FAULT);
            const fd = hold(s, ring, @as(*align(1) const i32, @ptrFromInt(arg)).*, false);
            if (fd == closed_fd) return fail(.BADF);
            if (!sysfd.isEvent(fd)) return fail(.INVAL);
            ring.eventfd = fd;
            return 0;
        },
        .UNREGISTER_EVENTFD => {
            if (arg != 0 or nr != 0) return fail(.INVAL);
            if (ring.eventfd < 0) return fail(.NXIO);
            const fd = ring.eventfd;
            ring.eventfd = -1;
            orphan(st, ring.node, fd);
            return 0;
        },
        .REGISTER_PROBE => {
            if (arg == 0 or nr > 256) return fail(.INVAL);
            const room = 16 + @as(usize, nr) * 8;
            const out = @as([*]u8, @ptrFromInt(arg))[0..room];
            for (out) |b| if (b != 0) return fail(.INVAL);
            out[0] = ops_known - 1;
            const n = @min(nr, ops_known);
            out[1] = @intCast(n);
            for (0..n) |i| {
                out[16 + i * 8] = @intCast(i);
                if (emulated(@fromBackingInt(@intCast(i)))) out[18 + i * 8] = 1;
            }
            return 0;
        },
        .REGISTER_ENABLE_RINGS => {
            if (arg != 0 or nr != 0) return fail(.INVAL);
            if (ring.enabled) return fail(.BADFD);
            ring.enabled = true;
            if (ring.flags & setup_single_issuer != 0) ring.issuer = threadId(s);
            return 0;
        },
        .REGISTER_IOWQ_AFF => return if (arg == 0 or nr == 0) fail(.INVAL) else 0,
        .UNREGISTER_IOWQ_AFF => return if (arg != 0 or nr != 0) fail(.INVAL) else 0,
        .REGISTER_IOWQ_MAX_WORKERS => {
            if (arg == 0 or nr != 2) return fail(.INVAL);
            @as(*align(1) [2]u32, @ptrFromInt(arg)).* = .{ 8, 8 };
            return 0;
        },
        .REGISTER_PBUF_RING => {
            if (arg == 0 or nr != 1) return fail(.INVAL);
            const x: *align(1) const linux.io_uring_buf_reg = @ptrFromInt(arg);
            const flags: u16 = @bitCast(x.flags);
            if (x.resv[0] | x.resv[1] | x.resv[2] != 0 or flags & ~@as(u16, 3) != 0) return fail(.INVAL);
            if (flags & 1 != 0) return null; // memory of the kernel's: not emulated
            if (!std.math.isPowerOfTwo(x.ring_entries) or x.ring_entries >= 65536) return fail(.INVAL);
            if (x.ring_addr == 0) return fail(.FAULT);
            if (x.ring_addr % page != 0) return fail(.INVAL);
            if (groupOf(ring, x.bgid)) |g| {
                if (g.mapped != null or g.first != none) return fail(.EXIST);
            }
            const g = newGroup(s, ring, x.bgid) orelse return fail(.NOMEM);
            g.mapped = @ptrFromInt(x.ring_addr);
            g.entries = x.ring_entries;
            g.partly = flags & 2 != 0;
            g.head = 0;
            return 0;
        },
        .UNREGISTER_PBUF_RING => {
            if (arg == 0 or nr != 1) return fail(.INVAL);
            const x: *align(1) const linux.io_uring_buf_reg = @ptrFromInt(arg);
            const g = groupOf(ring, x.bgid) orelse return fail(.NOENT);
            if (g.mapped == null) return fail(.INVAL);
            g.* = .{};
            return 0;
        },
        .REGISTER_PBUF_STATUS => {
            if (arg == 0 or nr != 1) return fail(.INVAL);
            const x: *align(1) [10]u32 = @ptrFromInt(arg);
            const g = groupOf(ring, @truncate(x[0])) orelse return fail(.NOENT);
            if (g.mapped == null) return fail(.INVAL);
            x[1] = g.head;
            return 0;
        },
        .REGISTER_SYNC_CANCEL => return syncCancel(s, st, ring, arg, nr),
        .REGISTER_FILE_ALLOC_RANGE => {
            if (arg == 0 or nr != 0) return fail(.INVAL);
            const x: *align(1) const linux.io_uring_file_index_range = @ptrFromInt(arg);
            const over = @addWithOverflow(x.off, x.len);
            if (over[1] != 0) return fail(.OVERFLOW);
            if (x.resv != 0 or over[0] > (if (ring.has_files) ring.files_len else 0)) return fail(.INVAL);
            ring.alloc_from = x.off;
            ring.alloc_next = x.off;
            ring.alloc_len = x.len;
            return 0;
        },
        // Personalities, restrictions, registered rings, busy polling, and
        // what came after them.
        .REGISTER_PERSONALITY, .UNREGISTER_PERSONALITY, .REGISTER_RESTRICTIONS, .REGISTER_RING_FDS, .UNREGISTER_RING_FDS => return null,
        else => return fail(.INVAL),
    }
}

fn setBuffers(s: *Sim, ring: *Ring, list: []align(1) const Vec) ?u64 {
    if (list.len > 16384) return fail(.INVAL);
    if (list.len > buffers_max) {
        s.limitHit(.sys_ring_buffers, ring.node);
        return fail(.NOMEM);
    }
    for (list) |v| {
        if (v.base == 0 and v.len != 0) return fail(.FAULT);
        if (v.base != 0 and v.len == 0) return fail(.FAULT);
        if (v.len > 1 << 30) return fail(.FAULT);
    }
    for (list, 0..) |v, i| ring.buffers[i] = v;
    ring.buffers_len = @intCast(list.len);
    ring.has_buffers = true;
    return 0;
}

fn setFiles(s: *Sim, ring: *Ring, list: ?[*]align(1) const i32, nr: u32) ?u64 {
    // `RLIMIT_NOFILE`, Linux's default.
    if (nr > files_max) return fail(.MFILE);
    for (0..nr) |i| {
        const fd = if (list) |l| l[i] else -1;
        ring.files[i] = -1;
        if (fd == -1) continue;
        const got = hold(s, ring, fd, false);
        if (got == closed_fd) return fail(.BADF);
        if (sysfd.isRing(got)) return fail(.BADF);
        ring.files[i] = got;
    }
    ring.files_len = nr;
    ring.has_files = true;
    ring.alloc_from = 0;
    ring.alloc_next = 0;
    ring.alloc_len = nr;
    return 0;
}

fn updateFiles(s: *Sim, ring: *Ring, from: u32, list: []align(1) const i32) u64 {
    if (!ring.has_files) return fail(.NXIO);
    const over = @addWithOverflow(from, @as(u32, @intCast(list.len)));
    if (over[1] != 0) return fail(.OVERFLOW);
    if (over[0] > ring.files_len) return fail(.INVAL);
    for (list, 0..) |fd, i| {
        if (fd == linux.IORING_REGISTER_FILES_SKIP) continue;
        var got: i32 = -1;
        if (fd != -1) {
            got = hold(s, ring, fd, false);
            if (got == closed_fd or sysfd.isRing(got)) return if (i > 0) i else fail(.BADF);
        }
        replace(ring, from + @as(u32, @intCast(i)), got);
    }
    return list.len;
}

fn syncCancel(s: *Sim, st: *State, ring: *Ring, arg: u64, nr: u32) u64 {
    if (arg == 0 or nr != 1) return fail(.INVAL);
    const x: *align(1) const linux.io_uring_sync_cancel_reg = @ptrFromInt(arg);
    if (x.flags & ~@as(u32, 63) != 0) return fail(.INVAL);
    for (x.pad) |p| if (p != 0) return fail(.INVAL);
    var fd: i32 = -1;
    if (x.flags & cancel_fd != 0) {
        fd = hold(s, ring, x.fd, x.flags & cancel_fd_fixed != 0);
        if (fd == closed_fd) return fail(.BADF);
    }
    const index: u8 = @intCast((@intFromPtr(ring) - @intFromPtr(&st.rings)) / @sizeOf(Ring));
    const rc = cancelMatching(s, st, index, null, x.addr, fd, x.flags, 0);
    if (rc != err(.ALREADY)) return @bitCast(@as(i64, rc));
    // It runs: until it does not.
    const deadline: ?u64 = if (x.timeout.sec == -1 and x.timeout.nsec == -1) null else sysfd.after(s, sysfd.specNs(x.timeout.sec, x.timeout.nsec) orelse return fail(.INVAL));
    const gen = ring.gen;
    while (ring.used and ring.gen == gen) {
        const runs = for (st.requests[0..st.high]) |*r| {
            if (r.used and !r.dead and r.ring == index and r.canceled) break true;
        } else false;
        if (!runs) return 0;
        if (deadline) |d| if (s.now_ns >= d) return fail(.TIME);
        if (!sysfd.wait(s, deadline)) return fail(.INTR);
    }
    return fail(.BADF);
}
