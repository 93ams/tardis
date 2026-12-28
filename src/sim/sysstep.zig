//! Threads of system-call mode between two system calls (revision 215,
//! plan5.md item 9). A simulated thread runs on until it makes a system
//! call, so two things cannot happen without help: another thread running
//! in the middle of what it does to shared memory, and the end of a loop
//! that waits for another thread by reading memory alone.
//!
//! **Preemption** (`Options.thread_preempt_ppm`). When a thread goes on
//! after a system call, a decision of the seed may say that it is stopped
//! after so many instructions. The processor's trap flag is set, each
//! instruction then raises SIGTRAP, and the handler counts; at the count
//! the scheduler picks, as at any point where it may switch. The count is
//! drawn from 1 to `thread_preempt_instructions`, each power of two as
//! likely as the next, so both a window just after a call and one far from
//! it are met. A thread stopped so may be stopped again when it goes on,
//! up to `preempts_max` times between two calls.
//!
//! **Loops that wait.** While simulated threads exist, a timer looks every
//! 10 ms of processor time whether a system call was made since. If not,
//! the running task is stepped for a while, looking for a state (the
//! registers, the flags, and the stack near its top) that comes back. It
//! then goes round twice more, and what each instruction finds in memory
//! (`x86mem.zig`) must be the same both times: nothing it does changes
//! until something else runs. It is taken to one state of
//! that cycle, whenever the timer came, and waits there until another task
//! has run. Then it goes round again: nothing new, it waits again. With
//! nothing else left to run, such a wait is a deadlock and reported as one.
//! The timer is the machine's; what comes of it depends on the program
//! alone. The state it waits in is the least of the cycle, its registers
//! and stack compared word by word: which that is does not depend on where
//! the process was loaded, unless two of its states differ first in
//! pointers to different mappings.
//!
//! A loop is not recognized if each turn leaves a trace (a count of its
//! turns), or if it uses an instruction `x86mem.zig` does not know; after
//! 10 seconds of processor time a note says so. The upper halves of the
//! AVX registers are not looked at.
//!
//! A thread is stopped wherever it is, also inside a lock of the process.
//! `env.allocator` is left alone, since its calls run as the harness's; the
//! allocator given to `check`, used by a thread directly, is not.
//!
//! The memory looked at is read through the kernel (`process_vm_readv`),
//! which says so when it is not there.
//!
//! Linux on x86_64, with threads (`syscalls.homing`).

const std = @import("std");
const Sim = @import("Sim.zig");
const syscalls = @import("syscalls.zig");
const systhread = @import("systhread.zig");
const syssignal = @import("syssignal.zig");
const x86mem = @import("x86mem.zig");

const reg_rsp = 15;
const reg_rip = 16;
const reg_flags = 17;
const regs_len = 18;
const gregs_offset = 40;
/// From `gregs`, in words: where the vector registers were saved.
const fpregs_word = 23;

const trap_flag: u64 = 0x100;
/// The trap flag and the resume flag: the processor's, not the program's.
const own_flags: u64 = trap_flag | 0x10000;

const sigtrap = 5;
/// A real-time signal no C library takes for itself (they have 32 to 34).
const sigtick = 50;
const trap_trace = 2; // TRAP_TRACE, a single step

const tick_ns = 10 * std.time.ns_per_ms;
/// Ticks without a system call before the note.
const ticks_note = 1000;
const probe_free_ns = 100 * std.time.ns_per_ms;
pub const preempts_max = 64;

const Mode = enum(u8) {
    off,
    /// Counting down to a preemption.
    count,
    /// Looking for a cycle.
    probe,
    /// Twice round it, for its least state and what it finds in memory.
    settle,
    /// On to that state.
    seek,
    /// Twice round it after another task ran.
    recheck,
};

/// The vector registers' place in what `fxsave` stores: x87 and SSE.
const vectors_at = 32;
const vector_words = 48;
const window_below = 128; // the red zone
const window_bytes = window_below + 4096;

/// What a thread goes on from: the instruction, the registers, the stack
/// near its top.
const State = struct {
    words: [regs_len + vector_words + window_bytes / 8]u64 = undefined,
    len: usize = 0,

    fn take(state: *State, gregs: [*]const u64) void {
        state.words[0] = gregs[reg_rip];
        @memcpy(state.words[1..][0..reg_rip], gregs[0..reg_rip]);
        state.words[1 + reg_rip] = gregs[reg_flags] & ~own_flags;
        const vectors = state.words[regs_len..][0..vector_words];
        const saved = gregs[fpregs_word];
        if (saved == 0) @memset(vectors, 0) else @memcpy(std.mem.sliceAsBytes(vectors), @as([*]const u8, @ptrFromInt(saved + vectors_at))[0 .. vector_words * 8]);
        const stack = std.mem.sliceAsBytes(state.words[regs_len + vector_words ..]);
        state.len = regs_len + vector_words + readMemory(gregs[reg_rsp] -% window_below, stack) / 8;
    }

    fn of(state: *const State) []const u64 {
        return state.words[0..state.len];
    }

    fn hash(state: *const State) u64 {
        return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(state.of()));
    }

    /// Whether the registers alone are these: the cheap question first.
    fn mayBe(state: *const State, gregs: [*]const u64) bool {
        return state.words[0] == gregs[reg_rip] and std.mem.eql(u64, state.words[1..][0..reg_rip], gregs[0..reg_rip]);
    }
};

const Step = struct {
    mode: Mode = .off,
    left: u64 = 0,
    /// Preemptions since the last system call.
    preempts: u32 = 0,
    /// The cycle it waits in: its length and its least state's instruction
    /// and hash.
    turns: u64 = 0,
    rip: u64 = 0,
    hash: u64 = 0,
    /// `calls` when it last began to go round.
    calls: u64 = 0,
    /// What the instructions of this turn found in memory, and of the turn
    /// before.
    found: u64 = 0,
    found_before: u64 = 0,
    /// The instruction about to be made.
    touches: x86mem.Access = .none,
    unknown: bool = false,

    fn beginRounds(st: *Step, s: *Sim, gregs: [*]const u64) void {
        st.left = 2 * st.turns;
        st.found = 0;
        st.unknown = false;
        st.calls = calls;
        st.next(s, gregs);
    }

    /// One instruction was made. Whether both rounds are.
    fn round(st: *Step, s: *Sim, gregs: [*]const u64) bool {
        st.left -= 1;
        if (st.left == st.turns) {
            st.found_before = st.found;
            st.found = 0;
        }
        if (st.left == 0) return true;
        st.next(s, gregs);
        return false;
    }

    /// Whether both rounds found the same.
    fn nothingNew(st: *const Step) bool {
        return !st.unknown and st.found == st.found_before;
    }

    /// The instruction about to be made: what is in its operand before.
    /// A loop that writes over what others wrote finds that only here.
    fn next(st: *Step, s: *Sim, gregs: [*]const u64) void {
        var code: [x86mem.code_max + 9]u8 = @splat(0xcc);
        // Not to be read (the vDSO, kept shut in a run): not known.
        st.touches = if (readMemory(gregs[reg_rip], code[0..x86mem.code_max]) == 0) .unknown else x86mem.access(&code, gregs[reg_rip], gregs);
        switch (st.touches) {
            .one => |*o| if (o.thread) {
                o.address +%= systhread.currentBase(s) orelse syscalls.homeBase();
            },
            else => {},
        }
        st.look();
    }

    fn look(st: *Step) void {
        switch (st.touches) {
            .none => {},
            .one => |o| st.lookAt(o.address),
            .two => |both| for (both) |o| st.lookAt(o.address),
            .unknown => st.unknown = true,
        }
    }

    fn lookAt(st: *Step, address: u64) void {
        var bytes: [x86mem.operand_max]u8 = undefined;
        const len = readMemory(address, &bytes);
        var h: std.hash.Wyhash = .init(st.found);
        h.update(bytes[0..len]);
        st.found = h.final();
    }
};

/// Reads what is there of `into.len` bytes at `address`, at most two pages'
/// worth beyond the first: how many.
fn readMemory(address: u64, into: []u8) usize {
    const Part = extern struct { base: u64, len: u64 };
    const local: Part = .{ .base = @intFromPtr(into.ptr), .len = into.len };
    var remote: [3]Part = undefined;
    var parts: usize = 0;
    var at = address;
    var left: u64 = into.len;
    while (left > 0 and parts < remote.len) : (parts += 1) {
        const len = @min(left, 4096 - (at & 4095));
        remote[parts] = .{ .base = at, .len = len };
        at +%= len;
        left -= len;
    }
    const pid = syscalls.raw6(39, 0, 0, 0, 0, 0, 0); // getpid
    const rc: i64 = @bitCast(syscalls.raw6(310, pid, @intFromPtr(&local), 1, @intFromPtr(&remote), parts, 0)); // process_vm_readv
    if (rc >= 0) return @intCast(rc);
    if (rc == -@as(i64, @backingInt(std.os.linux.E.FAULT))) return 0;
    // Not allowed here (a sandbox): the first page's part, read directly.
    const len: usize = @intCast(remote[0].len);
    @memcpy(into[0..len], @as([*]const u8, @ptrFromInt(address))[0..len]);
    return len;
}

/// By task.
threadlocal var steps: [256]Step = @splat(.{});

/// The one search for a cycle that goes on (Brent's).
const Probe = struct {
    task: Sim.TaskId = 0,
    calls: u64 = 0,
    steps: u64 = 0,
    power: u64 = 1,
    turns: u64 = 0,
    /// Processor time when it began.
    began_ns: u64 = 0,
    /// The state it looks for; then the least of the cycle.
    mark: State = .{},
};
threadlocal var probe: Probe = .{};
/// The state the running task is in.
threadlocal var here: State = .{};

/// System calls answered on this thread, and what it was at the last tick.
threadlocal var calls: u64 = 0;
threadlocal var calls_seen: u64 = 0;
threadlocal var ticks_quiet: u32 = 0;
/// Ticks to let pass before the next probe, doubled by each that fails;
/// once probes took `probe_free_ns`, ten times what the last one took.
threadlocal var rest: u32 = 0;
threadlocal var rest_next: u32 = 1;
/// Processor time spent on probes since the last system call.
threadlocal var probed_ns: u64 = 0;
threadlocal var timer_id: ?i32 = null;

var installed: std.atomic.Value(u8) = .init(0); // 0 no, 1 being done, 2 yes, 3 cannot
/// The program's actions for the two signals, by `theirs`.
var previous: [2]syscalls.KernelSigaction = undefined;

fn theirs(sig: u64) ?*syscalls.KernelSigaction {
    return switch (sig) {
        sigtrap => &previous[0],
        sigtick => &previous[1],
        else => null,
    };
}
var noted: std.atomic.Value(bool) = .init(false);

fn install() bool {
    while (true) switch (installed.load(.acquire)) {
        2 => return true,
        3 => return false,
        1 => std.atomic.spinLoopHint(),
        else => if (installed.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const ok = installHandlers();
            installed.store(if (ok) 2 else 3, .release);
            return ok;
        },
    };
}

fn installHandlers() bool {
    const flags = 4 | 0x04000000 | 0x40000000; // SA_SIGINFO | SA_RESTORER | SA_NODEFER
    const trap: syscalls.KernelSigaction = .{ .handler = syscalls.handlerAddress(&onTrap), .flags = flags, .restorer = @intFromPtr(&syscalls.restorer), .mask = 0 };
    if (failed(syscalls.raw6(13, sigtrap, @intFromPtr(&trap), @intFromPtr(&previous[0]), 8, 0, 0))) return false;
    const tick: syscalls.KernelSigaction = .{ .handler = syscalls.handlerAddress(&onTick), .flags = flags | 0x10000000, .restorer = @intFromPtr(&syscalls.restorer), .mask = 0 }; // SA_RESTART
    return !failed(syscalls.raw6(13, sigtick, @intFromPtr(&tick), @intFromPtr(&previous[1]), 8, 0, 0));
}

fn failed(rc: u64) bool {
    return @as(i64, @bitCast(rc)) < 0;
}

/// The program's `rt_sigaction` of one of the two signals: its action is
/// kept and told, and ours stays with the kernel. Null: not ours to answer.
pub fn sigaction(sig: u64, new: u64, old: u64) ?u64 {
    if (installed.load(.acquire) != 2) return null;
    const kept = theirs(@as(u32, @truncate(sig))) orelse return null;
    const was = kept.*;
    if (new != 0) kept.* = @as(*align(1) const syscalls.KernelSigaction, @ptrFromInt(new)).*;
    if (old != 0) @as(*align(1) syscalls.KernelSigaction, @ptrFromInt(old)).* = was;
    return 0;
}

/// The run's first thread is made (inside the `clone`, untrapped).
pub fn begin() void {
    if (timer_id != null or !install()) return;
    const Sigevent = extern struct { value: u64 = 0, signo: i32, notify: i32, tid: i32, pad: [44]u8 = @splat(0) };
    comptime std.debug.assert(@sizeOf(Sigevent) == 64);
    const tid: i32 = @intCast(syscalls.raw6(186, 0, 0, 0, 0, 0, 0)); // gettid
    const event: Sigevent = .{ .signo = sigtick, .notify = 4, .tid = tid }; // SIGEV_THREAD_ID
    var id: i32 = 0;
    if (failed(syscalls.raw6(222, 3, @intFromPtr(&event), @intFromPtr(&id), 0, 0, 0))) return; // timer_create, CLOCK_THREAD_CPUTIME_ID
    const every: [4]u64 = .{ 0, tick_ns, 0, tick_ns };
    _ = syscalls.raw6(223, @intCast(id), 0, @intFromPtr(&every), 0, 0, 0); // timer_settime
    timer_id = id;
}

/// A run begins or ends (untrapped): nothing is stepped.
pub fn reset() void {
    if (timer_id) |id| _ = syscalls.raw6(226, @intCast(id), 0, 0, 0, 0, 0); // timer_delete
    timer_id = null;
    steps = @splat(.{});
    somethingCame();
}

fn somethingCame() void {
    ticks_quiet = 0;
    rest = 0;
    rest_next = 1;
    probed_ns = 0;
}

/// The running fiber is about to be left (untrapped): the trap flag is the
/// processor's, and stays behind.
pub inline fn leaving(task: Sim.TaskId) void {
    if (!syscalls.supported) return;
    const st = stepOf(task) orelse return;
    if (st.mode == .off) return;
    st.mode = .off;
    asm volatile (
        \\ leaq -128(%%rsp), %%rsp
        \\ pushfq
        \\ andq $-257, (%%rsp)
        \\ popfq
        \\ leaq 128(%%rsp), %%rsp
        ::: .{ .cc = true, .memory = true });
}

/// A call or a clock read was answered: what went before it is no cycle.
pub fn called() void {
    calls +%= 1;
}

fn stepOf(task: Sim.TaskId) ?*Step {
    return if (task < steps.len) &steps[task] else null;
}

/// A thread is about to go on after a system call, or to begin: whether,
/// and where, it is stopped. `gregs`: what it goes on with.
pub fn goesOn(s: *Sim, gregs: [*]u64) void {
    const st = stepOf(s.current) orelse return;
    st.* = .{};
    draw(s, st, gregs);
}

fn draw(s: *Sim, st: *Step, gregs: [*]u64) void {
    gregs[reg_flags] &= ~trap_flag;
    st.mode = .off;
    if (s.config.thread_preempt_ppm == 0 or systhread.currentTid(s) == null) return;
    if (st.preempts == preempts_max or !s.othersRunnable() or !install()) return;
    st.left = s.drawThreadPreempt() orelse return;
    st.mode = .count;
    gregs[reg_flags] |= trap_flag;
}

fn onTick(_: i32, _: ?*anyopaque, context: ?*anyopaque) callconv(.c) void {
    // Inside the simulator, or outside a run: nothing is looked at.
    if (!syscalls.inProgram()) return;
    const selector = syscalls.untrap();
    defer syscalls.selectorRestore(selector);
    const s = Sim.activeOrNull() orelse return;
    if (timer_id == null) return;
    if (calls != calls_seen) {
        calls_seen = calls;
        return somethingCame();
    }
    const st = stepOf(s.current) orelse return;
    const gregs = gregsOf(context);
    if (st.mode != .off) {
        // The last tick came in the last instructions of a handler of ours,
        // whose return took the trap flag away again. Only a search is
        // begun by a tick, and the run does not depend on one: the next
        // tick begins another.
        if (st.mode == .probe and gregs[reg_flags] & trap_flag == 0) st.mode = .off;
        return;
    }
    // On its way into the thread, on the fiber's own stack still.
    if (systhread.currentTid(s) != null and s.onFiberStack(gregs[reg_rsp])) return;
    ticks_quiet += 1;
    if (ticks_quiet == ticks_note and s.config.report and !noted.swap(true, .monotonic))
        std.debug.print("tardis: a thread has run for 10 s of processor time without a system call (it is at 0x{x}, seed=0x{x}); other threads run only at one, unless it repeats the same state (docs/threads.md)\n", .{ gregs[reg_rip], s.seed });
    if (rest > 0) {
        rest -= 1;
        return;
    }
    rest = rest_next;
    rest_next = @min(rest_next * 2, 64);
    probe.began_ns = processorTime();
    probe.task = s.current;
    probe.calls = calls;
    probe.steps = 0;
    probe.power = 1;
    probe.turns = 0;
    probe.mark.take(gregs);
    st.mode = .probe;
    gregs[reg_flags] |= trap_flag;
}

fn processorTime() u64 {
    var ts: [2]u64 = @splat(0);
    _ = syscalls.raw6(228, 3, @intFromPtr(&ts), 0, 0, 0, 0); // clock_gettime, CLOCK_THREAD_CPUTIME_ID
    return ts[0] * std.time.ns_per_s + ts[1];
}

/// A probe found nothing. It must not cost the program much: what goes on
/// for long without a call is most often a computation.
fn probeEnds(st: *Step, gregs: [*]u64) void {
    const took = processorTime() -| probe.began_ns;
    probed_ns += took;
    if (probed_ns > probe_free_ns) rest = @max(rest, @as(u32, @intCast(@min(10 * took / tick_ns, 10_000))));
    stop(st, gregs);
}

fn gregsOf(context: ?*anyopaque) [*]u64 {
    return @ptrFromInt(@intFromPtr(context.?) + gregs_offset);
}

fn onTrap(sig: i32, info: ?*anyopaque, context: ?*anyopaque) callconv(.c) void {
    const gregs = gregsOf(context);
    const code = @as(*const [3]i32, @ptrCast(@alignCast(info.?)))[2];
    if (code != trap_trace) return pass(sig, info, context);
    const in_program = syscalls.inProgram();
    const selector = syscalls.untrap();
    defer syscalls.selectorRestore(selector);
    const s = Sim.activeOrNull() orelse return stop(null, gregs);
    const st = stepOf(s.current) orelse return stop(null, gregs);
    // The program may have loaded flags of its own.
    gregs[reg_flags] |= trap_flag;
    switch (st.mode) {
        // Left meanwhile, or flags saved while it was stepped came back.
        .off => stop(null, gregs),
        .count => {
            st.left -|= 1;
            // Inside the harness's own code, which may hold a lock of the
            // process: later.
            if (st.left > 0 or !in_program) return;
            stop(st, gregs);
            st.preempts += 1;
            systhread.interrupted(s, gregs);
            s.preemptThread();
            syssignal.returns(s, gregs, null);
            draw(s, st, gregs);
        },
        .probe => {
            if (probe.task != s.current or probe.calls != calls) return stop(st, gregs);
            probe.steps += 1;
            probe.turns += 1;
            if (in_program and probe.mark.mayBe(gregs)) {
                here.take(gregs);
                if (std.mem.eql(u64, here.of(), probe.mark.of())) {
                    st.turns = probe.turns;
                    st.mode = .settle;
                    return st.beginRounds(s, gregs);
                }
            }
            if (probe.steps >= @as(u64, 2048) << @intCast(@min(5, std.math.log2_int(u32, rest_next)))) return probeEnds(st, gregs);
            if (probe.turns == probe.power) {
                probe.power *= 2;
                probe.turns = 0;
                probe.mark.take(gregs);
            }
        },
        .settle => {
            if (probe.task != s.current or probe.calls != calls) return stop(st, gregs);
            if (gregs[reg_rip] <= probe.mark.words[0]) {
                here.take(gregs);
                if (std.mem.order(u64, here.of(), probe.mark.of()) == .lt) std.mem.swap(State, &here, &probe.mark);
            }
            if (!st.round(s, gregs)) return;
            if (!st.nothingNew()) return probeEnds(st, gregs);
            st.rip = probe.mark.words[0];
            st.hash = probe.mark.hash();
            st.mode = .seek;
            st.left = st.turns + 1;
            if (isAt(gregs, st)) wait(s, st, gregs, true);
        },
        .seek => {
            if (probe.task != s.current or probe.calls != calls) return stop(st, gregs);
            if (isAt(gregs, st)) return wait(s, st, gregs, true);
            st.left -= 1;
            if (st.left == 0) probeEnds(st, gregs);
        },
        .recheck => {
            const done = st.calls != calls or st.round(s, gregs);
            if (!done and !st.unknown) return;
            if (st.calls == calls and st.nothingNew() and isAt(gregs, st)) return wait(s, st, gregs, false);
            stop(st, gregs);
            draw(s, st, gregs);
        },
    }
}

/// Waits in the cycle until another task has run, then has it go round
/// again. `came`: it did something before it came to wait here, so other
/// loops that wait look again.
fn wait(s: *Sim, st: *Step, gregs: [*]u64, came: bool) void {
    systhread.interrupted(s, gregs);
    s.blockSpin(came);
    somethingCame();
    // Woken by a signal: its handler, then the loop as if new.
    if (syssignal.interrupts(s)) {
        stop(st, gregs);
        return syssignal.returns(s, gregs, null);
    }
    st.mode = .recheck;
    st.beginRounds(s, gregs);
    gregs[reg_flags] |= trap_flag;
}

fn stop(st: ?*Step, gregs: [*]u64) void {
    if (st) |x| x.mode = .off;
    gregs[reg_flags] &= ~trap_flag;
}

/// Not a step of ours: the handler before this one, or the default action.
fn pass(sig: i32, info: ?*anyopaque, context: ?*anyopaque) void {
    const action = previous[0];
    if (action.handler > 1) {
        const f: *const fn (i32, ?*anyopaque, ?*anyopaque) callconv(.c) void = @ptrFromInt(action.handler);
        return f(sig, info, context);
    }
    if (action.handler == 1) return;
    const selector = syscalls.untrap();
    defer syscalls.selectorRestore(selector);
    const default: syscalls.KernelSigaction = .{ .handler = 0, .flags = 0x04000000, .restorer = @intFromPtr(&syscalls.restorer), .mask = 0 };
    _ = syscalls.raw6(13, sigtrap, @intFromPtr(&default), 0, 8, 0, 0);
    const pid = syscalls.raw6(39, 0, 0, 0, 0, 0, 0);
    const tid = syscalls.raw6(186, 0, 0, 0, 0, 0, 0);
    _ = syscalls.raw6(234, pid, tid, sigtrap, 0, 0, 0);
}

fn isAt(gregs: [*]const u64, st: *const Step) bool {
    if (gregs[reg_rip] != st.rip) return false;
    here.take(gregs);
    return here.hash() == st.hash;
}

test "threads: a search whose trap flag was lost does not keep a loop from waiting" {
    const tardis = @import("../root.zig");
    if (!tardis.syscallModeAvailable()) return error.SkipZigTest;
    const Flag = std.atomic.Value(u32);
    const S = struct {
        /// The simulator's: a simulated thread has a copy of its own.
        var home: *[256]Step = undefined;
        var sim: *Sim = undefined;
        fn spins(flag: *Flag) void {
            // As a tick in the end of a handler leaves it.
            home[sim.current].mode = .probe;
            while (flag.load(.acquire) == 0) std.atomic.spinLoopHint();
        }
        fn sets(flag: *Flag) void {
            const ts: std.os.linux.timespec = .{ .sec = 1, .nsec = 0 };
            _ = std.os.linux.nanosleep(&ts, null);
            flag.store(1, .release);
        }
        fn run(env: *tardis.Env) !void {
            home = &steps;
            sim = env.sim;
            var flag: Flag = .init(0);
            const a = try std.Thread.spawn(.{}, spins, .{&flag});
            const b = try std.Thread.spawn(.{}, sets, .{&flag});
            a.join();
            b.join();
        }
    };
    try tardis.check(std.testing.allocator, S.run, .{ .iterations = 5, .mode = .syscalls });
}
