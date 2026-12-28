//! Processes in system-call mode (revision 220): `fork`, `vfork` and a
//! `clone` that makes one, `execve`, `exit_group`, `wait4` and `waitid`.
//!
//! The simulation is one process with one memory. A child is a task, with
//! a process number of its own (`Sim.procs`, as a program
//! `std.process.spawn` started has), and it follows `vfork`'s rules
//! whatever made it: **the parent waits until the child calls `execve` or
//! ends**. Until then the child stands where its parent stood, on the
//! parent's own stack, which it goes on using from there:
//!
//! - What the parent has below its stack pointer (the call it is in, whose
//!   frames are the simulator's) is put aside when the child begins and
//!   put back when it is done.
//! - What is above, the frames of the functions the parent is in, is the
//!   child's own copy after a `fork`, as it is on Linux: the two copies
//!   change places whenever the child stops running and goes on
//!   (`switching`), so other tasks only ever see the parent's. After a
//!   `vfork` it is the parent's, on Linux too.
//! - Everything else is shared: what the child writes to a global or to
//!   the heap, its parent finds there. A child that sets up descriptors
//!   and signals and calls `execve`, which is what almost every child does,
//!   writes nothing the parent looks at.
//! - A child given a stack of its own (`posix_spawn`'s) runs on its
//!   task's, which is larger: a system call's own frames would not fit
//!   on what a C library sets aside.
//!
//! `execve` runs what the test registered under that name
//! (`Env.registerProgram`), as `std.process.spawn` does, with the
//! descriptors that are not close-on-exec, the ignored signals and the
//! mask: in the same task, on its own stack from the top.
//!
//! A child that has not called `execve` ends with its parent, or with the
//! thread that made it.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const syscalls = @import("syscalls.zig");
const sysemu = @import("sysemu.zig");
const systhread = @import("systhread.zig");
const syssignal = @import("syssignal.zig");

const E = linux.E;
const TaskId = Sim.TaskId;

const reg_rax = 13;
const reg_rsp = 15;

const Child = struct {
    used: bool = false,
    task: TaskId = 0,
    parent: TaskId = 0,
    /// The parent is stopped until it calls `execve` or ends.
    waited: bool = false,
    /// It stands on the parent's stack, whose bytes from `low` to `mid`
    /// are the parent's to have back, and those from `mid` to `high` its
    /// own to change.
    borrows: bool = false,
    /// It has run: the copies are taken.
    begun: bool = false,
    low: u64 = 0,
    mid: u64 = 0,
    high: u64 = 0,
    below: []u8 = &.{},
    /// Whichever of the two copies is not on the stack.
    above: []u8 = &.{},
    context: syssignal.Context align(64) = undefined,
    float: [syssignal.float_max]u8 align(64) = undefined,
    fs: u64 = 0,
    /// Where a C library keeps the thread's number, which the child wrote
    /// its own over.
    tid_at: u64 = 0,
    tid_was: i32 = 0,
    plain: bool = false,
};

threadlocal var children: ?*[Sim.procs_max]Child = null;
threadlocal var live: u32 = 0;
threadlocal var places: [places_max]Place = @splat(.{});
const places_max = @import("../model/net.zig").nodes_limit * Sim.procs_per_node;
threadlocal var places_said = false;

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

/// A run begins.
pub fn reset() void {
    if (children) |all| for (all) |*c| if (c.used) drop(c);
    live = 0;
    if (places_said) places = @splat(.{});
    places_said = false;
}

fn drop(c: *Child) void {
    if (c.below.len != 0) std.heap.page_allocator.free(c.below);
    if (c.above.len != 0) std.heap.page_allocator.free(c.above);
    c.below = &.{};
    c.above = &.{};
    c.used = false;
    live -= 1;
}

fn childOf(task: TaskId) ?*Child {
    if (live == 0) return null;
    for (children.?) |*c| if (c.used and c.task == task) return c;
    return null;
}

/// The child whose process task `id` is of, whichever of its tasks that
/// is: they all see the child's copy of the stack.
fn ownerOf(s: *const Sim, id: TaskId) ?*Child {
    if (live == 0) return null;
    for (children.?) |*c| {
        if (c.used and (c.task == id or s.nodeOfTask(c.task) == s.nodeOfTask(id) and s.procOfTask(c.task) == s.procOfTask(id))) return c;
    }
    return null;
}

/// Whether task `id` is a child that has called no `execve` yet.
pub fn isChild(id: TaskId) bool {
    return childOf(id) != null;
}

/// Whether it stands on its parent's stack.
pub fn borrows(id: TaskId) bool {
    return if (childOf(id)) |c| c.borrows else false;
}

// --- the stack -------------------------------------------------------------------

fn swap(c: *Child) void {
    const there = @as([*]u8, @ptrFromInt(c.mid))[0..c.above.len];
    var i: usize = 0;
    var chunk: [1024]u8 = undefined;
    while (i < there.len) {
        const n = @min(chunk.len, there.len - i);
        @memcpy(chunk[0..n], there[i..][0..n]);
        @memcpy(there[i..][0..n], c.above[i..][0..n]);
        @memcpy(c.above[i..][0..n], chunk[0..n]);
        i += n;
    }
}

/// The child's copies are on the stack: its parent's first, if that is a
/// child too.
fn install(s: *const Sim, c: *Child) void {
    if (!c.borrows) return;
    if (ownerOf(s, c.parent)) |p| install(s, p);
    swap(c);
}

fn uninstall(s: *const Sim, c: *Child) void {
    if (!c.borrows) return;
    swap(c);
    if (ownerOf(s, c.parent)) |p| uninstall(s, p);
}

/// Task `prev` stops running and `next` goes on (`Sim.switchToTask`). Runs
/// on `prev`'s stack, below what changes places.
pub fn switching(s: *const Sim, prev: TaskId, next: TaskId) void {
    if (live == 0) return;
    const from = ownerOf(s, prev);
    const to = ownerOf(s, next);
    if (from == to) return;
    if (from) |c| if (c.begun) uninstall(s, c);
    if (to) |c| if (c.begun) install(s, c);
}

/// The child is done with its parent's stack, and does not stand on it:
/// the parent has it back and goes on.
fn release(s: *Sim, c: *Child) void {
    if (c.borrows and c.begun) {
        // As its parent sees the stack, which may be a child too: what it
        // has back may lie in what is its own copy.
        const above = ownerOf(s, c.parent);
        if (ownerOf(s, s.current) == c) swap(c) else if (above) |p| install(s, p);
        @memcpy(@as([*]u8, @ptrFromInt(c.low))[0..c.below.len], c.below);
        if (above) |p| uninstall(s, p);
        // Its tasks that go with it end no wait there.
        s.leaveGroups(c.task, c.low, c.high);
    }
    if (c.plain) forgetTid(c);
    const parent = c.parent;
    const waited = c.waited;
    drop(c);
    if (waited) s.childLetsGo(parent);
}

/// The number of the thread the C library keeps for itself, which a child
/// writes anew (`CLONE_CHILD_SETTID`; musl's `_Fork` does it itself), is
/// the parent's again.
fn forgetTid(c: *Child) void {
    if (c.tid_at != 0) @as(*align(1) i32, @ptrFromInt(c.tid_at)).* = c.tid_was;
    if (!builtin.link_libc) return;
    const pid = Sim.active().pidOfTask(c.task);
    const base = syscalls.homeBase();
    if (base == 0) return;
    // `struct pthread`, no further than its page unless it must be.
    const end = @max(base + 128, @min(base + 2304, std.mem.alignForward(u64, base + 1, 4096)));
    var at = base;
    while (at + 4 <= end) : (at += 4) {
        const word: *i32 = @ptrFromInt(at);
        if (word.* == pid) word.* = c.tid_was;
    }
}

/// The child's first and only function on its task's own stack: it becomes
/// what its parent was.
fn begin(context: *const anyopaque, _: *anyopaque) void {
    const slot = @as(*const u8, @ptrCast(context)).*;
    const c = &children.?[slot];
    _ = syscalls.untrap();
    const s = Sim.active();
    if (c.borrows) {
        if (ownerOf(s, c.parent)) |p| install(s, p);
        // The parent is stopped by now: this is where.
        c.low = s.stackPointerOf(c.parent) - 128;
        c.below = std.heap.page_allocator.alloc(u8, c.mid - c.low) catch @panic("tardis: out of memory");
        @memcpy(c.below, @as([*]const u8, @ptrFromInt(c.low))[0..c.below.len]);
        if (c.high > c.mid) {
            c.above = std.heap.page_allocator.alloc(u8, c.high - c.mid) catch @panic("tardis: out of memory");
            @memcpy(c.above, @as([*]const u8, @ptrFromInt(c.mid))[0..c.above.len]);
        }
        c.begun = true;
    }
    if (c.tid_at != 0) @as(*align(1) i32, @ptrFromInt(c.tid_at)).* = s.pidOfTask(c.task);
    syscalls.resumeFrom(&c.context, c.fs);
}

const Other = struct { node: Sim.NodeId, proc: u8, term: std.process.Child.Term };
const After = union(enum) { exit: u8, signal: std.process.Child.Term, exec: u8, other: Other };
threadlocal var after: After = undefined;

/// The running child leaves the parent's stack for its own, for good, and
/// does what `then` says there.
fn leave(s: *Sim, then: After) noreturn {
    after = then;
    syscalls.fromStack(&land, s, s.stackTopOf(s.current));
}

fn land(context: *anyopaque) callconv(.c) noreturn {
    const s: *Sim = @ptrCast(@alignCast(context));
    const then = after;
    if (childOf(s.current)) |c| {
        release(s, c);
        // What it allocated goes with the memory it had to itself.
        s.memoryKept(s.currentNode(), s.currentProc());
    }
    switch (then) {
        .exit => |code| s.exitProgram(code),
        .signal => |term| {
            s.endBySignal(s.currentNode(), s.currentProc(), term);
            unreachable;
        },
        .other => |o| {
            s.endBySignal(o.node, o.proc, o.term);
            s.endBySignal(s.currentNode(), s.currentProc(), .{ .signal = .KILL });
            unreachable;
        },
        .exec => |program| {
            var place = placeOf(s.currentNode(), s.currentProc());
            place.fresh = false;
            sayPlace(s.currentNode(), s.currentProc(), place);
            s.runProgram(program, &args[Sim.programOf(s.currentProc()).?].?.given);
        },
    }
}

// --- ends ------------------------------------------------------------------------

/// The running task's process is about to end by `term` (`Sim.endBySignal`).
/// A child on its parent's stack leaves it first, and does not come back.
pub fn ending(s: *Sim, term: std.process.Child.Term) void {
    const c = childOf(s.current) orelse return;
    if (c.borrows) leave(s, .{ .signal = term });
    release(s, c);
}

/// The running task is about to end process `proc` of `node`, not its own.
/// A child that stands on that one's stack leaves it first, and ends too.
pub fn endingOther(s: *Sim, node: Sim.NodeId, proc: u8, term: std.process.Child.Term) void {
    var c = childOf(s.current) orelse return;
    while (true) {
        if (!c.borrows) return;
        if (s.nodeOfTask(c.parent) == node and s.procOfTask(c.parent) == proc)
            leave(s, .{ .other = .{ .node = node, .proc = proc, .term = term } });
        c = childOf(c.parent) orelse return;
    }
}

/// Task `id`, another than the running one, is dropped.
pub fn dropped(s: *Sim, id: TaskId) void {
    if (childOf(id)) |c| release(s, c);
}

/// The first child whose parent is gone, which ends too.
pub fn orphan(s: *const Sim) ?TaskId {
    if (live == 0) return null;
    for (children.?) |*c| if (c.used and c.waited and !s.waitsForChild(c.parent, c.task)) {
        c.waited = false;
        // Nobody wants the stack back.
        c.borrows = false;
        return c.task;
    };
    return null;
}

/// The running task has come to the end of its first function. A child on
/// its parent's stack returned from the function that made it: what it
/// came to the end of is its parent's.
pub fn finishing(s: *Sim) void {
    const c = childOf(s.current) orelse return;
    if (!c.borrows) return;
    if (s.config.report) std.debug.print("tardis: a child of fork returned out of the task its parent runs: end it with exec or _exit (docs/threads.md)\n", .{});
    syscalls.noteStray(57);
    leave(s, .{ .exit = 1 });
}

/// Node `node` crashed (null: every node): its tasks are gone, but for the
/// test's body.
pub fn dropNode(s: *Sim, node: ?Sim.NodeId) void {
    if (live == 0) return;
    for (children.?) |*c| {
        if (!c.used) continue;
        if (node) |n| if (s.nodeOfTask(c.parent) != n) continue;
        if (s.waitsForChild(c.parent, c.task)) release(s, c) else drop(c);
    }
}

// --- calls -----------------------------------------------------------------------

pub fn handles(number: u64) bool {
    return switch (number) {
        57, 58, 59, 322, 231, 61, 247, 110, 80, 81, 105, 106, 113, 114, 117, 119, 109, 111, 112, 121, 124 => true,
        else => false,
    };
}

/// Entry point from `sysemu`: the value for `rax`, or null for a call that
/// is not answered here.
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    return switch (number) {
        57 => clone(s, &.{ 17, 0, 0, 0, 0, 0 }),
        58 => clone(s, &.{ 17 | clone_vm | clone_vfork, 0, 0, 0, 0, 0 }),
        59 => exec(s, a[0], a[1], a[2]),
        322 => execveat(s, a),
        231 => exit(s, a[0]),
        61 => wait4(s, a),
        247 => waitid(s, a),
        110 => s.parentPid(),
        80 => s.changeDir(textOf(a[0]) orelse return fail(.FAULT)),
        81 => sysemu.changeDirTo(s, a[0]),
        105, 106 => setIds(s, number == 105, a[0..1]),
        113, 114 => setIds(s, number == 113, a[0..2]),
        117, 119 => setIds(s, number == 117, a[0..3]),
        109 => setGroup(s, a[0], a[1]),
        111 => placeAsked(s, 0, false), // getpgrp
        121 => placeAsked(s, a[0], false), // getpgid
        124 => placeAsked(s, a[0], true), // getsid
        112 => setSession(s),
        else => null,
    };
}

/// `exit` of a task that is no simulated thread, `gettid` and
/// `set_tid_address` of a child: null for any other task.
pub fn emulateThread(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    switch (number) {
        60 => return if (Sim.programOf(s.currentProc()) != null and s.isFirstOfProgram()) exit(s, a[0]) else null,
        186, 218 => return if (isChild(s.current)) @intCast(s.pidOfTask(s.current)) else null,
        else => return null,
    }
}

const clone_vm = 0x100;
const clone_vfork = 0x4000;
const clone_parent_settid = 0x100000;
const clone_child_cleartid = 0x200000;
const clone_child_settid = 0x1000000;

/// A `clone` that is not a thread's.
pub fn clone(s: *Sim, a: *const [6]u64) ?u64 {
    const flags = a[0];
    const known = 0xff | clone_vm | clone_vfork | clone_parent_settid | clone_child_cleartid | clone_child_settid;
    if (flags & ~@as(u64, known) != 0) return null;
    const vm = flags & clone_vm != 0;
    const frame = syscalls.frame() orelse return null;
    const own_stack = a[1] != 0 and a[1] != frame[reg_rsp];
    // A stack of its own in a memory of its own is asked for by nobody.
    if (own_stack and !vm) return null;
    if (!vm and builtin.link_libc and (systhread.any() or realThreads() > 1)) {
        // What a C library does in the child, for itself alone, would be
        // done to the threads of both.
        if (s.config.report) std.debug.print("tardis: fork in a program with threads would undo the C library's own list of them, which the simulation has one of: use posix_spawn or vfork, or no libc (docs/threads.md)\n", .{});
        return null;
    }
    // On a handler's own stack it would leave behind the frames of what the
    // handler interrupted.
    const high = if (vm) 0 else stackEnd(s, frame[reg_rsp]) orelse return null;
    if (children == null) {
        children = std.heap.page_allocator.create([Sim.procs_max]Child) catch return fail(.NOMEM);
        for (children.?) |*c| c.used = false;
    }
    s.yieldPoint();
    const slot = s.forkProgram(begin) orelse return fail(.AGAIN);
    const node = s.currentNode();
    const task = s.taskOfProgram(slot);
    const c = &children.?[slot];
    c.used = true;
    live += 1;
    c.task = task;
    c.parent = s.current;
    c.waited = !vm or flags & clone_vfork != 0;
    c.borrows = !own_stack;
    c.below = &.{};
    c.above = &.{};
    c.begun = false;
    c.plain = !vm;
    c.fs = systhread.currentBase(s) orelse 0;
    _ = syssignal.copyContext(frame, &c.context, &c.float);
    c.context.gregs[reg_rax] = 0;
    c.mid = frame[reg_rsp];
    c.high = c.mid;
    if (own_stack) {
        // What the caller laid out at its top comes along.
        const top = std.mem.alignBackward(u64, s.stackTopOf(task) - 1024, 4096) + (a[1] & 4095) - 4096;
        const len = @min(256, std.mem.alignForward(u64, a[1] + 1, 4096) - a[1]);
        @memcpy(@as([*]u8, @ptrFromInt(top))[0..len], @as([*]const u8, @ptrFromInt(a[1]))[0..len]);
        c.context.gregs[reg_rsp] = top;
    } else {
        // Both would run on it at once.
        c.waited = true;
        if (!vm) c.high = high;
    }
    sysemu.forked(s, node, s.currentProc(), s.procOfTask(task));
    syssignal.forked(s, s.procOfTask(task), task, vm);
    var place = placeOf(node, s.currentProc());
    place.fresh = true;
    sayPlace(node, s.procOfTask(task), place);
    const pid = s.pidOfTask(task);
    if (flags & clone_parent_settid != 0 and a[2] != 0) @as(*align(1) i32, @ptrFromInt(a[2])).* = pid;
    c.tid_at = 0;
    c.tid_was = @bitCast(@as(u32, @truncate(syscalls.raw6(186, 0, 0, 0, 0, 0, 0))));
    if (flags & clone_child_settid != 0 and a[3] != 0) {
        c.tid_at = a[3];
        c.tid_was = @as(*align(1) const i32, @ptrFromInt(a[3])).*;
    }
    if (c.waited) s.waitForChild(task) else s.yieldPoint();
    return @intCast(pid);
}

/// The end of the stack `sp`, the running task's stack pointer, is on; null
/// for one that is neither a task's nor a thread's.
fn stackEnd(s: *Sim, sp: u64) ?u64 {
    if (s.stackAround(sp)) |end| return end;
    if (syssignal.onAltNow(s, sp)) return null;
    var id = s.current;
    while (childOf(id)) |c| {
        if (!c.borrows) return null;
        id = c.parent;
    }
    return systhread.stackOf(id);
}

/// The real threads of the test: `/proc/self/task` has a link for each.
fn realThreads() u64 {
    var stat: [18]u64 = undefined;
    if (@as(i64, @bitCast(syscalls.raw6(4, @intFromPtr("/proc/self/task"), @intFromPtr(&stat), 0, 0, 0, 0))) < 0) return 1;
    return stat[2] -| 2;
}

/// `exit_group`, of a process that is not the node's own.
fn exit(s: *Sim, status: u64) ?u64 {
    if (s.currentProc() == 0) return null;
    const code: u8 = @truncate(status);
    if (Sim.programOf(s.currentProc()) != null and s.isFirstOfProgram()) leave(s, .{ .exit = code });
    s.endBySignal(s.currentNode(), s.currentProc(), .{ .exited = code });
    unreachable;
}

fn textOf(ptr: u64) ?[]const u8 {
    if (ptr == 0) return null;
    return std.mem.span(@as([*:0]const u8, @ptrFromInt(ptr)));
}

/// What a program is given, copied before the stack it lies on is left.
const Args = struct {
    given: Sim.ProgramArgs,
    list: [Sim.proc_args_max][]const u8,
    env: [Sim.proc_env_max][2][]const u8,
    bytes: [Sim.proc_argv_bytes + Sim.proc_env_bytes]u8,
};
/// By program: two may be on their way to another at once.
threadlocal var args: [Sim.procs_max]?*Args = @splat(null);

fn exec(s: *Sim, path_ptr: u64, argv: u64, envp: u64) ?u64 {
    const path = textOf(path_ptr) orelse return fail(.FAULT);
    // The one task there is a program to put in the place of.
    const slot = Sim.programOf(s.currentProc()) orelse return null;
    if (!s.isFirstOfProgram()) {
        if (s.config.report) std.debug.print("tardis: execve is emulated for a program's first task only, which is the one that goes on (docs/threads.md)\n", .{});
        return null;
    }
    if (args[slot] == null) args[slot] = std.heap.page_allocator.create(Args) catch return fail(.NOMEM);
    const g = args[slot].?;
    var used: usize = 0;
    var count: usize = 0;
    if (argv != 0) {
        const list: [*:null]align(1) const ?[*:0]const u8 = @ptrFromInt(argv);
        while (list[count]) |text| : (count += 1) {
            if (count == g.list.len) return fail(.@"2BIG");
            g.list[count] = keep(g, &used, std.mem.span(text), Sim.proc_argv_bytes) orelse return fail(.@"2BIG");
        }
    }
    // As Linux's, since 5.18.
    if (count == 0) {
        g.list[0] = "";
        count = 1;
    }
    var env: usize = 0;
    const env_end = used + Sim.proc_env_bytes;
    if (envp != 0) {
        const list: [*:null]align(1) const ?[*:0]const u8 = @ptrFromInt(envp);
        var i: usize = 0;
        while (list[i]) |text| : (i += 1) {
            const line = std.mem.span(text);
            const at = std.mem.findScalar(u8, line, '=') orelse continue;
            if (env == g.env.len) return fail(.@"2BIG");
            const name = keep(g, &used, line[0..at], env_end) orelse return fail(.@"2BIG");
            g.env[env] = .{ name, keep(g, &used, line[at + 1 ..], env_end) orelse return fail(.@"2BIG") };
            env += 1;
        }
    }
    g.given = .{ .argv = g.list[0..count], .env = g.env[0..env] };
    s.yieldPoint();
    const program = s.programToRun(path, g.given.argv) catch |err| return fail(sysemu.errnoOf(err));
    leave(s, .{ .exec = program });
}

fn keep(g: *Args, used: *usize, text: []const u8, end: usize) ?[]const u8 {
    if (used.* + text.len > end) return null;
    const out = g.bytes[used.*..][0..text.len];
    @memcpy(out, text);
    used.* += text.len;
    return out;
}

fn execveat(s: *Sim, a: *const [6]u64) ?u64 {
    const path = textOf(a[1]) orelse return fail(.FAULT);
    // The descriptor's own file (`fexecve`) has no name to go by.
    if (path.len == 0) return null;
    return exec(s, a[1], a[2], a[3]);
}

// --- waiting ---------------------------------------------------------------------

const w_nohang = 1;
const w_exited = 4;
const w_nowait = 0x1000000;

const Which = union(enum) { any, pid: i32, group: i32 };

const Found = union(enum) { slot: u8, none, running, interrupted };

/// A child of the running task's process that has ended; waits for one if
/// it may.
fn findEnded(s: *Sim, which: Which, nohang: bool) Found {
    s.yieldPoint();
    while (true) {
        const node = s.currentNode();
        var any = false;
        // The one started first, as Linux keeps them.
        var found: ?u8 = null;
        for (0..Sim.procs_max) |i| {
            const slot: u8 = @intCast(i);
            if (!s.isChildProgram(slot)) continue;
            const proc = Sim.programProc(slot);
            switch (which) {
                .any => {},
                .pid => |pid| if (sysemu.pidOf(node, proc) != pid) continue,
                .group => |g| if (groupOf(node, proc) != g) continue,
            }
            any = true;
            if (s.programHasEnded(slot) and (found == null or s.startedBefore(slot, found.?))) found = slot;
        }
        if (found) |slot| return .{ .slot = slot };
        if (!any) return .none;
        if (nohang) return .running;
        s.waitForAnyChild() catch return .interrupted;
    }
}

fn wait4(s: *Sim, a: *const [6]u64) ?u64 {
    const flags: u32 = @truncate(a[2]);
    // WNOHANG, WUNTRACED, WCONTINUED, __WNOTHREAD, __WALL, __WCLONE.
    if (flags & ~@as(u32, w_nohang | 2 | 8 | 0xe0000000) != 0) return fail(.INVAL);
    const pid: i32 = @bitCast(@as(u32, @truncate(a[0])));
    if (pid == std.math.minInt(i32)) return fail(.SRCH);
    const which: Which = if (pid == -1) .any else if (pid > 0) .{ .pid = pid } else .{ .group = if (pid == 0) groupOf(s.currentNode(), s.currentProc()) else -pid };
    const slot = switch (findEnded(s, which, flags & w_nohang != 0)) {
        .slot => |x| x,
        .none => return fail(.CHILD),
        .running => return 0,
        .interrupted => return fail(.INTR),
    };
    const number = sysemu.pidOf(s.currentNode(), Sim.programProc(slot));
    const term = s.programTerm(slot);
    s.reapProgram(slot);
    if (a[1] != 0) @as(*align(1) u32, @ptrFromInt(a[1])).* = switch (term) {
        .exited => |code| @as(u32, code) << 8,
        .signal => |sig| @backingInt(sig),
        else => 0,
    };
    if (a[3] != 0) @memset(@as([*]u8, @ptrFromInt(a[3]))[0..144], 0); // struct rusage
    return @intCast(number);
}

fn waitid(s: *Sim, a: *const [6]u64) ?u64 {
    var child: syssignal.Info = .{ .signo = 0 };
    const rc = waitFor(s, a, &child) orelse return null;
    // Written whatever came of it.
    if (a[2] != 0) {
        const i: *align(1) syssignal.Info = @ptrFromInt(a[2]);
        i.signo = child.signo;
        i.errno = 0;
        i.code = child.code;
        i.pid = child.pid;
        i.uid = child.uid;
        @as(*align(1) u32, @ptrCast(&i.value)).* = @truncate(child.value);
    }
    return rc;
}

fn waitFor(s: *Sim, a: *const [6]u64, child: *syssignal.Info) ?u64 {
    const flags: u32 = @truncate(a[3]);
    // And WSTOPPED, WCONTINUED.
    if (flags & ~@as(u32, w_nohang | w_exited | w_nowait | 2 | 8 | 0xe0000000) != 0) return fail(.INVAL);
    if (flags & (w_exited | 2 | 8) == 0) return fail(.INVAL);
    const id: i32 = @bitCast(@as(u32, @truncate(a[1])));
    const which: Which = switch (@as(u32, @truncate(a[0]))) {
        0 => .any, // P_ALL
        1 => if (id <= 0) return fail(.INVAL) else .{ .pid = id }, // P_PID
        2 => if (id < 0) return fail(.INVAL) else .{ .group = if (id == 0) groupOf(s.currentNode(), s.currentProc()) else id }, // P_PGID
        3 => return null, // P_PIDFD
        else => return fail(.INVAL),
    };
    const slot = switch (findEnded(s, which, flags & w_nohang != 0)) {
        .slot => |x| x,
        .none => return fail(.CHILD),
        .running => return 0,
        .interrupted => return fail(.INTR),
    };
    child.* = syssignal.childInfo(s, s.currentNode(), Sim.programProc(slot), s.programTerm(slot));
    if (flags & w_nowait == 0) s.reapProgram(slot);
    if (a[4] != 0) @memset(@as([*]u8, @ptrFromInt(a[4]))[0..144], 0);
    return 0;
}

// --- groups and users -------------------------------------------------------------

/// What a process has said of its place, or its parent for it.
const Place = struct {
    /// 0: as the node's own process.
    group: i32 = 0,
    session: i32 = 0,
    /// Forked, and no `execve` since.
    fresh: bool = false,
};

fn placeOf(node: Sim.NodeId, proc: u8) Place {
    var p: Place = if (places_said) places[@as(usize, node) * Sim.procs_per_node + proc] else .{};
    if (p.group == 0) p.group = sysemu.pidOf(node, 0);
    if (p.session == 0) p.session = sysemu.pidOf(node, 0);
    return p;
}

fn sayPlace(node: Sim.NodeId, proc: u8, place: Place) void {
    places_said = true;
    places[@as(usize, node) * Sim.procs_per_node + proc] = place;
}

/// The process group of process `proc` of `node`.
pub fn groupOf(node: Sim.NodeId, proc: u8) i32 {
    return placeOf(node, proc).group;
}

/// Program `proc` begins, which the running task's process started.
pub fn started(s: *Sim, proc: u8) void {
    if (!places_said) return;
    var place = placeOf(s.currentNode(), s.currentProc());
    place.fresh = false;
    sayPlace(s.currentNode(), proc, place);
}

/// Whether process `proc` of `node` has the session it is in from itself.
fn leads(node: Sim.NodeId, proc: u8) bool {
    return placeOf(node, proc).session == sysemu.pidOf(node, proc);
}

/// Linux's `setpgid`, check by check.
fn setGroup(s: *Sim, pid_arg: u64, group_arg: u64) u64 {
    const node = s.currentNode();
    const me = s.currentProc();
    const pid: i32 = @bitCast(@as(u32, @truncate(pid_arg)));
    const asked: i32 = @bitCast(@as(u32, @truncate(group_arg)));
    if (asked < 0) return fail(.INVAL);
    const proc = if (pid == 0) me else syssignal.procOf(s, pid) orelse return fail(.SRCH);
    var place = placeOf(node, proc);
    const session = placeOf(node, me).session;
    if (if (Sim.programOf(proc)) |slot| s.isChildProgram(slot) else false) {
        if (place.session != session) return fail(.PERM);
        if (!place.fresh) return fail(.ACCES);
    } else if (proc != me) return fail(.SRCH);
    if (leads(node, proc)) return fail(.PERM);
    const own = sysemu.pidOf(node, proc);
    const group = if (asked == 0) own else asked;
    if (group != own) {
        const there = for (0..Sim.procs_per_node) |i| {
            const other: u8 = @intCast(i);
            if (s.processIs(node, other) and groupOf(node, other) == group) break placeOf(node, other).session;
        } else return fail(.PERM);
        if (there != session) return fail(.PERM);
    }
    place.group = group;
    sayPlace(node, proc, place);
    return 0;
}

fn setSession(s: *Sim) u64 {
    const node = s.currentNode();
    const me = s.currentProc();
    const pid = sysemu.pidOf(node, me);
    if (leads(node, me)) return fail(.PERM);
    for (0..Sim.procs_per_node) |i| {
        if (s.processIs(node, @intCast(i)) and groupOf(node, @intCast(i)) == pid) return fail(.PERM);
    }
    sayPlace(node, me, .{ .group = pid, .session = pid, .fresh = placeOf(node, me).fresh });
    return @intCast(pid);
}

fn placeAsked(s: *Sim, pid_arg: u64, session: bool) u64 {
    const pid: i32 = @bitCast(@as(u32, @truncate(pid_arg)));
    const proc = if (pid == 0) s.currentProc() else syssignal.procOf(s, pid) orelse return fail(.SRCH);
    const place = placeOf(s.currentNode(), proc);
    return @intCast(if (session) place.session else place.group);
}

/// `setuid`, `setreuid`, `setresuid` and the group's: the simulation keeps
/// one user of a process, not three.
fn setIds(s: *Sim, user: bool, ids: []const u64) ?u64 {
    const me = s.currentUser();
    const is = if (user) me.uid else me.gid;
    var to = is;
    for (ids) |x| {
        const id: u32 = @truncate(x);
        if (id == std.math.maxInt(u32)) {
            if (ids.len == 1) return fail(.INVAL);
            continue;
        }
        if (id != is and me.uid != 0) return fail(.PERM);
        to = id;
    }
    if (to == is) return 0;
    // Nobody is anybody without them.
    if (!s.modelsUsers()) return null;
    var next = me;
    if (user) next.uid = to else next.gid = to;
    s.setUser(next);
    return 0;
}
