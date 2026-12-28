//! Signals in system-call mode (revision 219, plan5.md item 14): the
//! program's handlers, masks and waits, answered by the simulation and
//! never given to the kernel.
//!
//! A signal comes from `kill`, `tgkill`, `rt_sigqueueinfo`, a timer
//! (`alarm`, `setitimer`, `timer_create`), a write nobody reads
//! (`SIGPIPE`), or the test (`Env.signalProcess`). It is for a process or
//! for one of its threads, and waits there until a thread that does not
//! block it comes out of a system call, as on Linux, where a signal is
//! seen on the way from the kernel to the program. There the handler is
//! run as the kernel runs one: a signal frame is put on the thread's stack
//! (or its alternate one), and the thread goes on at the handler; the
//! `rt_sigreturn` the handler ends in puts back what the frame holds. A
//! handler may make system calls, be interrupted by another, read and
//! change the frame, or leave by `siglongjmp`.
//!
//! A thread that waits in a system call is woken by a signal it does not
//! block: the call returns `EINTR`, or is made again after a handler with
//! `SA_RESTART`, by the kernel's rules for each call (`restarts`). One
//! that waits by reading memory (`sysstep.zig`) runs the handler there.
//!
//! What differs from Linux:
//! - A thread that computes for long between two system calls gets its
//!   signal at the next one.
//! - `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE` and `SIGTRAP` that the
//!   processor raises are the real thread's: what the program asks for
//!   them goes to the kernel too, and their handlers run outside the
//!   simulation, as before.
//! - A signal that would end the test's own process fails the test
//!   (`signal.zig`); `abort`, and a fault's signal a thread sends itself
//!   with no handler for it, are raised for real, so that a panic in any
//!   simulated process is the test's crash and is reported as one.
//! - A process that has said nothing of `SIGPIPE` ignores it, as one
//!   started by Zig's own start code does.
//! - `ITIMER_VIRTUAL` and `ITIMER_PROF` measure processor time, which a
//!   simulation has none of: stray calls.

const std = @import("std");
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const signal = @import("signal.zig");
const syscalls = @import("syscalls.zig");
const sysemu = @import("sysemu.zig");
const sysproc = @import("sysproc.zig");
const sysfd = @import("sysfd.zig");
const sysstep = @import("sysstep.zig");
const systhread = @import("systhread.zig");

const E = linux.E;
const TaskId = Sim.TaskId;
const NodeId = @import("../model/net.zig").NodeId;

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

/// The kernel's `siginfo_t`, as far as it is used.
pub const Info = extern struct {
    signo: i32,
    errno: i32 = 0,
    code: i32 = 0,
    pad: i32 = 0,
    /// The sender's process, or a timer's number.
    pid: i32 = 0,
    /// The sender's user, or a timer's overrun.
    uid: u32 = 0,
    /// `si_value`, or how a child ended.
    value: u64 = 0,
    rest: [2]u64 = @splat(0),
};
comptime {
    std.debug.assert(@sizeOf(Info) == 48);
}

const si_user = 0;
const si_kernel = 0x80;
const si_queue = -1;
const si_timer = -2;
const si_tkill = -6;

const sigkill = 9;
const sigpipe = 13;
const sigalrm = 14;
const sigchld = 17;
const sigcont = 18;
const sigstop = 19;

fn bit(sig: u8) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

/// Neither can be blocked, ignored or caught.
const always: u64 = 1 << (sigkill - 1) | 1 << (sigstop - 1);
/// Those a fault of the program raises, which are looked at first.
const synchronous: u64 = 1 << 3 | 1 << 4 | 1 << 6 | 1 << 7 | 1 << 10 | 1 << 30; // ILL, TRAP, BUS, FPE, SEGV, SYS

/// The signals the processor raises: the kernel keeps their action too.
fn ofProcessor(sig: u8) bool {
    return switch (sig) {
        4, 5, 7, 8, 11 => true, // ILL, TRAP, BUS, FPE, SEGV
        else => false,
    };
}

const Default = enum { end, stop, go_on, nothing };

fn defaultOf(sig: u8) Default {
    return switch (sig) {
        17, 23, 28 => .nothing, // CHLD, URG, WINCH
        18 => .go_on,
        19, 20, 21, 22 => .stop, // STOP, TSTP, TTIN, TTOU
        else => .end,
    };
}

const Action = extern struct { handler: u64 = 0, flags: u64 = 0, restorer: u64 = 0, mask: u64 = 0 };
const sa_siginfo = 4;
const sa_onstack = 0x08000000;
const sa_restart = 0x10000000;
const sa_nodefer = 0x40000000;
const sa_resethand = 0x80000000;
const sa_nocldwait = 2;

/// What a process has asked for.
const Proc = struct {
    node: NodeId = 0,
    proc: u8 = 0,
    actions: [65]Action = @splat(.{}),
    /// The number of its next timer.
    next_timer: i32 = 0,
    /// The task that waits for its timers, while one is set.
    runner: ?TaskId = null,
    /// Those of `of_processor` it has said an action for.
    said: u64 = 0,
};

pub const procs_max = 1024;
/// A place in `procs`.
const Index = u16;
/// Mapped when a thread's first run needs one, and kept.
threadlocal var procs: ?*[procs_max]Proc = null;
threadlocal var procs_used: [procs_max]bool = @splat(false);
/// None is used from here on.
threadlocal var procs_len: usize = 0;
/// Nothing of this file has been asked for in this run.
threadlocal var idle = true;

/// What a task has asked for.
const Thread = struct {
    mask: u64 = 0,
    /// The mask to go back to: a call waits under another
    /// (`rt_sigsuspend`, `ppoll`).
    saved: ?u64 = null,
    /// What `rt_sigtimedwait` waits for.
    waits: u64 = 0,
    alt: Alt = .{},
    /// When the call it is in gives up, and since when it waits by the
    /// node's clock ...
    until: ?u64 = null,
    since: ?i128 = null,
    /// ... which it keeps when a signal that comes to nothing has it made
    /// again.
    again: ?u64 = null,
    again_since: ?i128 = null,
};
/// `flags` as the program gave them.
const Alt = extern struct { sp: u64 = 0, flags: u32 = ss_disable, pad: u32 = 0, size: u64 = 0 };
const ss_onstack = 1;
const ss_disable = 2;
const ss_autodisarm: u32 = 1 << 31;

threadlocal var tasks: [1024]Thread = @splat(.{});
/// None has said anything from here on.
threadlocal var tasks_len: usize = tasks.len;

/// A signal that waits to be seen, in the order they came.
const Pending = struct {
    info: Info,
    /// The process it is for (`procs`), and the thread if it is for one.
    proc: Index,
    task: ?TaskId,
    /// Of those that could take one for the process, the one that will.
    chosen: ?TaskId = null,
    /// The timer it came from, plus 1.
    timer: u8 = 0,

    fn sig(p: *const Pending) u8 {
        return @intCast(p.info.signo);
    }
};
const pending_max = 256;
threadlocal var pending: [pending_max]Pending = undefined;
threadlocal var pending_len: usize = 0;

const Timer = struct {
    used: bool = false,
    proc: Index = 0,
    /// Null for the process's `ITIMER_REAL`.
    id: ?i32 = null,
    core: sysfd.Timer = .{},
    sig: u8 = 0,
    notify: Notify = .signal,
    task: ?TaskId = null,
    value: u64 = 0,
    overrun: u32 = 0,
};
const Notify = enum { signal, none, thread };
const timers_max = 64;
threadlocal var timers: [timers_max]Timer = @splat(.{});

// --- the run -------------------------------------------------------------------

/// A run begins: nobody has asked for anything.
pub fn reset() void {
    @memset(tasks[0..tasks_len], .{});
    tasks_len = 0;
    restoreActions();
    if (idle) return;
    idle = true;
    @memset(procs_used[0..procs_len], false);
    procs_len = 0;
    pending_len = 0;
    timers = @splat(.{});
}

/// Thread `id` begins, made by the running task: with its mask.
pub fn cloned(s: *Sim, id: TaskId) void {
    if (id >= tasks.len or s.current >= tasks.len) return;
    tasks[id] = .{ .mask = tasks[s.current].mask };
    tasks_len = @max(tasks_len, id + 1);
}

/// Task `id` begins as a process of its own.
pub fn unmasked(id: TaskId) void {
    if (id < tasks.len) tasks[id].mask = 0;
}

/// Task `id` is none of its process's threads: it takes no signal.
pub fn allMasked(id: TaskId) void {
    if (id < tasks.len) tasks[id].mask = ~always;
}

/// Program `proc` begins, started by the running task's process: what that
/// ignores it ignores, as after an `execve`.
pub fn passOn(s: *Sim, proc: u8) void {
    const starter = find(s.currentNode(), s.currentProc()) orelse return;
    for (0..procs.?[starter].actions.len) |sig| {
        if (procs.?[starter].actions[sig].handler != 1 or sig == sigpipe) continue;
        const mine = need(s, s.currentNode(), proc) orelse return;
        procs.?[mine].actions[sig] = .{ .handler = 1 };
    }
}

/// Task `id` is gone, and what waited for it alone.
pub fn ended(s: *Sim, id: TaskId) void {
    if (id < tasks.len) tasks[id] = .{};
    if (idle) return;
    var i: usize = 0;
    while (i < pending_len) {
        if (pending[i].task == id) drop(i) else i += 1;
    }
    for (procs_used[0..procs_len], 0..) |used, n| if (used and procs.?[n].runner == id) {
        procs.?[n].runner = null;
    };
    // What it was to take is another's.
    for (pending[0..pending_len]) |*e| if (e.chosen == id) {
        e.chosen = choose(s, &procs.?[e.proc], e, id);
        if (e.chosen) |other| s.interruptTask(other);
    };
    for (&timers) |*t| if (t.used and t.task == id) {
        t.task = null;
        t.core.next = null;
    };
}

/// Process `proc` of `node` is gone: a number used again says nothing.
pub fn processEnded(node: NodeId, proc: u8) void {
    const index = find(node, proc) orelse return;
    var i: usize = 0;
    while (i < pending_len) {
        if (pending[i].proc == index) drop(i) else i += 1;
    }
    for (&timers) |*t| if (t.used and t.proc == index) {
        t.used = false;
    };
    procs_used[index] = false;
}

/// Node `node` crashed (null: every node).
/// All but process `spare_proc` of `spare_node`, the test's own.
pub fn dropNode(node: ?NodeId, spare_node: NodeId, spare_proc: u8) void {
    if (idle) return;
    for (0..procs_len) |i| {
        if (!procs_used[i]) continue;
        const p = &procs.?[i];
        if (p.node == spare_node and p.proc == spare_proc) continue;
        if (node == null or p.node == node.?) processEnded(p.node, p.proc);
    }
}

fn drop(i: usize) void {
    std.mem.copyForwards(Pending, pending[i .. pending_len - 1], pending[i + 1 .. pending_len]);
    pending_len -= 1;
}

/// What timer `place` has sent and nobody has seen.
fn dropOf(place: u8) void {
    var i: usize = 0;
    while (i < pending_len) {
        if (pending[i].timer == place) drop(i) else i += 1;
    }
}

fn find(node: NodeId, proc: u8) ?Index {
    if (idle) return null;
    for (procs_used[0..procs_len], 0..) |used, i| {
        if (used and procs.?[i].node == node and procs.?[i].proc == proc) return @intCast(i);
    }
    return null;
}

/// The place of process `proc` of `node`, made if there is none.
fn need(s: *Sim, node: NodeId, proc: u8) ?Index {
    if (find(node, proc)) |i| return i;
    if (procs == null) procs = std.heap.page_allocator.create([procs_max]Proc) catch return null;
    for (&procs_used, 0..) |*used, i| {
        if (used.*) continue;
        used.* = true;
        idle = false;
        procs.?[i] = .{ .node = node, .proc = proc };
        procs.?[i].actions[sigpipe].handler = 1;
        // A C library says what its own do once in the test's life.
        for ([_]u8{ 32, 33 }) |sig| _ = syscalls.raw6(13, sig, 0, @intFromPtr(&procs.?[i].actions[sig]), 8, 0, 0);
        procs_len = @max(procs_len, i + 1);
        return @intCast(i);
    }
    s.limitHit(.sys_signal_processes, node);
    return null;
}

fn here(s: *Sim) ?Index {
    return need(s, s.currentNode(), s.currentProc());
}

fn threadOf(id: TaskId) ?*Thread {
    return if (id < tasks.len) &tasks[id] else null;
}

fn maskOf(id: TaskId) u64 {
    return if (threadOf(id)) |t| t.mask else 0;
}

// --- sending --------------------------------------------------------------------

/// Whether the process has asked anything of signals by a system call: a
/// signal the test sends it goes this way.
pub fn asked(node: NodeId, proc: u8) bool {
    return find(node, proc) != null;
}

/// Program `child`, which process `proc` of `node` started, has ended.
pub fn childEnded(s: *Sim, node: NodeId, proc: u8, child: u8, term: std.process.Child.Term) void {
    _ = send(s, find(node, proc).?, null, childInfo(s, node, child, term), 0);
}

/// What `SIGCHLD` says of `child`, and `waitid`.
pub fn childInfo(s: *Sim, node: NodeId, child: u8, term: std.process.Child.Term) Info {
    var info: Info = .{ .signo = sigchld, .pid = sysemu.pidOf(node, child), .uid = s.userOf(node, child).uid };
    info.code, info.value = switch (term) {
        .exited => |code| .{ 1, code }, // CLD_EXITED
        // CLD_KILLED: nothing here writes the core file CLD_DUMPED tells of.
        .signal => |sig| .{ 2, @backingInt(sig) },
        else => .{ 1, 0 },
    };
    return info;
}

/// `Env.signalProcess` to such a process.
pub fn sendOuter(s: *Sim, node: NodeId, proc: u8, sig: signal.Signal) void {
    const index = find(node, proc).?;
    _ = send(s, index, null, .{ .signo = @backingInt(sig), .code = si_user }, 0);
}

/// Whether thread `id` is one of process `p`.
fn isOf(s: *const Sim, id: TaskId, p: *const Proc) bool {
    return s.signalable(id, p.node, p.proc);
}

/// The process's first thread: Linux's thread group leader.
fn leaderOf(s: *const Sim, p: *const Proc) ?TaskId {
    if (s.leads(p.node, p.proc)) |id| return id;
    for (0..s.tasks.len) |i| if (isOf(s, @intCast(i), p)) return @intCast(i);
    return null;
}

/// Sends one to process `index`, or to its thread `task`. `EAGAIN` when
/// too many wait. Does not return to a process that ends itself.
fn send(s: *Sim, index: Index, task: ?TaskId, info: Info, timer: u8) u64 {
    const p = &procs.?[index];
    const sig: u8 = @intCast(info.signo);
    s.record(.note, p.node, p.proc, sig, "signal");
    // A `CONT` takes a stop that waits with it, and the other way round.
    const against: u64 = if (sig == sigcont) 0b1111 << 18 else if (defaultOf(sig) == .stop) 1 << 17 else 0;
    if (against != 0) {
        var i: usize = 0;
        while (i < pending_len) {
            if (pending[i].proc == index and bit(pending[i].sig()) & against != 0) drop(i) else i += 1;
        }
    }
    if (sig == sigcont) signal.goesOn(s, p.node, p.proc);
    const looks = task orelse leaderOf(s, p) orelse return 0;
    const blocked = (maskOf(looks) | if (threadOf(looks)) |t| t.waits else 0) & bit(sig) != 0;
    const action = p.actions[sig];
    if (!blocked and (action.handler == 1 or (action.handler == 0 and (defaultOf(sig) == .nothing or defaultOf(sig) == .go_on)))) {
        // Not said here, but perhaps to `Env.catchSignal`.
        if (action.handler == 0) signal.fallBack(s, p.node, p.proc, sig);
        return 0;
    }
    // One of the first 31 is there or it is not.
    if (sig < 32) for (pending[0..pending_len]) |*e| {
        if (e.proc == index and e.task == task and e.sig() == sig) return 0;
    };
    if (pending_len == pending_max) return fail(.AGAIN);
    pending[pending_len] = .{ .info = info, .proc = index, .task = task, .timer = timer };
    const e = &pending[pending_len];
    pending_len += 1;
    e.chosen = choose(s, p, e, null);
    if (e.chosen) |id| {
        if (action.handler == 0) {
            // Nobody has to be asked: the process ends or stops now.
            pending_len -= 1;
            signal.fallBack(s, p.node, p.proc, sig);
            return 0;
        }
        s.interruptTask(id);
    }
    if (idle) return 0;
    // Whoever waits for one by name, or through a descriptor.
    for (0..s.tasks.len) |i| {
        const t = threadOf(@intCast(i)) orelse break;
        if (t.waits & bit(sig) != 0 and (task == null or task.? == i) and isOf(s, @intCast(i), p)) s.interruptTask(@intCast(i));
    }
    if (sysfd.signalfds()) s.wakeNetwork();
    return 0;
}

/// The thread that is to take `e`: the process's first, if it does not
/// block it, or else any other.
/// Not `gone`, which is ending.
fn choose(s: *const Sim, p: *const Proc, e: *const Pending, gone: ?TaskId) ?TaskId {
    if (e.task) |id| return if (maskOf(id) & bit(e.sig()) == 0) id else null;
    if (leaderOf(s, p)) |id| if (id != gone and maskOf(id) & bit(e.sig()) == 0) return id;
    for (0..s.tasks.len) |i| {
        if (gone != null and i == gone.?) continue;
        if (isOf(s, @intCast(i), p) and maskOf(@intCast(i)) & bit(e.sig()) == 0) return @intCast(i);
    }
    return null;
}

/// The next signal in `set` for thread `id` of process `index`: its own
/// before the process's, a fault's before another, the lowest number
/// first, the first that came first. `delivers`: leaves to others what
/// they were chosen for.
fn next(s: *const Sim, id: TaskId, index: Index, set: u64, delivers: bool) ?usize {
    const p = &procs.?[index];
    for ([2]bool{ true, false }) |own| {
        var best: ?usize = null;
        for (pending[0..pending_len], 0..) |*e, i| {
            if (e.proc != index or bit(e.sig()) & set == 0) continue;
            if (own != (e.task != null) or (own and e.task.? != id)) continue;
            if (!own and delivers) {
                const chosen = e.chosen orelse id;
                if (chosen != id and isOf(s, chosen, p) and maskOf(chosen) & bit(e.sig()) == 0) continue;
            }
            if (best) |b| {
                const old = pending[b].sig();
                const sync = bit(e.sig()) & synchronous != 0;
                const old_sync = bit(old) & synchronous != 0;
                if (sync != old_sync) {
                    if (old_sync) continue;
                } else if (e.sig() >= old) continue;
            }
            best = i;
        }
        if (best) |b| return b;
    }
    return null;
}

/// Takes it out of what waits. A timer's says how often it went off more.
fn take(i: usize) Info {
    const e = pending[i];
    if (e.timer != 0) timers[e.timer - 1].overrun = e.info.uid;
    drop(i);
    return e.info;
}

/// Whether the running task, about to wait in a system call, has a signal
/// to see first.
pub fn interrupts(s: *const Sim) bool {
    if (idle or pending_len == 0) return false;
    const index = find(s.currentNode(), s.currentProc()) orelse return false;
    return next(s, s.current, index, ~maskOf(s.current), true) != null;
}

/// The set of signals that wait and that the running task could read from
/// a descriptor for `set`.
pub fn readable(s: *const Sim, set: u64) bool {
    if (pending_len == 0) return false;
    const index = find(s.currentNode(), s.currentProc()) orelse return false;
    return next(s, s.current, index, set, false) != null;
}

/// ... and takes one.
pub fn takeFrom(s: *Sim, set: u64) ?Info {
    if (pending_len == 0) return null;
    const index = find(s.currentNode(), s.currentProc()) orelse return null;
    return take(next(s, s.current, index, set, false) orelse return null);
}

// --- running handlers -----------------------------------------------------------

const reg_rdi = 8;
const reg_rsi = 9;
const reg_rdx = 12;
const reg_rax = 13;
const reg_rsp = 15;
const reg_rip = 16;
const reg_flags = 17;
const gregs_len = 23;

/// The kernel's `struct ucontext`: what a signal frame holds of a thread.
pub const Context = extern struct {
    flags: u64,
    link: u64,
    stack: Alt,
    gregs: [gregs_len]u64,
    fpstate: u64,
    reserved: [8]u64,
    mask: u64,
};
comptime {
    std.debug.assert(@offsetOf(Context, "gregs") == 40 and @offsetOf(Context, "mask") == 296);
}

/// In `reserved`: a frame of this file, not one of the kernel's.
const ours: u64 = 0x5349_4d5f_4652_414d;

const Frame = extern struct { back: u64, context: Context, info: Info, info_rest: [10]u64 };
comptime {
    std.debug.assert(@sizeOf(Frame) == 8 + 304 + 128);
}

fn contextOf(gregs: [*]u64) *Context {
    return @ptrFromInt(@intFromPtr(gregs) - @offsetOf(Context, "gregs"));
}

/// How long the floating-point state at `at` is.
fn floatBytes(at: u64) usize {
    const words: [*]align(1) const u32 = @ptrFromInt(at + 464);
    return if (words[0] == 0x4650_5853) words[1] else 512; // FP_XSTATE_MAGIC1, extended_size
}

/// Whether a call that a signal interrupted is made again once a handler
/// with `SA_RESTART` has run: all but those that wait for signals or for
/// readiness, and those with a time limit of their own.
fn restarts(s: *Sim, number: u64, a: *const [6]u64) bool {
    return switch (number) {
        34, 130, 128 => false, // pause, rt_sigsuspend, rt_sigtimedwait
        7, 271, 23, 270, 232, 281, 441, 426 => false, // poll, ppoll, select, pselect6, epoll_wait and its kin, io_uring_enter
        35, 230 => false, // nanosleep, clock_nanosleep
        // futex: a wait with no limit, and always the lock of a mutex that
        // inherits priorities
        202 => a[3] == 0 or locksPi(a),
        0, 1, 19, 20, 42, 43, 44, 45, 46, 47, 288, 299, 307 => !sysemu.hasTimeout(s, number, @bitCast(@as(u32, @truncate(a[0])))),
        else => true,
    };
}

fn locksPi(a: *const [6]u64) bool {
    return switch (a[1] & 0x7f) {
        6, 13 => true, // FUTEX_LOCK_PI, FUTEX_LOCK_PI2
        else => false,
    };
}

/// The running task begins a system call.
pub fn callBegins(s: *const Sim) void {
    const me = threadOf(s.current) orelse return;
    tasks_len = @max(tasks_len, s.current + 1);
    me.until = null;
    me.since = null;
}

/// A wait of the running task's call would end at `end`: the time it does,
/// earlier if it began before a signal.
pub fn waitsUntil(s: *const Sim, end: u64) u64 {
    const me = threadOf(s.current) orelse return end;
    me.until = me.again orelse end;
    me.again = null;
    return me.until.?;
}

/// ... and since when it waits, `now` if it is not made again.
pub fn waitsSince(s: *const Sim, now: i128) i128 {
    const me = threadOf(s.current) orelse return now;
    me.since = me.again_since orelse now;
    me.again_since = null;
    return me.since.?;
}

/// The running task goes back to the program with `gregs`, `rax` in them:
/// the signals it does not block are seen. `call`: the call it comes from,
/// if it is one. Does not return if a handler runs: the thread is in it.
pub fn returns(s: *Sim, gregs: [*]u64, call: ?struct { number: u64, a: *const [6]u64 }) void {
    if (idle) return;
    const me = threadOf(s.current) orelse return;
    const interrupted = call != null and gregs[reg_rax] == fail(.INTR);
    const signaled = s.wasSignaled();
    me.again = null;
    me.again_since = null;
    if (me.saved) |old| if (!interrupted) {
        me.mask = old;
        me.saved = null;
    };
    var handled = false;
    while (pending_len > 0) {
        const index = find(s.currentNode(), s.currentProc()) orelse break;
        const p = &procs.?[index];
        const info = take(next(s, s.current, index, ~me.mask, true) orelse break);
        const sig: u8 = @intCast(info.signo);
        const action = p.actions[sig];
        if (action.handler == 1) continue;
        if (action.handler == 0) {
            signal.fallBack(s, p.node, p.proc, sig);
            continue;
        }
        if (!handled and interrupted and signaled) if (call) |c| {
            if ((action.flags & sa_restart != 0 or c.number == 202 and locksPi(c.a)) and restarts(s, c.number, c.a)) again(gregs, c.number);
        };
        if (!handled) begin(gregs);
        handled = true;
        enter(me, sig, &info, action);
        if (action.flags & sa_resethand != 0) p.actions[sig].handler = 0;
        if (hop.?.count == handlers_max) break;
    }
    if (handled) {
        // What it now blocks is another's to take.
        chooseAgain(s);
        leave(s);
    }
    if (me.saved) |old| {
        me.mask = old;
        me.saved = null;
    }
    // Another thread took it, or it did nothing: the wait goes on.
    if (interrupted and signaled) if (call) |c| if (c.number != 128) {
        again(gregs, c.number);
        me.again = me.until;
        me.again_since = me.since;
    };
}

/// Whether the running task, one of the program's, has a signal to see.
pub fn sees(s: *const Sim) bool {
    return interrupts(s) and s.signalable(s.current, s.currentNode(), s.currentProc()) and s.current < tasks.len;
}

/// The running task is in a call of `std.Io`, or about to be: the signals
/// it does not block are seen, their handlers called as functions. Whether
/// there was one.
pub fn seen(s: *Sim) bool {
    if (!sees(s)) return false;
    const me = threadOf(s.current).?;
    while (interrupts(s)) {
        const index = find(s.currentNode(), s.currentProc()).?;
        const p = &procs.?[index];
        const info = take(next(s, s.current, index, ~me.mask, true).?);
        const sig: u8 = @intCast(info.signo);
        const action = p.actions[sig];
        if (action.handler == 1) continue;
        if (action.handler == 0) {
            signal.fallBack(s, p.node, p.proc, sig);
            continue;
        }
        if (action.flags & sa_resethand != 0) p.actions[sig].handler = 0;
        var frame: Frame = std.mem.zeroes(Frame);
        frame.info = info;
        frame.context.mask = me.mask;
        frame.context.stack = .{ .sp = me.alt.sp, .size = me.alt.size, .flags = me.alt.flags };
        me.mask |= (action.mask | if (action.flags & sa_nodefer == 0) bit(sig) else 0) & ~always;
        chooseAgain(s);
        const handler: *const fn (i32, *Info, *Context) callconv(.c) void = @ptrFromInt(action.handler);
        handler(sig, &frame.info, &frame.context);
        me.mask = frame.context.mask & ~always;
        chooseAgain(s);
    }
    return true;
}

/// The call is made again when the program goes on.
fn again(gregs: [*]u64, number: u64) void {
    gregs[reg_rax] = number;
    gregs[reg_rip] -= 2;
}

/// The trap's handler, which this is part of, runs on the thread's own
/// stack, right below where the program was: where a signal frame goes. So
/// what the frames hold is put together here, and written by `land` from a
/// stack of its own, which then has the kernel put the thread where the
/// last frame says, from the copy of the trap's frame kept here.
const Hop = struct {
    outer: Context align(64),
    float: [float_max]u8 align(64),
    float_len: usize,
    frames: [handlers_max]Frame,
    /// Where each goes, and its floating-point state (0: none).
    at: [handlers_max][2]u64,
    count: usize,
    fs: u64,
    stack: [64 * 1024]u8 align(64),
};
const handlers_max = pending_max;
/// More than any processor's `XSAVE` area.
pub const float_max = 32 * 1024;
/// Mapped when a thread's first handler runs, and kept.
threadlocal var hop: ?*Hop = null;

/// The thread, at `gregs`, is to run a handler.
fn begin(gregs: [*]u64) void {
    if (hop == null) hop = std.heap.page_allocator.create(Hop) catch @panic("tardis: out of memory");
    const h = hop.?;
    h.count = 0;
    h.float_len = copyContext(gregs, &h.outer, &h.float);
}

/// Copies what the thread at `gregs` goes on with; how long its
/// floating-point state is.
pub fn copyContext(gregs: [*]u64, outer: *Context, float: *align(64) [float_max]u8) usize {
    outer.* = contextOf(gregs).*;
    // What it is stepped by is said anew at the end.
    outer.gregs[reg_flags] &= ~trap_flag;
    if (outer.fpstate == 0) return 0;
    const len = floatBytes(outer.fpstate);
    if (len > float_max) @panic("tardis: a signal frame's floating-point state is larger than there is room for");
    @memcpy(float[0..len], @as([*]const u8, @ptrFromInt(outer.fpstate))[0..len]);
    outer.fpstate = @intFromPtr(float);
    return len;
}

/// Process `proc` begins as the running task's does, its first task `id`
/// too: handlers, ignored signals and mask (`fork`). It shares its
/// parent's memory if `vm`, and has then no alternate stack.
pub fn forked(s: *Sim, proc: u8, id: TaskId, vm: bool) void {
    cloned(s, id);
    if (!vm) if (threadOf(id)) |t| if (threadOf(s.current)) |me| {
        t.alt = me.alt;
    };
    const from_index = find(s.currentNode(), s.currentProc()) orelse return;
    const index = need(s, s.currentNode(), proc) orelse return;
    procs.?[index].actions = procs.?[from_index].actions;
}

/// The running task's process runs another program: no handler is left, and
/// no timer but `alarm`'s, which goes on.
pub fn execed(s: *Sim) void {
    if (threadOf(s.current)) |me| me.* = .{ .mask = me.mask };
    const index = find(s.currentNode(), s.currentProc()) orelse return;
    for (&procs.?[index].actions) |*a| if (a.handler > 1) {
        a.* = .{};
    };
    var goes_on = false;
    for (&timers) |*t| if (t.used and t.proc == index) {
        if (t.id == null) goes_on = true else t.used = false;
    };
    // Who waited for it went with the process's other tasks.
    if (goes_on and procs.?[index].runner == null) procs.?[index].runner = s.spawnRunner(runTimers, std.mem.asBytes(&index));
}

/// Whether the running task's stack pointer `sp` is on its alternate stack.
pub fn onAltNow(s: *Sim, sp: u64) bool {
    const me = threadOf(s.current) orelse return false;
    return onAlt(me, sp);
}

/// Whether the process does not want to hear how its children ended.
pub fn reaps(node: NodeId, proc: u8) bool {
    const index = find(node, proc) orelse return false;
    const action = procs.?[index].actions[sigchld];
    return action.handler == 1 or action.flags & sa_nocldwait != 0;
}

const trap_flag: u64 = 0x100;

/// The thread goes on at its handler for `sig`, on a frame that holds
/// what it was at.
fn enter(me: *Thread, sig: u8, info: *const Info, action: Action) void {
    const h = hop.?;
    const gregs = &h.outer.gregs;
    var sp = gregs[reg_rsp];
    const alt = me.alt;
    if (action.flags & sa_onstack != 0 and alt.size != 0 and !onAlt(me, sp))
        sp = alt.sp + alt.size
    else
        sp -= 128; // the red zone
    var float: u64 = 0;
    if (h.float_len != 0) {
        sp = std.mem.alignBackward(u64, sp - h.float_len, 64);
        float = sp;
    }
    sp = std.mem.alignBackward(u64, sp - @sizeOf(Frame), 16) - 8;
    h.at[h.count] = .{ sp, float };
    const f = &h.frames[h.count];
    h.count += 1;
    f.* = .{
        .back = action.restorer,
        .context = .{
            .flags = h.outer.flags,
            .link = 0,
            .stack = .{ .sp = alt.sp, .size = alt.size, .flags = alt.flags },
            .gregs = gregs.*,
            .fpstate = float,
            .reserved = @splat(0),
            .mask = me.saved orelse me.mask,
        },
        .info = info.*,
        .info_rest = @splat(0),
    };
    f.context.reserved[7] = ours;
    if (alt.flags & ss_autodisarm != 0) me.alt = .{};
    me.saved = null;
    me.mask |= action.mask | if (action.flags & sa_nodefer == 0) bit(sig) else 0;
    me.mask &= ~always;
    gregs[reg_rdi] = sig;
    gregs[reg_rsi] = sp + @offsetOf(Frame, "info");
    gregs[reg_rdx] = sp + @offsetOf(Frame, "context");
    gregs[reg_rax] = 0;
    gregs[reg_rip] = action.handler;
    gregs[reg_rsp] = sp;
    gregs[reg_flags] &= ~@as(u64, 0x400 | 0x10000); // DF, RF
}

/// The frames are written and the thread is in the last one's handler.
fn leave(s: *Sim) noreturn {
    const h = hop.?;
    sysstep.goesOn(s, &h.outer.gregs);
    h.fs = systhread.currentBase(s) orelse 0;
    syscalls.fromStack(&land, h, @intFromPtr(&h.stack) + h.stack.len);
}

fn land(context: *anyopaque) callconv(.c) noreturn {
    const h: *Hop = @ptrCast(@alignCast(context));
    for (h.frames[0..h.count], h.at[0..h.count]) |*f, at| {
        if (at[1] != 0) @memcpy(@as([*]u8, @ptrFromInt(at[1]))[0..h.float_len], h.float[0..h.float_len]);
        @as(*align(8) Frame, @ptrFromInt(at[0])).* = f.*;
    }
    syscalls.resumeFrom(&h.outer, h.fs);
}

/// `rt_sigreturn` from a handler `enter` ran: the thread goes on with what
/// the frame holds, which the handler may have changed. False: a frame of
/// the kernel's.
pub fn sigreturn(s: *Sim, gregs: [*]u64) bool {
    if (idle) return false;
    const c: *align(1) const Context = @ptrFromInt(gregs[reg_rsp]);
    if (c.reserved[7] != ours) return false;
    const flags = gregs[reg_flags];
    // Not the segments: the rest is the thread's to say.
    gregs[0..reg_flags].* = c.gregs[0..reg_flags].*;
    const settable: u64 = 0x50dd5 & ~trap_flag; // FIX_EFLAGS, but what steps us
    gregs[reg_flags] = (flags & ~settable & ~trap_flag) | (c.gregs[reg_flags] & settable);
    const outer = contextOf(gregs);
    if (c.fpstate != 0 and outer.fpstate != 0) {
        const len = @min(floatBytes(c.fpstate), floatBytes(outer.fpstate));
        @memcpy(@as([*]u8, @ptrFromInt(outer.fpstate))[0..len], @as([*]const u8, @ptrFromInt(c.fpstate))[0..len]);
    }
    if (threadOf(s.current)) |me| {
        me.mask = c.mask & ~always;
        if (!onAlt(me, gregs[reg_rsp])) me.alt = .{ .sp = c.stack.sp, .size = c.stack.size, .flags = c.stack.flags };
    }
    chooseAgain(s);
    returns(s, gregs, null);
    return true;
}

fn onAlt(me: *const Thread, sp: u64) bool {
    return me.alt.size != 0 and me.alt.flags & ss_autodisarm == 0 and sp > me.alt.sp and sp - me.alt.sp <= me.alt.size;
}

// --- the calls ------------------------------------------------------------------

/// Entry point from `sysemu`: the value for `rax`, or null for a call that
/// is not answered here.
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    return answer(s, number, a) orelse switch (number) {
        // Whatever could not be had for them (`Limit.sys_signal_processes`),
        // the test's own process is not asked instead.
        13, 14, 62, 131, 200, 234 => fail(.NOMEM),
        else => null,
    };
}

fn answer(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    return switch (number) {
        13 => sigaction(s, a[0], a[1], a[2], a[3]),
        14 => sigprocmask(s, @truncate(a[0]), a[1], a[2], a[3]),
        34 => blk: { // pause
            s.yieldPoint();
            waitForOne(s);
            break :blk fail(.INTR);
        },
        62 => kill(s, @bitCast(@as(u32, @truncate(a[0]))), a[1]),
        200 => blk: { // tkill
            const tid: i32 = @bitCast(@as(u32, @truncate(a[0])));
            break :blk tgkill(s, null, tid, a[1], null);
        },
        234 => tgkill(s, @bitCast(@as(u32, @truncate(a[0]))), @bitCast(@as(u32, @truncate(a[1]))), a[2], null),
        127 => sigpending(s, a[0], a[1]),
        128 => sigtimedwait(s, a[0], a[1], a[2], a[3]),
        129 => queueinfo(s, @bitCast(@as(u32, @truncate(a[0]))), null, a[1], a[2]),
        297 => queueinfo(s, @bitCast(@as(u32, @truncate(a[0]))), @bitCast(@as(u32, @truncate(a[1]))), a[2], a[3]),
        130 => blk: { // rt_sigsuspend
            if (a[1] != 8) break :blk fail(.INVAL);
            if (a[0] == 0) break :blk fail(.FAULT);
            s.yieldPoint();
            const me = threadOf(s.current) orelse break :blk null;
            idleNoMore(s);
            me.saved = me.mask;
            me.mask = @as(*align(1) const u64, @ptrFromInt(a[0])).* & ~always;
            chooseAgain(s);
            waitForOne(s);
            break :blk fail(.INTR);
        },
        131 => sigaltstack(s, a[0], a[1]),
        37 => alarm(s, @truncate(a[0])),
        36 => getitimer(s, @truncate(a[0]), a[1]),
        38 => setitimer(s, @truncate(a[0]), a[1], a[2]),
        222 => timerCreate(s, @truncate(a[0]), a[1], a[2]),
        223 => timerSettime(s, @bitCast(@as(u32, @truncate(a[0]))), @truncate(a[1]), a[2], a[3]),
        224 => timerGettime(s, @bitCast(@as(u32, @truncate(a[0]))), a[1]),
        225 => if (timerOf(s, @bitCast(@as(u32, @truncate(a[0]))))) |t| t.overrun else fail(.INVAL),
        226 => if (timerOf(s, @bitCast(@as(u32, @truncate(a[0]))))) |t| blk: { // timer_delete
            const place: u8 = @intCast((@intFromPtr(t) - @intFromPtr(&timers)) / @sizeOf(Timer) + 1);
            dropOf(place);
            t.used = false;
            break :blk 0;
        } else fail(.INVAL),
        else => unreachable,
    };
}

pub fn handles(number: u64) bool {
    return switch (number) {
        13, 14, 34, 62, 200, 234, 127, 128, 129, 297, 130, 131, 36, 37, 38, 222, 223, 224, 225, 226 => true,
        else => false,
    };
}

fn idleNoMore(s: *Sim) void {
    _ = here(s);
}

/// Until a signal the running task does not block is there to be seen.
pub fn waitForOne(s: *Sim) void {
    while (!interrupts(s)) {
        s.block(.signal, null, true);
        s.cancelPoint() catch if (!s.lastCancelWasSignal()) return;
    }
    s.setSignaled();
}

fn sigaction(s: *Sim, number: u64, new: u64, old: u64, size: u64) ?u64 {
    const n: u32 = @truncate(number);
    if (size != 8) return fail(.INVAL);
    if (n == 0 or n > 64) return fail(.INVAL);
    const sig: u8 = @intCast(n);
    if (new != 0 and bit(sig) & always != 0) return fail(.INVAL);
    const index = here(s) orelse return null;
    const p = &procs.?[index];
    const was = p.actions[sig];
    if (new != 0) {
        var action = @as(*align(1) const Action, @ptrFromInt(new)).*;
        action.mask &= ~always;
        // What the kernel has of the processor's own is kept the same.
        if (ofProcessor(sig)) {
            const before = if (p.said & bit(sig) != 0) was else keptAction(sig) orelse return fail(.INVAL);
            const rc = kernelAction(sig, new, 0);
            if (@as(i64, @bitCast(rc)) < 0) return rc;
            p.actions[sig] = action;
            p.said |= bit(sig);
            if (old != 0) @as(*align(1) Action, @ptrFromInt(old)).* = before;
            return 0;
        }
        p.actions[sig] = action;
        if (ofLibrary(sig)) _ = syscalls.raw6(13, sig, new, 0, 8, 0, 0);
        if (action.handler > 1) sysstep.begin();
        // One that is now ignored does not wait any more.
        if (action.handler == 1 or (action.handler == 0 and (defaultOf(sig) == .nothing or defaultOf(sig) == .go_on))) {
            var i: usize = 0;
            while (i < pending_len) {
                if (pending[i].proc == index and pending[i].sig() == sig) drop(i) else i += 1;
            }
        }
    } else if (ofProcessor(sig) and p.said & bit(sig) == 0) {
        // The test's own, whatever a run on another thread has said since.
        if (old != 0) @as(*align(1) Action, @ptrFromInt(old)).* = keptAction(sig) orelse return fail(.INVAL);
        return 0;
    }
    if (old != 0) @as(*align(1) Action, @ptrFromInt(old)).* = was;
    return 0;
}

/// The kernel's action for a signal of the processor's: but ours for
/// single steps stays with it.
fn kernelAction(sig: u8, new: u64, old: u64) u64 {
    return sysstep.sigaction(sig, new, old) orelse syscalls.raw6(13, sig, new, old, 8, 0, 0);
}

/// Those a C library keeps for itself (musl's and glibc's `SIGCANCEL`
/// among them), and says the action of once in the life of the process:
/// the kernel keeps them from one run to the next, and for each process.
fn ofLibrary(sig: u8) bool {
    return sig == 32 or sig == 33;
}

const of_processor = [_]u8{ 4, 5, 7, 8, 11 };
/// The kernel's actions for `of_processor` before a run changed one. They
/// are the whole process's, and so are these: of the runs that go on at
/// once (`Options.workers`), the first keeps them and the last puts them
/// back.
var kept: [of_processor.len]Action = @splat(.{});
var keepers: u32 = 0;
var kept_lock: std.atomic.Value(bool) = .init(false);
threadlocal var keeping = false;

fn lockKept() void {
    while (kept_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
}

/// The test's own action for `sig`, one of `of_processor`; the run is one
/// of the keepers from now on.
fn keptAction(sig: u8) ?Action {
    lockKept();
    defer kept_lock.store(false, .release);
    if (!keeping) {
        if (keepers == 0) for (of_processor, &kept) |of, *a| {
            if (@as(i64, @bitCast(kernelAction(of, 0, @intFromPtr(a)))) < 0) return null;
        };
        keepers += 1;
        keeping = true;
    }
    return kept[std.mem.findScalar(u8, &of_processor, sig).?];
}

/// A run is over, or the next begins: the test's own handlers for a fault
/// are there again, unless runs on other threads still have theirs.
pub fn restoreActions() void {
    if (!keeping) return;
    lockKept();
    defer kept_lock.store(false, .release);
    keeping = false;
    keepers -= 1;
    if (keepers == 0) for (of_processor, &kept) |sig, *a| {
        _ = kernelAction(sig, @intFromPtr(a), 0);
    };
}

/// The task's own mask, read and written, never given to the kernel, where
/// it could block the trap itself.
fn sigprocmask(s: *Sim, how: u32, set_ptr: u64, old_ptr: u64, size: u64) u64 {
    if (size != 8) return fail(.INVAL);
    const old = maskOf(s.current);
    if (set_ptr != 0) if (threadOf(s.current)) |me| {
        const set = @as(*align(1) const u64, @ptrFromInt(set_ptr)).* & ~always;
        me.mask = switch (how) {
            0 => old | set, // SIG_BLOCK
            1 => old & ~set, // SIG_UNBLOCK
            2 => set, // SIG_SETMASK
            else => return fail(.INVAL),
        };
        if (!idle) chooseAgain(s);
    };
    if (old_ptr != 0) @as(*align(1) u64, @ptrFromInt(old_ptr)).* = old;
    return 0;
}

/// The running task blocks other signals than before: what it was to take
/// is another's.
fn chooseAgain(s: *Sim) void {
    for (pending[0..pending_len]) |*e| {
        if (e.task != null) continue;
        const p = &procs.?[e.proc];
        if (!isOf(s, s.current, p)) continue;
        if (e.chosen) |id| if (isOf(s, id, p) and maskOf(id) & bit(e.sig()) == 0) continue;
        e.chosen = choose(s, p, e, null);
        if (e.chosen) |id| if (id != s.current) s.interruptTask(id);
    }
}

fn sigpending(s: *Sim, out: u64, size: u64) u64 {
    if (size > 8) return fail(.INVAL);
    if (out == 0) return fail(.FAULT);
    var set: u64 = 0;
    if (find(s.currentNode(), s.currentProc())) |index| for (pending[0..pending_len]) |*e| {
        if (e.proc == index and (e.task == null or e.task.? == s.current)) set |= bit(e.sig());
    };
    set &= maskOf(s.current);
    @memcpy(@as([*]u8, @ptrFromInt(out))[0..size], std.mem.asBytes(&set)[0..size]);
    return 0;
}

fn sigtimedwait(s: *Sim, set_ptr: u64, info_ptr: u64, time_ptr: u64, size: u64) ?u64 {
    if (size != 8) return fail(.INVAL);
    if (set_ptr == 0) return fail(.FAULT);
    const set = @as(*align(1) const u64, @ptrFromInt(set_ptr)).* & ~always;
    var deadline: ?u64 = null;
    if (time_ptr != 0) {
        const t: *align(1) const [2]i64 = @ptrFromInt(time_ptr);
        deadline = sysfd.after(s, sysfd.specNs(t[0], t[1]) orelse return fail(.INVAL));
    }
    const me = threadOf(s.current) orelse return null;
    idleNoMore(s);
    s.yieldPoint();
    defer me.waits = 0;
    while (true) {
        if (takeFrom(s, set)) |info| {
            if (info_ptr != 0) writeInfo(info_ptr, &info);
            return @intCast(info.signo);
        }
        if (deadline) |d| if (s.now_ns >= d) return fail(.AGAIN);
        if (interrupts(s)) {
            s.setSignaled();
            return fail(.INTR);
        }
        me.waits = set;
        s.block(.signal, deadline, true);
        s.cancelPoint() catch {
            if (!s.lastCancelWasSignal()) return fail(.INTR);
            // It waits for that one, or it is another: seen above.
            _ = s.wasSignaled();
        };
        me.waits = 0;
    }
}

fn writeInfo(ptr: u64, info: *const Info) void {
    const out = @as([*]u8, @ptrFromInt(ptr))[0..128];
    @memset(out, 0);
    @memcpy(out[0..@sizeOf(Info)], std.mem.asBytes(info));
}

/// Who sends, as the receiver is told.
fn from(s: *Sim, sig: u8, code: i32) Info {
    return .{ .signo = sig, .code = code, .pid = sysemu.pidOf(s.currentNode(), s.currentProc()), .uid = s.currentUser().uid };
}

/// Whether the running task's user may signal process `p`.
fn may(s: *Sim, node: NodeId, proc: u8) bool {
    const me = s.currentUser();
    return me.uid == 0 or me.uid == s.userOf(node, proc).uid;
}

fn kill(s: *Sim, pid: i32, number: u64) ?u64 {
    const sig: u32 = @truncate(number);
    // Looked at once a process is found, as Linux does.
    const valid = sig <= 64;
    s.yieldPoint();
    const node = s.currentNode();
    const me = s.currentProc();
    if (pid > 0) {
        const proc = procOf(s, pid) orelse return fail(.SRCH);
        if (!valid) return fail(.INVAL);
        // One session: `CONT` may always be sent.
        if (sig != sigcont and !may(s, node, proc)) return fail(.PERM);
        return if (sig == 0) 0 else to(s, node, proc, null, from(s, @intCast(sig), si_user));
    }
    // A process group (`sysproc.zig`): a node has one unless a process
    // says otherwise.
    const group = if (pid == 0) sysproc.groupOf(node, me) else -pid;
    const mine = pid == -1 or sysproc.groupOf(node, me) == group;
    var any = false;
    var allowed = false;
    for (0..Sim.procs_per_node) |i| {
        const proc: u8 = @intCast(i);
        // -1: every process but the caller. The caller, last.
        if (proc == me or !s.processIs(node, proc)) continue;
        if (pid != -1 and sysproc.groupOf(node, proc) != group) continue;
        any = true;
        if (!valid) continue;
        if (sig != sigcont and !may(s, node, proc)) continue;
        allowed = true;
        if (sig != 0) _ = to(s, node, proc, null, from(s, @intCast(sig), si_user));
    }
    if (!valid) return fail(if (any or (pid != -1 and mine)) .INVAL else .SRCH);
    if (pid != -1 and mine) {
        if (sig != 0) return to(s, node, me, null, from(s, @intCast(sig), si_user));
        return 0;
    }
    return if (allowed) 0 else if (any) fail(.PERM) else fail(.SRCH);
}

/// The process of the running task's node whose number is `pid`.
pub fn procOf(s: *Sim, pid: i32) ?u8 {
    const node = s.currentNode();
    const me = s.currentProc();
    if (sysemu.pidOf(node, me) == pid) return me;
    for (0..Sim.procs_per_node) |i| {
        const proc: u8 = @intCast(i);
        if (s.processIs(node, proc) and sysemu.pidOf(node, proc) == pid) return proc;
    }
    return null;
}

fn to(s: *Sim, node: NodeId, proc: u8, task: ?TaskId, info: Info) ?u64 {
    // One that has ended, and that nobody has waited for: it hears nothing.
    if (!s.processRuns(node, proc)) return 0;
    const index = need(s, node, proc) orelse return null;
    return send(s, index, task, info, 0);
}

/// `tkill` (no `pid`), `tgkill`, `rt_tgsigqueueinfo` (with `info`).
fn tgkill(s: *Sim, pid: ?i32, tid: i32, number: u64, info: ?Info) ?u64 {
    const sig: u32 = @truncate(number);
    if (tid <= 0 or (pid != null and pid.? <= 0) or sig > 64) return fail(.INVAL);
    const node = s.currentNode();
    const found: struct { proc: u8, task: TaskId } = if (systhread.taskOfTid(tid)) |id| blk: {
        if (s.tasks[id].node != node) return fail(.SRCH);
        break :blk .{ .proc = s.tasks[id].proc, .task = id };
    } else blk: {
        // Every task that no `clone` made has the number of the thread the
        // run is on: the caller's own, if it is one.
        const real: i32 = @bitCast(@as(u32, @truncate(syscalls.raw6(186, 0, 0, 0, 0, 0, 0))));
        if (tid != real) {
            // Of a process: that of its first thread.
            const proc = procOf(s, tid) orelse return fail(.SRCH);
            break :blk .{ .proc = proc, .task = leaderOf(s, &.{ .node = node, .proc = proc }) orelse return fail(.SRCH) };
        }
        const proc = s.currentProc();
        if (systhread.currentTid(s) == null) break :blk .{ .proc = proc, .task = s.current };
        break :blk .{ .proc = proc, .task = leaderOf(s, &.{ .node = node, .proc = proc }) orelse return fail(.SRCH) };
    };
    if (pid) |x| if (sysemu.pidOf(node, found.proc) != x) return fail(.SRCH);
    if (!may(s, node, found.proc)) return fail(.PERM);
    if (sig == 0) return 0;
    if (found.task == s.current and crashes(s, @intCast(sig))) {
        const own = syscalls.raw6(39, 0, 0, 0, 0, 0, 0);
        const real = syscalls.raw6(186, 0, 0, 0, 0, 0, 0);
        return syscalls.raw6(234, own, real, sig, 0, 0, 0);
    }
    const rc = to(s, node, found.proc, found.task, info orelse from(s, @intCast(sig), si_tkill));
    if (found.task != s.current) s.yieldPoint();
    return rc;
}

/// `abort`, or a fault passed on: nobody handles it, and it is the test
/// that must hear of it.
fn crashes(s: *Sim, sig: u8) bool {
    if (sig != 6 and !ofProcessor(sig)) return false;
    const index = find(s.currentNode(), s.currentProc()) orelse return true;
    return procs.?[index].actions[sig].handler == 0;
}

fn queueinfo(s: *Sim, pid: i32, tid: ?i32, number: u64, info_ptr: u64) ?u64 {
    const sig: u32 = @truncate(number);
    if (info_ptr == 0) return fail(.FAULT);
    var info = @as(*align(1) const Info, @ptrFromInt(info_ptr)).*;
    info.signo = @bitCast(sig);
    // Not to look like the kernel's or `kill`'s to another process.
    const own = pid == sysemu.pidOf(s.currentNode(), s.currentProc());
    if ((info.code >= 0 or info.code == si_tkill) and !own) return fail(.PERM);
    if (tid) |t| return tgkill(s, pid, t, number, info);
    if (sig > 64) return fail(.INVAL);
    s.yieldPoint();
    const proc = procOf(s, pid) orelse return fail(.SRCH);
    if (!may(s, s.currentNode(), proc)) return fail(.PERM);
    return if (sig == 0) 0 else to(s, s.currentNode(), proc, null, info);
}

fn sigaltstack(s: *Sim, new: u64, old: u64) ?u64 {
    const me = threadOf(s.current) orelse return null;
    const frame = syscalls.frame() orelse return null;
    const on = onAlt(me, frame[reg_rsp]);
    const was = me.alt;
    if (new != 0) {
        const alt = @as(*align(1) const Alt, @ptrFromInt(new)).*;
        if (on) return fail(.PERM);
        const mode = alt.flags & ~ss_autodisarm;
        if (mode != 0 and mode != ss_disable and mode != ss_onstack) return fail(.INVAL);
        if (mode == ss_disable) {
            me.alt = .{ .flags = alt.flags };
        } else {
            if (alt.size < 2048) return fail(.NOMEM); // MINSIGSTKSZ
            me.alt = .{ .sp = alt.sp, .size = alt.size, .flags = alt.flags };
        }
        idleNoMore(s);
        // For a fault's handler, which the kernel runs.
        if (systhread.currentTid(s) == null) _ = syscalls.raw6(131, new, 0, 0, 0, 0, 0);
    }
    if (old != 0) @as(*align(1) Alt, @ptrFromInt(old)).* = .{ .sp = was.sp, .size = was.size, .flags = (if (was.size == 0) @as(u32, ss_disable) else if (on) @as(u32, ss_onstack) else 0) | (was.flags & ss_autodisarm) };
    return 0;
}

/// `ppoll`, `pselect6`, `epoll_pwait`: the call is made under the mask at
/// `ptr`, if there is one. An error's value, or null to go on.
pub fn under(s: *Sim, ptr: u64, size: u64) ?u64 {
    if (ptr == 0) return null;
    if (size != 8) return fail(.INVAL);
    const me = threadOf(s.current) orelse return null;
    idleNoMore(s);
    me.saved = me.mask;
    me.mask = @as(*align(1) const u64, @ptrFromInt(ptr)).* & ~always;
    chooseAgain(s);
    return null;
}

/// A write that nobody can read any more: the thread that made it hears.
pub fn brokenPipe(s: *Sim) void {
    const index = find(s.currentNode(), s.currentProc()) orelse return;
    _ = send(s, index, s.current, from(s, sigpipe, si_user), 0);
}

/// The same for the process: a request of its ring made it.
pub fn brokenPipeOf(s: *Sim) void {
    const index = find(s.currentNode(), s.currentProc()) orelse return;
    _ = send(s, index, null, from(s, sigpipe, si_user), 0);
}

// --- timers ---------------------------------------------------------------------

/// The process's timer numbered `id` (null: its `ITIMER_REAL`).
fn timerOf(s: *Sim, id: ?i32) ?*Timer {
    const index = find(s.currentNode(), s.currentProc()) orelse return null;
    for (&timers) |*t| if (t.used and t.proc == index and std.meta.eql(t.id, id)) return t;
    return null;
}

fn newTimer(s: *Sim) ?*Timer {
    const index = here(s) orelse return null;
    for (&timers) |*t| if (!t.used) {
        t.* = .{ .used = true, .proc = index };
        t.core.holders = 1;
        return t;
    };
    s.limitHit(.sys_signal_processes, s.currentNode());
    return null;
}

/// `ITIMER_REAL`, made if there is none.
fn itimer(s: *Sim) ?*Timer {
    if (timerOf(s, null)) |t| return t;
    const t = newTimer(s) orelse return null;
    t.sig = sigalrm;
    return t;
}

fn alarm(s: *Sim, seconds: u32) ?u64 {
    const t = itimer(s) orelse return null;
    const now = t.core.settle(s);
    const left: u64 = if (t.core.next) |at| @intCast(at - now) else 0;
    arm(s, t, if (seconds == 0) null else now + @as(i128, seconds) * std.time.ns_per_s, 0);
    const whole = left / std.time.ns_per_s;
    const part = left % std.time.ns_per_s;
    return whole + @intFromBool((whole == 0 and part > 0) or part >= std.time.ns_per_s / 2);
}

fn micros(sec: i64, usec: i64) ?u64 {
    if (usec < 0 or usec >= std.time.us_per_s) return null;
    return sysfd.specNs(sec, usec * std.time.ns_per_us);
}

fn writeMicros(t: *const Timer, now: i128, out: u64) void {
    // What is left is told in whole microseconds, and never as none.
    const left: u64 = if (t.core.next) |at| @max(1, @as(u64, @intCast(at - now)) / std.time.ns_per_us) else 0;
    const every = t.core.interval_ns / std.time.ns_per_us;
    @as(*align(1) [4]u64, @ptrFromInt(out)).* = .{ every / std.time.us_per_s, every % std.time.us_per_s, left / std.time.us_per_s, left % std.time.us_per_s };
}

fn getitimer(s: *Sim, which: u32, out: u64) ?u64 {
    if (which > 2) return fail(.INVAL);
    if (which != 0) return null;
    if (out == 0) return fail(.FAULT);
    const t = itimer(s) orelse return null;
    writeMicros(t, t.core.settle(s), out);
    return 0;
}

fn setitimer(s: *Sim, which: u32, new: u64, old: u64) ?u64 {
    if (which > 2) return fail(.INVAL);
    if (which != 0) return null;
    const value: [4]i64 = if (new != 0) @as(*align(1) const [4]i64, @ptrFromInt(new)).* else @splat(0);
    const every = micros(value[0], value[1]) orelse return fail(.INVAL);
    const first = micros(value[2], value[3]) orelse return fail(.INVAL);
    const t = itimer(s) orelse return null;
    const now = t.core.settle(s);
    if (old != 0) writeMicros(t, now, old);
    arm(s, t, if (first == 0) null else now + first, every);
    return 0;
}

fn timerCreate(s: *Sim, clock: u32, event_ptr: u64, id_ptr: u64) ?u64 {
    switch (clock) {
        0, 1, 7 => {}, // CLOCK_REALTIME, CLOCK_MONOTONIC, CLOCK_BOOTTIME
        2, 3 => return null, // the processor time's
        8, 9 => return fail(.PERM),
        else => return fail(.INVAL),
    }
    const Event = extern struct { value: u64, signo: i32, notify: i32, tid: i32 };
    const event: ?Event = if (event_ptr != 0) @as(*align(1) const Event, @ptrFromInt(event_ptr)).* else null;
    var notify: Notify = .signal;
    var task: ?TaskId = null;
    if (event) |e| {
        notify = switch (e.notify) {
            0 => .signal,
            1 => .none,
            4 => .thread,
            else => return fail(.INVAL),
        };
        if (notify != .none and (e.signo < 1 or e.signo > 64)) return fail(.INVAL);
        if (notify == .thread) {
            task = systhread.taskOfTid(e.tid) orelse if (e.tid == @as(i32, @bitCast(@as(u32, @truncate(syscalls.raw6(186, 0, 0, 0, 0, 0, 0)))))) s.current else return fail(.INVAL);
            if (s.tasks[task.?].node != s.currentNode() or s.tasks[task.?].proc != s.currentProc()) return fail(.INVAL);
        }
    }
    if (id_ptr == 0) return fail(.FAULT);
    const t = newTimer(s) orelse return fail(.AGAIN);
    const p = &procs.?[t.proc];
    t.id = p.next_timer;
    p.next_timer += 1;
    t.core.clock = clock;
    t.notify = notify;
    t.task = task;
    t.sig = if (event) |e| (if (notify == .none) 0 else @intCast(e.signo)) else sigalrm;
    t.value = if (event) |e| e.value else @intCast(t.id.?);
    @as(*align(1) i32, @ptrFromInt(id_ptr)).* = t.id.?;
    return 0;
}

fn timerSettime(s: *Sim, id: i32, flags: u32, new: u64, old: u64) u64 {
    if (new == 0) return fail(.INVAL);
    const value = @as(*align(1) const [4]i64, @ptrFromInt(new)).*;
    const every = sysfd.specNs(value[0], value[1]) orelse return fail(.INVAL);
    const first = sysfd.specNs(value[2], value[3]) orelse return fail(.INVAL);
    const t = timerOf(s, id) orelse return fail(.INVAL);
    const now = t.core.settle(s);
    if (old != 0) sysfd.writeSpec(&t.core, now, old);
    // One that went off before and was not seen is not this setting's.
    const place: u8 = @intCast((@intFromPtr(t) - @intFromPtr(&timers)) / @sizeOf(Timer) + 1);
    dropOf(place);
    t.overrun = 0;
    arm(s, t, if (first == 0) null else if (flags & 1 != 0) first else now + first, every);
    return 0;
}

fn timerGettime(s: *Sim, id: i32, out: u64) u64 {
    const t = timerOf(s, id) orelse return fail(.INVAL);
    if (out == 0) return fail(.FAULT);
    sysfd.writeSpec(&t.core, t.core.settle(s), out);
    return 0;
}

fn arm(s: *Sim, t: *Timer, first: ?i128, every: u64) void {
    t.core.next = first;
    t.core.interval_ns = if (first == null) 0 else every;
    t.core.ticks = 0;
    if (first == null) return;
    const p = &procs.?[t.proc];
    if (p.runner) |id| return s.wakeRunner(id);
    p.runner = s.spawnRunner(runTimers, std.mem.asBytes(&t.proc)) orelse return;
}

/// A task of the process, though none of the program's: it waits for its
/// timers, and sends what they send.
fn runTimers(context: *const anyopaque) void {
    const index = @as(*align(1) const Index, @ptrCast(context)).*;
    const s = Sim.activeOrNull() orelse return;
    const me = s.current;
    while (true) {
        if (!procs_used[index] or procs.?[index].runner != me) return;
        var wakes: ?u64 = null;
        for (&timers, 0..) |*t, i| {
            if (!t.used or t.proc != index) continue;
            const now = t.core.settle(s);
            const times = t.core.ticks;
            t.core.ticks = 0;
            if (times > 0) wentOff(s, t, @intCast(i + 1), times);
            // It may have ended the process, and this.
            if (!procs_used[index] or procs.?[index].runner != me) return;
            if (t.used) wakes = sysfd.earliest(wakes, t.core.due(s, now));
        }
        const until = wakes orelse break;
        if (until <= s.now_ns) continue;
        s.block(.sleep, until, false);
    }
    procs.?[index].runner = null;
}

fn wentOff(s: *Sim, t: *Timer, place: u8, times: u64) void {
    if (t.notify == .none) return;
    const id = t.id orelse {
        _ = send(s, t.proc, null, .{ .signo = t.sig, .code = si_kernel }, 0);
        return;
    };
    for (pending[0..pending_len]) |*e| if (e.timer == place) {
        e.info.uid = @intCast(@min(e.info.uid + times, std.math.maxInt(i32)));
        return;
    };
    if (t.notify == .thread and t.task == null) return;
    _ = send(s, t.proc, t.task, .{ .signo = t.sig, .code = si_timer, .pid = id, .uid = @intCast(@min(times - 1, std.math.maxInt(i32))), .value = t.value }, place);
}
