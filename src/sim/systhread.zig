//! Threads in system-call mode (plan §9.2, `plan3.md` D9): a `clone` that
//! starts a thread starts a simulated task instead.
//!
//! The simulation has one real thread and switches fibers on it. A thread
//! the code under test starts (`pthread_create`, `std.Thread.spawn`) is a
//! `clone` with a stack and a thread pointer of its own. Here that call
//! makes a task whose fiber begins where the child would have: at the
//! instruction after the `syscall`, with the parent's registers, `rax` 0,
//! the stack the caller gave, and the caller's thread pointer in `fs`. From
//! then on it is a task like any other. It runs until it makes a system
//! call (every emulated call is a point where the scheduler may switch),
//! its waits are the simulator's, and the scheduler's decisions are the
//! seed's.
//!
//! **The thread pointer.** Every task has run on one `fs` base until now.
//! A thread has its own (its `errno`, its `pthread_self`), and the
//! simulator's own thread-local state must still be found from inside a
//! signal handler that a thread's system call raised. So the handlers are
//! entered through a wrapper (`syscalls.Homed`) that looks the caller's
//! `fs` base up among the simulated threads' (a table of the process, not
//! of a thread), loads the simulator's if it is one of them, and puts the
//! caller's back on return. That needs the FSGSBASE instructions (a
//! processor from 2012 on, Linux 5.9); without them `clone` stays a stray
//! call.
//!
//! **The stack.** A thread's system calls are answered on the thread's own
//! stack: the signal frame, the emulator and the simulator's file and
//! network code all run there. A small thread stack (musl's default is
//! 128 KiB) leaves less room for that than a task's fiber stack does.
//!
//! **What a thread may do.** Make system calls. It may not call `env.io`
//! or anything else of the simulator directly: under its own thread
//! pointer the simulator's thread-local state is not there.
//!
//! **Between two system calls** a thread runs alone, unless
//! `Options.thread_preempt_ppm` has it stopped between two instructions; a
//! loop that waits for another thread by reading memory is recognized, and
//! the other runs (`sysstep.zig`, revision 215).
//!
//! Emulated, beside `clone`: `exit` of a thread (with the wake of whoever
//! joins it, `CLONE_CHILD_CLEARTID`), `gettid`, `set_tid_address`,
//! `sched_yield`, `set_robust_list` (accepted), `clone3` (`ENOSYS`, which libc takes as
//! an old kernel and falls back from), `rseq` (accepted, on processor 0:
//! see `rseq`), and a thread's `munmap` of
//! the stack it is running on, which is put off until it has left it. Its
//! signals are `syssignal.zig`'s.
//!
//! A `clone` that is not a thread is `sysproc.zig`'s.
//!
//! Not emulated: thread-directed anything else (affinity, priorities, names).

const std = @import("std");
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const syscalls = @import("syscalls.zig");
const sysemu = @import("sysemu.zig");
const sysstep = @import("sysstep.zig");
const sysuring = @import("sysuring.zig");
const syssignal = @import("syssignal.zig");
const sysproc = @import("sysproc.zig");

const E = linux.E;

pub const threads_max = 64;
/// Thread numbers start here: above any the kernel gives (`pid_max` is at
/// most 2^22).
const tid_base: i32 = 0x3000_0000;

/// What `syscalls.enterUser` loads: the general registers as the signal
/// frame holds them (`gregs` 0 to 17), then the `fs` base.
pub const Entry = extern struct {
    gregs: [18]u64,
    fs: u64,
};

const reg_rax = 13;
const reg_rsp = 15;
const reg_rip = 16;

const Thread = struct {
    used: bool = false,
    task: Sim.TaskId = 0,
    /// Its number: never given twice in a run.
    tid: i32 = 0,
    node: u16 = 0,
    /// Where to write 0, and wake, when the thread exits.
    clear_tid: u64 = 0,
    entry: Entry = undefined,
    /// Its `struct rseq`, if it registered one.
    rseq: u64 = 0,
};

const Unmap = struct { address: u64, len: u64, task: Sim.TaskId, node: u16 };

threadlocal var threads: [threads_max]Thread = @splat(.{});
threadlocal var live: u32 = 0;
threadlocal var next_tid: i32 = tid_base;
/// Stacks whose thread asked to unmap them while standing on them.
threadlocal var unmaps: [threads_max]Unmap = undefined;
threadlocal var unmaps_len: usize = 0;

/// A run begins: no thread, and every mask empty.
pub fn reset() void {
    flushUnmaps(null);
    for (&threads) |*t| if (t.used) syscalls.unregisterThreadBase(t.entry.fs);
    sysstep.reset();
    threads = @splat(.{});
    live = 0;
    next_tid = tid_base;
    syscalls.setThreadCalls(false);
}

/// A node crashed (null: every node): its threads are gone with their
/// tasks. Their stacks stay mapped: they are the library's, which is gone
/// too.
pub fn dropNode(node: ?u16) void {
    for (&threads) |*t| {
        if (!t.used) continue;
        if (node) |n| if (t.node != n) continue;
        syscalls.unregisterThreadBase(t.entry.fs);
        t.used = false;
        live -= 1;
    }
    // A dropped thread's request to unmap its stack is dropped with it.
    var i: usize = 0;
    while (i < unmaps_len) {
        if (node == null or unmaps[i].node == node.?) {
            unmaps_len -= 1;
            unmaps[i] = unmaps[unmaps_len];
        } else i += 1;
    }
    if (live == 0) syscalls.setThreadCalls(false);
}

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

/// The task `task` is dropped (its process was killed): if it is a
/// thread, the thread is gone with it, and a priority-inheriting futex it
/// held goes to its first waiter, as Linux's exit hands it over. Its stack
/// stays mapped, as in a crash; whoever could join it was in its process
/// too.
pub fn dropTask(s: *Sim, task: Sim.TaskId) void {
    const t = threadOf(task) orelse return;
    sysemu.piThreadExit(s, tidOf(t));
    syscalls.unregisterThreadBase(t.entry.fs);
    t.used = false;
    live -= 1;
    var i: usize = 0;
    while (i < unmaps_len) {
        if (unmaps[i].task == task) {
            unmaps_len -= 1;
            unmaps[i] = unmaps[unmaps_len];
        } else i += 1;
    }
    if (live == 0) syscalls.setThreadCalls(false);
}

fn threadOf(task: Sim.TaskId) ?*Thread {
    if (live == 0) return null;
    for (&threads) |*t| {
        if (t.used and t.task == task) return t;
    }
    return null;
}

/// The end of the stack thread `id` was given.
pub fn stackOf(id: Sim.TaskId) ?u64 {
    const t = threadOf(id) orelse return null;
    return t.entry.gregs[reg_rsp];
}

/// Whether a simulated thread is alive.
pub fn any() bool {
    return live != 0;
}

fn tidOf(t: *const Thread) i32 {
    return t.tid;
}

/// The running task's thread number if it is a simulated thread.
pub fn currentTid(s: *const Sim) ?i32 {
    return if (threadOf(s.current)) |t| tidOf(t) else null;
}

/// The running thread's thread pointer, if it is a simulated one.
pub fn currentBase(s: *const Sim) ?u64 {
    return if (threadOf(s.current)) |t| t.entry.fs else null;
}

/// The running task is stopped between two instructions: a restartable
/// sequence it is in the middle of begins again at its abort handler, as
/// after a preemption by the kernel.
pub fn interrupted(s: *const Sim, gregs: [*]u64) void {
    const t = threadOf(s.current) orelse return;
    if (t.rseq == 0) return;
    const cs = @as(*align(1) u64, @ptrFromInt(t.rseq + 8));
    if (cs.* == 0) return;
    const sequence = @as([*]align(1) const u64, @ptrFromInt(cs.*)); // version and flags, start, length, abort
    cs.* = 0;
    if (gregs[reg_rip] -% sequence[1] < sequence[2]) gregs[reg_rip] = sequence[3];
}

/// The task that is the simulated thread of this number.
pub fn taskOfTid(tid: i32) ?Sim.TaskId {
    if (live == 0) return null;
    for (&threads) |*t| if (t.used and t.tid == tid) return t.task;
    return null;
}

/// Whether a simulated thread of this number is alive.
pub fn tidAlive(tid: i32) bool {
    if (live == 0) return false;
    for (&threads) |*t| {
        if (t.used and t.tid == tid) return true;
    }
    return false;
}

/// Unmaps the stacks put off, but not one whose thread is still on it: the
/// running task, or one that has not exited.
fn flushUnmaps(running: ?Sim.TaskId) void {
    var i: usize = 0;
    while (i < unmaps_len) {
        const u = unmaps[i];
        // One stopped between its `munmap` and its exit is on it still,
        // though another runs.
        if (running != null and (u.task == running.? or threadOf(u.task) != null)) {
            i += 1;
            continue;
        }
        _ = syscalls.raw6(11, u.address, u.len, 0, 0, 0, 0);
        unmaps_len -= 1;
        unmaps[i] = unmaps[unmaps_len];
    }
}

/// Entry point from `sysemu.emulate`: the value for `rax`, or null for a
/// call that is not emulated here (which, for a call the harness makes
/// too, means it is made for real).
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    return switch (number) {
        56 => clone(s, a),
        435 => fail(.NOSYS), // clone3: libc falls back to clone
        // Only a simulated thread's: on the thread the run began on,
        // libc registered with the kernel before the run, and a program
        // that registers by itself is told there is no such call.
        334 => if (threadOf(s.current) == null) fail(.NOSYS) else rseq(threadOf(s.current).?, a[0], a[1], a[2]),
        273 => 0, // set_robust_list
        24 => blk: { // sched_yield
            s.yieldNow();
            break :blk 0;
        },
        60 => exit(s, a),
        186 => if (threadOf(s.current)) |t| @intCast(tidOf(t)) else sysproc.emulateThread(s, 186, a),
        218 => if (threadOf(s.current)) |t| blk: {
            t.clear_tid = a[0];
            break :blk @intCast(tidOf(t));
        } else sysproc.emulateThread(s, 218, a),
        11 => munmap(s, a[0], a[1]),
        else => null,
    };
}

const clone_vm = 0x100;
const clone_thread = 0x10000;
const clone_settls = 0x80000;
const clone_parent_settid = 0x100000;
const clone_child_cleartid = 0x200000;
const clone_child_settid = 0x1000000;

fn clone(s: *Sim, a: *const [6]u64) ?u64 {
    const flags = a[0];
    const stack = a[1];
    // A thread, with a stack and a thread pointer of its own. A new
    // process is `sysproc.zig`'s.
    const needed = clone_vm | clone_thread | clone_settls;
    if (flags & clone_thread == 0) return sysproc.clone(s, a);
    if (flags & needed != needed or stack == 0) return null;
    if (!syscalls.homing()) return null;
    const frame = syscalls.frame() orelse return null;
    flushUnmaps(s.current);
    const t = for (&threads) |*t| {
        if (!t.used) break t;
    } else {
        s.limitHit(.sys_threads, s.currentNode());
        return fail(.AGAIN);
    };
    t.* = .{ .used = true, .node = s.currentNode(), .tid = next_tid };
    next_tid += 1;
    @memcpy(&t.entry.gregs, frame[0..18]);
    t.entry.gregs[reg_rax] = 0;
    t.entry.gregs[reg_rsp] = stack;
    t.entry.fs = a[4];
    if (!syscalls.registerThreadBase(t.entry.fs)) {
        t.used = false;
        // Full, or no thread pointer to home (which `homing` above rules
        // out): the table is what ran out.
        if (t.entry.fs > 1) s.limitHit(.sys_thread_bases, s.currentNode());
        return fail(.AGAIN);
    }
    const index: u32 = @intCast((@intFromPtr(t) - @intFromPtr(&threads)) / @sizeOf(Thread));
    const task = s.spawnThread(start, std.mem.asBytes(&index)) orelse {
        syscalls.unregisterThreadBase(t.entry.fs);
        t.used = false;
        return fail(.AGAIN);
    };
    t.task = task;
    live += 1;
    syscalls.setThreadCalls(true);
    sysstep.begin();
    const tid = tidOf(t);
    if (flags & clone_parent_settid != 0 and a[2] != 0) @as(*align(1) i32, @ptrFromInt(a[2])).* = tid;
    if (flags & clone_child_settid != 0 and a[3] != 0) @as(*align(1) i32, @ptrFromInt(a[3])).* = tid;
    if (flags & clone_child_cleartid != 0) t.clear_tid = a[3];
    // The child may run first, as on a real machine.
    s.yieldPoint();
    return @intCast(tid);
}

/// The new task's first and only function: it becomes the thread.
fn start(context: *const anyopaque) void {
    const index = @as(*align(1) const u32, @ptrCast(context)).*;
    const entry = &threads[index].entry;
    // The parent's flags, without what the parent is stepped by.
    const selector = syscalls.untrap();
    if (Sim.activeOrNull()) |s| sysstep.goesOn(s, &entry.gregs);
    syscalls.selectorRestore(selector);
    syscalls.enterUser(entry);
}

/// `exit` of a thread: its task ends. Of anything else: not ours.
fn exit(s: *Sim, a: *const [6]u64) ?u64 {
    const t = threadOf(s.current) orelse return sysproc.emulateThread(s, 60, a);
    const clear = t.clear_tid;
    sysuring.threadEnded(s, tidOf(t));
    // A PI lock it holds goes to its first waiter (`exit_pi_state_list`).
    sysemu.piThreadExit(s, tidOf(t));
    syscalls.unregisterThreadBase(t.entry.fs);
    syssignal.ended(s, s.current);
    t.used = false;
    live -= 1;
    if (live == 0) syscalls.setThreadCalls(false);
    s.exitThread(if (clear != 0) @ptrFromInt(clear) else null);
}

/// `rseq`, which glibc makes in every thread it starts and takes no
/// refusal of: when the thread the program began on was registered, a
/// thread whose registration fails aborts the process ("rseq registration
/// failed"). So the registration is accepted and never given to the
/// kernel, whose one registration for the real thread stands. The area is
/// filled as the kernel fills it, with processor 0, which is where
/// `sched_getcpu` then says every simulated thread runs. The kernel
/// restarts a registered critical section when its thread is preempted or
/// moved, and so does the simulation (`interrupted`). Laxer than the kernel, which also checks the area's
/// alignment, its length (32 bytes or more) and the signature. On the
/// thread a run began on, glibc's `sched_getcpu` reads the area the kernel
/// keeps, and says the machine's processor: that one answer is not the
/// simulation's.
fn rseq(t: *Thread, area: u64, len: u64, flags: u64) u64 {
    if (flags & 1 != 0) { // RSEQ_FLAG_UNREGISTER
        t.rseq = 0;
        return 0;
    }
    if (area == 0) return fail(.FAULT);
    if (len < 20) return fail(.INVAL);
    const words: [*]align(1) u32 = @ptrFromInt(area);
    words[0] = 0; // cpu_id_start
    words[1] = 0; // cpu_id
    if (len >= 28) {
        words[5] = 0; // node_id
        words[6] = 0; // mm_cid
    }
    t.rseq = area;
    return 0;
}

/// A thread's `munmap` of the stack it stands on (a detached thread frees
/// its own stack, then exits, in two system calls with nothing between
/// them): put off until the thread has gone.
fn munmap(s: *Sim, address: u64, len: u64) ?u64 {
    _ = threadOf(s.current) orelse return null;
    const frame = syscalls.frame() orelse return null;
    const sp = frame[reg_rsp];
    if (sp < address or sp >= address +| len) return null;
    if (unmaps_len == unmaps.len) return null;
    unmaps[unmaps_len] = .{ .address = address, .len = len, .task = s.current, .node = s.currentNode() };
    unmaps_len += 1;
    return 0;
}

comptime {
    _ = sysemu;
}
