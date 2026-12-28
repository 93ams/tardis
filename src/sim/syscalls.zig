//! Stray system calls (plan §9 M6): code under test that asks the real
//! kernel for something (the time, random bytes, a file, a socket) has
//! left the simulation, and its run no longer depends on the seed alone.
//!
//! Linux on x86_64 only, through syscall user dispatch (Linux 5.11): while
//! a run is on, every system call the thread makes raises SIGSYS instead of
//! entering the kernel. The handler notes the call if it is not one the
//! simulator and the test harness make themselves (memory, writes to the
//! terminal, futexes, signals, exiting), then makes the call for the
//! thread, so the program goes on as it would have. Four calls it does not
//! make: one that starts a thread or a process (clone, clone3, fork,
//! vfork) is refused with EAGAIN, because the child would begin inside
//! the handler. `end` says which call was the first stray one and how
//! many were refused.
//!
//! The handler returns through its own two-instruction restorer, which the
//! kernel is told to let through, so the thread is back to "blocked" before
//! it runs another instruction of the program.
//!
//! In system-call mode (`Options.mode = .syscalls`, plan §9.2) the handler
//! first offers a call that is not the harness's own to an emulator
//! (`sysemu.zig`), which answers it from the simulator; only what the
//! emulator declines is stray. The emulator may switch fibers, so SIGSYS is
//! not blocked inside its handler (`SA_NODEFER`), and the selector byte
//! belongs to the fiber: `Sim.switchToTask` saves and restores it.
//!
//! What it does not see: calls the kernel answers in user space through the
//! vDSO (`clock_gettime`, `gettimeofday`, `getcpu`) are not system calls
//! (in system-call mode `vdso.zig` makes them fault and answers them,
//! through `answerFromVdso`), and `rdtsc` is an instruction (`tsc.zig`
//! answers that one). Other threads are not trapped.
//!
//! Elsewhere `supported` is false and nothing is trapped.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64;

const linux = std.os.linux;
const Sim = @import("Sim.zig");
const sysstep = @import("sysstep.zig");
const syssignal = @import("syssignal.zig");

const allow: u8 = 0;
const block: u8 = 1;

threadlocal var selector: u8 = allow;
threadlocal var armed = false;
/// The process that armed. A fork of it is another, and has no trap.
threadlocal var armed_in: i32 = 0;
threadlocal var stray_count: u32 = 0;
threadlocal var stray_first: u64 = 0;
/// The first stray call's first three arguments, when they are known:
/// what tells one `socket` or `ioctl` from another in a report.
threadlocal var stray_args: ?[3]u64 = null;
/// The path the first stray call named, if it names one: what a report
/// needs to say which file a library went looking for.
threadlocal var stray_path: [96]u8 = undefined;
threadlocal var stray_path_len: usize = 0;
/// Where the first stray call was made from: the return addresses of the
/// stack it was made on, the innermost first, unwound from the signal
/// frame. Empty when it did not come by the trap, or when the stack could
/// not be unwound.
threadlocal var stray_trace: [trace_max]usize = undefined;
threadlocal var stray_trace_len: usize = 0;
/// The stack went on past `trace_max` frames, or might have.
threadlocal var stray_trace_cut = false;
const trace_max = 16;

/// The argument of a call that is a path, for the calls that take one.
fn pathArgument(number: u64, a0: u64, a1: u64) u64 {
    return switch (number) {
        2, 4, 6, 21, 59, 76, 80, 82, 83, 84, 85, 87, 89, 90, 92, 94 => a0, // open, stat, lstat, access, execve, truncate, chdir, rename, mkdir, rmdir, creat, unlink, readlink, chmod, chown, lchown
        257, 258, 262, 263, 267, 269, 260, 268, 332, 439, 452 => a1, // openat, mkdirat, newfstatat, unlinkat, readlinkat, faccessat, fchownat, fchmodat, statx, faccessat2, fchmodat2
        else => 0,
    };
}

/// Keeps the first stray call's path. The pointer is the program's: the
/// kernel would have read it, and answered a bad one with `EFAULT`, where
/// this faults. System-call mode reads the same pointers for the calls
/// it emulates.
fn notePath(number: u64, a0: u64, a1: u64) void {
    stray_path_len = 0;
    const ptr = pathArgument(number, a0, a1);
    if (ptr == 0) return;
    const bytes: [*]const u8 = @ptrFromInt(ptr);
    while (stray_path_len < stray_path.len and bytes[stray_path_len] != 0) : (stray_path_len += 1) {
        const c = bytes[stray_path_len];
        stray_path[stray_path_len] = if (c >= 0x20 and c < 0x7f) c else '?';
    }
}
/// Stray calls that were refused, not made (`startsThreadOrProcess`).
threadlocal var stray_refused: u32 = 0;
/// True between `begin` and `end`.
threadlocal var active = false;
threadlocal var emulator: ?Emulator = null;
/// The registers of the call being emulated (`frame`).
threadlocal var frame_regs: ?[*]u64 = null;
/// Threads made by `clone` exist (`systhread.zig`): some of the harness's
/// own calls are then offered to the emulator first.
threadlocal var thread_calls = false;
/// A run has started a process of its own (`Sim.spawnProcess`): `getpid`
/// goes to the emulator first.
threadlocal var process_calls = false;
/// This thread's `fs` base. 0 until `arm`, and where the processor has no
/// FSGSBASE.
threadlocal var fs_home: usize = 0;

/// Answers a system call from the simulation: the value for `rax`, or
/// null for a call it does not emulate, or `refused` for one it does not
/// emulate and that must not reach the kernel even where a run's own call
/// of that kind would (a write to a standard descriptor the program has
/// put another in place of).
pub const Emulator = *const fn (number: u64, args: *const [6]u64) ?u64;

/// System-call mode: asked about a call the emulator left unanswered,
/// before it counts as a stray (`Calls.strayReturns`, revision 183).
/// Never asked about the harness's own calls.
pub threadlocal var stray_answerer: ?Emulator = null;

/// Not a value any system call returns (below the errors' -4095).
pub const refused: u64 = 0x8000_0000_0000_0000;
var handler_installed: std.atomic.Value(bool) = .init(false);

/// The calls a run makes without leaving the simulation, by x86_64 number.
fn expected(number: u64, arg0: u64, arg1: u64) bool {
    return switch (number) {
        // Memory: allocators, fiber stacks, guard pages.
        9, 10, 11, 12, 25, 28 => true, // mmap, mprotect, munmap, brk, mremap, madvise
        // Reports and test output, to the terminal only.
        1, 20 => arg0 == 1 or arg0 == 2, // write, writev
        // What libc asks about the terminal before its first output
        // (glibc `fstat(1)`, musl `ioctl(1, TIOCGWINSZ)`): it reads, and
        // only about the standard descriptors.
        5, 16 => arg0 <= 2, // fstat, ioctl
        262 => arg0 <= 2, // newfstatat with AT_EMPTY_PATH on one of them
        // Locks inside the harness.
        202 => true, // futex
        // Signals, and the ways out of the process.
        13, 14, 15, 131 => true, // rt_sigaction, rt_sigprocmask, rt_sigreturn, sigaltstack
        60, 231, 186, 39 => true, // exit, exit_group, gettid, getpid
        // A signal to the calling thread (this runs on it): how `raise`
        // and `abort` signal themselves (std's and musl's `tkill`,
        // glibc's `tgkill`). Aimed anywhere else (another process, a
        // process group, every process with -1, another thread of the
        // harness) it is a stray. A signal `kill` sends to this process
        // may be delivered on any of its threads, a worker's running
        // another run among them: only signal 0, which delivers nothing,
        // is let through. The kernel reads each number as an `int`.
        62 => sameId(arg0, raw6(39, 0, 0, 0, 0, 0, 0)) and sameId(arg1, 0), // kill, getpid
        200 => sameId(arg0, raw6(186, 0, 0, 0, 0, 0, 0)), // tkill, gettid
        234 => sameId(arg0, raw6(39, 0, 0, 0, 0, 0, 0)) and sameId(arg1, raw6(186, 0, 0, 0, 0, 0, 0)), // tgkill
        157 => true, // prctl (turning the trap off)
        else => false,
    };
}

/// A process or thread number as the kernel reads it, an `int`, against
/// one the kernel gave.
fn sameId(arg: u64, id: u64) bool {
    return @as(u32, @truncate(arg)) == @as(u32, @truncate(id));
}

/// kill, tkill, tgkill.
fn sendsSignal(number: u64) bool {
    return number == 62 or number == 200 or number == 234;
}

/// clone, fork, vfork, clone3: calls the trap refuses instead of making.
pub fn startsThreadOrProcess(number: u64) bool {
    return switch (number) {
        56, 57, 58, 435 => true,
        else => false,
    };
}

/// The kernel's own answer. The numbers are those of x86_64: on another
/// processor nothing is called, and there is no such call (`ENOSYS`).
pub fn raw6(number: u64, a: u64, b: u64, c: u64, d: u64, e: u64, f: u64) u64 {
    if (comptime builtin.cpu.arch != .x86_64) return @bitCast(@as(i64, -38));
    return asm volatile ("syscall"
        : [ret] "={rax}" (-> u64),
        : [number] "{rax}" (number),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
          [c] "{rdx}" (c),
          [d] "{r10}" (d),
          [e] "{r8}" (e),
          [f] "{r9}" (f),
        : .{ .rcx = true, .r11 = true, .memory = true });
}

/// `rt_sigreturn`, from an address the kernel lets through.
pub fn restorer() callconv(.naked) noreturn {
    asm volatile (
        \\movl $15, %%eax
        \\syscall
    );
}
/// Its seven bytes and one more: the kernel compares the address after
/// the `syscall` instruction, which is the restorer's end.
const restorer_bytes = 8;

/// The general registers in the signal frame (x86_64 `ucontext_t`:
/// `uc_flags`, `uc_link`, `uc_stack`, then `gregs`).
const gregs_offset = 8 + 8 + 24;
const Reg = enum(usize) { r8 = 0, r9 = 1, r10 = 2, rdi = 8, rsi = 9, rdx = 12, rax = 13 };

/// The harness's own calls that system-call mode offers to the emulator
/// first. A futex is the code under test's lock, and a real wait would
/// stop every fiber (`sysemu.futex`). A signal mask is a task's, and one
/// given to the kernel could block the trap itself; its handlers and what
/// it sends are the simulation's too (`syssignal.zig`). With threads
/// (`systhread.zig`): a thread's exit, its number and the unmapping of its
/// own stack.
fn emulatorFirst(number: u64) bool {
    return switch (number) {
        202, 13, 14, 62, 131, 200, 234 => true,
        // On a standard descriptor: the program may have closed it or put
        // another in its place (`sysemu.zig`, numbers). The emulator
        // leaves it alone otherwise, and it is the test's own output.
        1, 20, 5, 16, 262 => true,
        60, 186 => thread_calls or process_calls,
        11 => thread_calls,
        39, 231 => process_calls,
        else => false,
    };
}

fn onSigsys(_: i32, _: ?*anyopaque, context: ?*anyopaque) callconv(.c) void {
    selector = allow;
    sysstep.called();
    const gregs: [*]u64 = @ptrFromInt(@intFromPtr(context.?) + gregs_offset);
    const number = gregs[@backingInt(Reg.rax)];
    const a = gregs[@backingInt(Reg.rdi)];
    if (number == 15 and emulator != null) if (Sim.activeOrNull()) |s| if (syssignal.sigreturn(s, gregs)) {
        if (thread_calls) sysstep.goesOn(s, gregs);
        @atomicStore(u8, &selector, block, .seq_cst);
        return;
    };
    // A file mapping is not the allocator's `mmap`: with the emulator on,
    // every descriptor number a run has is the simulation's (`sysemu.zig`,
    // numbers), and the kernel has no such file.
    const maps_simulated = number == 9 and emulator != null and gregs[@backingInt(Reg.r10)] & 0x20 == 0; // MAP_ANONYMOUS
    const first = emulator != null and emulatorFirst(number);
    stray: {
        if (!(maps_simulated or first or !expected(number, a, gregs[@backingInt(Reg.rsi)]))) break :stray;
        if (emulator) |emulate| {
            frame_regs = gregs;
            const args: [6]u64 = .{
                a,
                gregs[@backingInt(Reg.rsi)],
                gregs[@backingInt(Reg.rdx)],
                gregs[@backingInt(Reg.r10)],
                gregs[@backingInt(Reg.r8)],
                gregs[@backingInt(Reg.r9)],
            };
            // May switch fibers and come back much later, on this stack.
            const by_line = if (Sim.activeOrNull()) |s| s.noteCallContext(context) else false;
            const answer = emulate(number, &args);
            if (by_line) _ = Sim.activeOrNull().?.noteCallContext(null);
            if (answer) |value| if (value != refused) {
                gregs[@backingInt(Reg.rax)] = value;
                if (Sim.activeOrNull()) |s| {
                    syssignal.returns(s, gregs, .{ .number = number, .a = &args });
                    if (thread_calls) sysstep.goesOn(s, gregs);
                }
                @atomicStore(u8, &selector, block, .seq_cst);
                return;
            };
            // One of the harness's own, which the emulator left alone (a
            // futex operation it does not know is a stray).
            if (answer == null and first and number != 202 and !maps_simulated and expected(number, a, gregs[@backingInt(Reg.rsi)])) break :stray;
            // A call nothing answers, which a rule of the test's does.
            if (answer == null) if (stray_answerer) |ask| if (ask(number, &args)) |value| {
                gregs[@backingInt(Reg.rax)] = value;
                @atomicStore(u8, &selector, block, .seq_cst);
                return;
            };
        }
        if (stray_count == 0) {
            stray_first = number;
            stray_args = .{ a, gregs[@backingInt(Reg.rsi)], gregs[@backingInt(Reg.rdx)] };
            notePath(number, a, gregs[@backingInt(Reg.rsi)]);
            noteCaller(context.?);
        }
        stray_count +|= 1;
        // With the emulator on, the code under test believes it has no
        // other world: a call it was not answered must not reach the real
        // one (a rename or a truncation of a host file). It fails as an
        // unimplemented call, and the run fails with `StraySyscall`.
        if (emulator != null) {
            gregs[@backingInt(Reg.rax)] = @bitCast(@as(i64, -@as(i64, @backingInt(linux.E.NOSYS))));
            @atomicStore(u8, &selector, block, .seq_cst);
            return;
        }
        // A new thread or process would begin its life inside this
        // handler, and nothing it did would be seen. The call is not made:
        // the caller is told to try again later, and the run fails.
        if (startsThreadOrProcess(number)) {
            stray_refused +|= 1;
            gregs[@backingInt(Reg.rax)] = @bitCast(@as(i64, -@as(i64, @backingInt(linux.E.AGAIN))));
            @atomicStore(u8, &selector, block, .seq_cst);
            return;
        }
        // A signal aimed past the calling thread (`expected` lets the
        // rest through) could stop or kill the test process, another of
        // the user's processes, or all of them: not sent, and the run
        // fails.
        if (sendsSignal(number)) {
            stray_refused +|= 1;
            gregs[@backingInt(Reg.rax)] = @bitCast(@as(i64, -@as(i64, @backingInt(linux.E.PERM))));
            @atomicStore(u8, &selector, block, .seq_cst);
            return;
        }
    }
    // Make the call for the thread: it sees what it would have seen. (The
    // calls refused above never get here.)
    gregs[@backingInt(Reg.rax)] = raw6(
        number,
        a,
        gregs[@backingInt(Reg.rsi)],
        gregs[@backingInt(Reg.rdx)],
        gregs[@backingInt(Reg.r10)],
        gregs[@backingInt(Reg.r8)],
        gregs[@backingInt(Reg.r9)],
    );
    selector = block;
}

/// Keeps where the first stray call came from, unwinding the stack from
/// the signal frame with the unwind tables in memory (`.eh_frame_hdr`):
/// for the first stray call of a run only. The names are looked up later,
/// when the report is printed.
fn noteCaller(context: *anyopaque) void {
    stray_trace_len = 0;
    stray_trace_cut = false;
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing) return;
    // The stray call may have been made by `std.debug` itself, with its
    // lock held: a panic's trace reads the program's file to find names,
    // and those reads are strays. Unwinding takes the same lock, and on
    // this thread it would wait forever. Then there is no stack.
    if (@hasField(std.debug.SelfInfo, "rwlock")) {
        const info = std.debug.getSelfDebugInfo() catch return;
        const io = std.Options.debug_io;
        if (!info.rwlock.tryLock(io)) return;
        info.rwlock.unlock(io);
    }
    const native = std.debug.cpu_context.fromPosixSignalContext(context) orelse return;
    const trace = std.debug.captureCurrentStackTrace(.{ .context = &native }, &stray_trace);
    stray_trace_len = trace.return_addresses.len;
    stray_trace_cut = trace.skipped != .none;
}

/// The stack of the code that called, from the innermost: of the system
/// call whose frame `context` is, or, with null, of this function's caller.
pub fn callerStack(context: ?*anyopaque, buf: []usize) []const usize {
    if (supported) if (context) |c| {
        const native = std.debug.cpu_context.fromPosixSignalContext(c) orelse return &.{};
        return std.debug.captureCurrentStackTrace(.{ .context = &native }, buf).return_addresses;
    };
    return std.debug.captureCurrentStackTrace(.{}, buf).return_addresses;
}

/// Whether the `room` bytes below `here` can be read: they are part of the
/// stack of a thread the program made, whose size nobody told. A stack's
/// guard page cannot. In a handler, with the calls let through
/// (`untrap`).
pub fn roomBelow(here: usize, room: usize) bool {
    if (!supported) return true;
    var at = here;
    while (here - at < room) {
        at -|= std.heap.page_size_min;
        // It reads the set, then refuses what it is told to do with it.
        const rc = linux.syscall4(.rt_sigprocmask, std.math.maxInt(u32), at & ~@as(usize, 7), 0, linux.NSIG / 8);
        if (linux.errno(rc) != .INVAL) return false;
    }
    return true;
}

threadlocal var unwinder_warm = false;

/// Unwinds once, outside any run, so that what the unwinder sets up the
/// first time (the list of the program's modules, read with
/// `dl_iterate_phdr`, which reads the vDSO's headers; its cache) is there
/// before a run traps the vDSO and the system calls. Called before a run
/// that traps. The names come too (`warmSymbols`).
pub fn warmUnwinder() void {
    if (!supported or unwinder_warm) return;
    unwinder_warm = true;
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing) return;
    var buf: [2]usize = undefined;
    _ = std.debug.captureCurrentStackTrace(.{}, &buf);
    warmSymbols();
}

var symbols_warm: std.atomic.Value(bool) = .init(false);

/// Loads the debug information of the program and of each library it
/// loaded (std reads the file, keeps it mapped, and indexes its DWARF), so
/// that a stack printed inside a run, a panic's or a test's, has names and
/// lines, and so does the report of a stray call after the run. Inside a
/// run std cannot load it in system-call mode: the program's file is
/// opened by the path it was started with, which the simulated file
/// system does not have (or, linked with libc, found first by `readlink`
/// of `/proc/self/exe`, a stray call). std keeps that failure for the
/// rest of the process, so the stacks printed after it, outside a run as
/// well, were `???`. Once per process, before its first run that traps;
/// the flag is set when it is done, so a second thread starting a run
/// meanwhile loads too (std's lock makes that wait, and finds it done).
fn warmSymbols() void {
    if (!@hasDecl(std.debug.SelfInfo, "getSymbols")) return;
    if (symbols_warm.load(.acquire)) return;
    defer symbols_warm.store(true, .release);
    const info = std.debug.getSelfDebugInfo() catch return;
    var modules: Modules = .{};
    std.posix.dl_iterate_phdr(&modules, error{Full}, Modules.callback) catch {};
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    for (modules.code[0..modules.len]) |address| {
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        info.getSymbols(std.Options.debug_io, arena.allocator(), arena.allocator(), address, false, &symbols) catch {};
    }
}

/// An address in the code of each module with a file (the program and its
/// libraries; not the vDSO, which has none).
const Modules = struct {
    code: [64]usize = undefined,
    len: usize = 0,

    fn callback(info: *std.posix.dl_phdr_info, size: usize, m: *Modules) error{Full}!void {
        _ = size;
        if (m.len == m.code.len) return error.Full;
        const vdso: usize = if (builtin.link_libc) std.c.getauxval(std.elf.AT.SYSINFO_EHDR) else linux.getauxval(std.elf.AT.SYSINFO_EHDR);
        if (info.addr == vdso) return;
        for (info.phdr[0..info.phnum]) |phdr| {
            if (phdr.type != .LOAD or !phdr.flags.X or phdr.memsz == 0) continue;
            m.code[m.len] = info.addr + phdr.vaddr;
            m.len += 1;
            return;
        }
    }
};

/// Where the last run's first stray call was made from, as `end` gave it
/// (for a test of the report).
pub fn lastStrayTrace() []const usize {
    return stray_trace[0..stray_trace_len];
}

/// A system call the harness makes for itself from wherever it is, the
/// code under test's fiber included: let through the trap.
pub fn rawUntrapped(number: u64, a: u64, b: u64, c: u64, d: u64, e: u64, f: u64) u64 {
    if (!supported) unreachable;
    const saved = selector;
    @atomicStore(u8, &selector, allow, .seq_cst);
    defer @atomicStore(u8, &selector, saved, .seq_cst);
    return raw6(number, a, b, c, d, e, f);
}

/// `inner`, with each of its calls made untrapped (revision 169): the
/// simulator's allocator, the one beneath `env.allocator` and the models.
/// The code under test reaches it on its fiber, trapped, and an allocator
/// shared by the process takes locks shared by the process (the testing
/// allocator records a stack trace at each allocation and free, under
/// `std.debug`'s lock on the program's debug information). In system-call
/// mode a trapped futex call on such a lock is emulated in this worker's
/// simulation. A real waiter on another worker was never woken by the
/// emulated wake (it hung: gdb found a worker waiting on that lock, held
/// by no thread); a run that waited there parked in the middle of an
/// allocation, which a dropped task never finished (the testing allocator
/// then found its metadata half written); and the emulated waits made a
/// run differ from its repeat (`NonDeterministic`). Untrapped, they are
/// the kernel's futexes, between real threads. An allocator call makes no
/// emulated call and so never switches fibers: the selector is the fiber's
/// again before another task runs. `inner` must outlive it.
///
/// It is also the simulator's own work (`Sim.ownWork`), in a program built
/// for the race detector on every system: the allocator's lock, taken for
/// something the simulator keeps, would order the tasks in whose calls it
/// did so, and hide their races.
///
/// Locks the code under test itself shares across workers (an allocator
/// it uses directly, such as `std.testing.allocator`, or a C library's)
/// are the code's: their futex calls are emulated, and with several
/// workers they can hang the same way (revision 165's limit).
pub fn untrappedAllocator(inner: *const std.mem.Allocator) std.mem.Allocator {
    if (!supported and !@hasDecl(@import("root"), "tardis_std_instrumented")) return inner.*;
    return .{ .ptr = @constCast(inner), .vtable = &untrapped_vtable };
}

const untrapped_vtable: std.mem.Allocator.VTable = .{
    .alloc = Untrapped.alloc,
    .resize = Untrapped.resize,
    .remap = Untrapped.remap,
    .free = Untrapped.free,
};

const Untrapped = struct {
    const Alignment = std.mem.Alignment;

    fn of(ctx: *anyopaque) *const std.mem.Allocator {
        return @ptrCast(@alignCast(ctx));
    }

    const At = struct {
        saved: u8,
        own: Sim.OwnWork,

        fn leave(at: At) void {
            at.own.end();
            if (supported) @atomicStore(u8, &selector, at.saved, .seq_cst);
        }
    };

    fn enter() At {
        const saved = if (supported) selector else 0;
        if (supported) @atomicStore(u8, &selector, allow, .seq_cst);
        return .{ .saved = saved, .own = Sim.ownWork() };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const at = enter();
        defer at.leave();
        return of(ctx).rawAlloc(len, alignment, ra);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const at = enter();
        defer at.leave();
        return of(ctx).rawResize(memory, alignment, new_len, ra);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const at = enter();
        defer at.leave();
        return of(ctx).rawRemap(memory, alignment, new_len, ra);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const at = enter();
        defer at.leave();
        of(ctx).rawFree(memory, alignment, ra);
    }
};

/// The thread is crashing (`crash.zig`): its system calls, the report's
/// and the standard handler's after it, go to the kernel from here on.
pub fn allowForCrash() void {
    if (!supported) return;
    @atomicStore(u8, &selector, allow, .seq_cst);
}

/// A call the emulator answers with an error and counts as a stray: the
/// run fails with `StraySyscall`. For one that returning null would hand
/// to the kernel (`emulatorFirst`).
pub fn noteStray(number: u64) void {
    if (!supported) return;
    if (stray_count == 0) stray_first = number;
    stray_count +|= 1;
}

/// The registers of the system call being emulated, as the signal frame
/// holds them (x86_64 `gregs`). Valid until the emulator lets another
/// task run.
pub fn frame() ?[*]u64 {
    return frame_regs;
}

pub fn setThreadCalls(on: bool) void {
    thread_calls = on;
}

pub fn setProcessCalls(on: bool) void {
    process_calls = on;
}

/// Whether threads can be emulated on this machine (FSGSBASE).
pub fn threadsAvailable() bool {
    return available() and baseCode() != 0;
}

/// Whether this thread's handlers find their way home from another thread
/// pointer: threads can be emulated.
pub fn homing() bool {
    return supported and fs_home != 0;
}

const Handler = fn (i32, ?*anyopaque, ?*anyopaque) callconv(.c) void;

/// Reading and writing the `fs` base: two routines of one instruction and
/// a `ret` each. The assembler of Zig's own backend has no
/// encoding for them, so they are bytes, copied to a page of their own at
/// first use.
const base_code_bytes = [_]u8{
    0xf3, 0x48, 0x0f, 0xae, 0xc0, 0xc3, 0x90, 0x90, // 0: rdfsbase %rax
    0xf3, 0x48, 0x0f, 0xae, 0xd7, 0xc3, 0x90, 0x90, // 8: wrfsbase %rdi
};
const read_fs = 0;
const write_fs = 8;

/// The thread pointers of the simulated threads alive in the process
/// (`systhread.zig`), each with the `fs` base of the real thread it runs
/// on. How a signal handler entered under a simulated thread's pointer
/// finds the simulator's thread-local state (`Homed`). The process's, and
/// not thread-local, for that reason. A base is 0 for a free place and 1
/// while one is being filled.
pub const thread_bases_max = 256;
var thread_bases: [thread_bases_max]std.atomic.Value(usize) = @splat(.init(0));
var thread_homes: [thread_bases_max]std.atomic.Value(usize) = @splat(.init(0));
var thread_bases_used: std.atomic.Value(u32) = .init(0);

/// A simulated thread with this `fs` base begins, on this real thread.
/// False when there is no room.
pub fn registerThreadBase(base: usize) bool {
    if (base <= 1 or fs_home == 0) return false;
    for (&thread_bases, &thread_homes) |*b, *h| {
        if (b.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) continue;
        h.store(fs_home, .release);
        b.store(base, .release);
        _ = thread_bases_used.fetchAdd(1, .acq_rel);
        return true;
    }
    return false;
}

/// It ended, or was dropped: it never runs again.
pub fn unregisterThreadBase(base: usize) void {
    if (base <= 1) return;
    for (&thread_bases) |*b| {
        if (b.cmpxchgStrong(base, 0, .acq_rel, .acquire) == null) {
            _ = thread_bases_used.fetchSub(1, .acq_rel);
            return;
        }
    }
}
/// 0: not tried. 1: this machine cannot. Else the page's address. The
/// process's, and read by handlers that cannot use thread-local state.
var base_code: std.atomic.Value(usize) = .init(0);

/// The page of `base_code_bytes`, or 0 where user code may not set the
/// bases (`HWCAP2_FSGSBASE`: a processor with FSGSBASE, Linux 5.9).
fn baseCode() usize {
    if (!supported) return 0;
    const known = base_code.load(.acquire);
    if (known != 0) return if (known == 1) 0 else known;
    var found: usize = 1;
    // AT_HWCAP2, from libc where there is one: without Zig's own startup
    // code, `std.os.linux.getauxval` has no vector to read.
    const hwcap2: usize = if (builtin.link_libc) std.c.getauxval(26) else linux.getauxval(26);
    if (hwcap2 & 2 != 0) {
        const page = raw6(9, 0, 4096, 3, 0x22, ~@as(u64, 0), 0); // mmap, read and write, private and anonymous
        if (@as(i64, @bitCast(page)) > 0) {
            @memcpy(@as([*]u8, @ptrFromInt(page))[0..base_code_bytes.len], &base_code_bytes);
            if (raw6(10, page, 4096, 5, 0, 0, 0) == 0) found = page else _ = raw6(11, page, 4096, 0, 0, 0, 0); // mprotect: read and execute
        }
    }
    if (base_code.cmpxchgStrong(0, found, .acq_rel, .acquire)) |other| {
        if (found != 1) _ = raw6(11, found, 4096, 0, 0, 0, 0);
        return if (other == 1) 0 else other;
    }
    return if (found == 1) 0 else found;
}

inline fn readBase(code: usize, comptime which: usize) usize {
    return @as(*const fn () callconv(.c) usize, @ptrFromInt(code + which))();
}

inline fn writeBase(code: usize, comptime which: usize, value: usize) void {
    @as(*const fn (usize) callconv(.c) void, @ptrFromInt(code + which))(value);
}

/// `handler`, entered with the simulator's thread pointer whatever the
/// interrupted code's was, which is put back on return. The handler may
/// switch fibers: the saved base is on the fiber's own stack. Nothing
/// here may touch thread-local state, and `handler` is not inlined into
/// it, so that none of its thread-local reads moves before the switch.
fn Homed(comptime handler: *const Handler) type {
    return struct {
        fn entry(sig: i32, info: ?*anyopaque, context: ?*anyopaque) callconv(.c) void {
            // No simulated thread anywhere: every thread pointer is its
            // real thread's own.
            if (thread_bases_used.load(.acquire) == 0) return @call(.never_inline, handler, .{ sig, info, context });
            const code = base_code.load(.acquire);
            const saved = readBase(code, read_fs);
            const home: usize = for (&thread_bases, &thread_homes) |*b, *h| {
                if (b.load(.acquire) == saved) break h.load(.acquire);
            } else 0;
            if (home == 0) return @call(.never_inline, handler, .{ sig, info, context });
            writeBase(code, write_fs, home);
            @call(.never_inline, handler, .{ sig, info, context });
            writeBase(code, write_fs, saved);
        }
    };
}

/// The address to install for `handler`: through `Homed` where the bases
/// can be set.
pub fn handlerAddress(comptime handler: *const Handler) usize {
    return if (baseCode() != 0) @intFromPtr(&Homed(handler).entry) else @intFromPtr(handler);
}

/// Becomes a thread: loads the registers of `entry` and its `fs` base, and
/// goes on at its instruction pointer with `rax` 0, as the child of a
/// `clone` does. `entry` is `systhread.Entry`. Only where `homing()`.
pub fn enterUser(entry: *const anyopaque) noreturn {
    if (!supported) unreachable;
    // From here on the thread pointer is the thread's: no thread-local
    // state is touched again.
    writeBase(base_code.load(.acquire), write_fs, @as(*align(1) const [19]u64, @ptrCast(entry))[18]);
    asm volatile (
        \\ movq 120(%%rdi), %%rsp
        \\ pushq 128(%%rdi)
        \\ pushq 136(%%rdi)
        \\ movq 0(%%rdi), %%r8
        \\ movq 8(%%rdi), %%r9
        \\ movq 16(%%rdi), %%r10
        \\ movq 32(%%rdi), %%r12
        \\ movq 40(%%rdi), %%r13
        \\ movq 48(%%rdi), %%r14
        \\ movq 56(%%rdi), %%r15
        \\ movq 72(%%rdi), %%rsi
        \\ movq 80(%%rdi), %%rbp
        \\ movq 88(%%rdi), %%rbx
        \\ movq 96(%%rdi), %%rdx
        \\ movq 64(%%rdi), %%rdi
        \\ xorl %%eax, %%eax
        \\ popfq
        \\ retq
        :
        : [entry] "{rdi}" (entry),
    );
    unreachable;
}

/// Calls `f(context)` on the stack that ends at `top`, for good. It has no
/// caller, so that a stack trace ends there.
pub fn fromStack(f: *const fn (context: *anyopaque) callconv(.c) noreturn, context: *anyopaque, top: usize) noreturn {
    if (!supported) unreachable;
    asm volatile (
        \\ movq %%rax, %%rsp
        \\ xorl %%ebp, %%ebp
        \\ pushq $0
        \\ jmpq *%%rcx
        :
        : [top] "{rax}" (top),
          [f] "{rcx}" (f),
          [context] "{rdi}" (context),
    );
    unreachable;
}

/// Leaves a signal handler for good: the thread goes on with what
/// `context` (a `struct ucontext`) holds, as the code under test, on the
/// thread pointer `fs` if it is not 0.
pub fn resumeFrom(context: *const anyopaque, fs: usize) noreturn {
    if (!supported) unreachable;
    const code = base_code.load(.acquire);
    @atomicStore(u8, &selector, block, .seq_cst);
    // No thread-local state from here on, nor a call of the kernel but the
    // one the trap lets through.
    if (fs != 0) writeBase(code, write_fs, fs);
    asm volatile (
        \\ movq %%rax, %%rsp
        \\ jmpq *%%rcx
        :
        : [context] "{rax}" (context),
          [restorer] "{rcx}" (&restorer),
    );
    unreachable;
}

pub const KernelSigaction = extern struct {
    handler: usize,
    flags: u64,
    restorer: usize,
    mask: u64,
};

const pr_set_syscall_user_dispatch = 59;

/// Makes the thread ready to trap. False if the kernel cannot.
fn arm() bool {
    if (armed and armed_in == processId()) return true;
    if (!handler_installed.load(.acquire)) {
        const act: KernelSigaction = .{
            .handler = handlerAddress(&onSigsys),
            // SA_NODEFER: a fiber may be switched out inside the handler,
            // and the next fiber's calls must still trap.
            .flags = 4 | 0x04000000 | 0x40000000, // SA_SIGINFO | SA_RESTORER | SA_NODEFER
            .restorer = @intFromPtr(&restorer),
            .mask = 0,
        };
        if (@as(i64, @bitCast(raw6(13, 31, @intFromPtr(&act), 0, @sizeOf(u64), 0, 0))) < 0) return false; // rt_sigaction(SIGSYS)
        handler_installed.store(true, .release);
    }
    const rc = raw6(157, pr_set_syscall_user_dispatch, 1, @intFromPtr(&restorer), restorer_bytes, @intFromPtr(&selector), 0);
    if (@as(i64, @bitCast(rc)) < 0) return false;
    const code = baseCode();
    if (code != 0) fs_home = readBase(code, read_fs);
    armed = true;
    armed_in = processId();
    return true;
}

/// This process is a fork of the one that armed: the kernel does not give
/// a child the parent's trap.
pub fn forked() void {
    if (supported) armed = false;
}

pub fn processId() i32 {
    return @intCast(raw6(39, 0, 0, 0, 0, 0, 0));
}

/// The threads of this process; 0 if that cannot be told.
pub fn threadCount() u32 {
    if (!supported) return 0;
    const path = "/proc/self/status";
    const fd = raw6(2, @intFromPtr(path), 0, 0, 0, 0, 0);
    if (@as(i64, @bitCast(fd)) < 0) return 0;
    defer _ = raw6(3, fd, 0, 0, 0, 0, 0);
    var buf: [4096]u8 = undefined;
    const n = raw6(0, fd, @intFromPtr(&buf), buf.len, 0, 0, 0);
    if (@as(i64, @bitCast(n)) <= 0) return 0;
    const key = "\nThreads:\t";
    const at = (std.mem.indexOf(u8, buf[0..n], key) orelse return 0) + key.len;
    const newline = std.mem.indexOfScalarPos(u8, buf[0..n], at, '\n') orelse return 0;
    return std.fmt.parseInt(u32, buf[at..newline], 10) catch 0;
}

/// The kernel kills this process, a fork of `parent`, when that one ends.
pub fn endWithParent(parent: i32) void {
    if (!supported) return;
    _ = raw6(157, 1, 9, 0, 0, 0, 0); // PR_SET_PDEATHSIG, SIGKILL
    // It ended before that.
    if (raw6(110, 0, 0, 0, 0, 0, 0) != @as(u64, @intCast(parent))) _ = raw6(231, 1, 0, 0, 0, 0, 0);
}

/// A run starts: from here on the thread's system calls are trapped.
/// False where they cannot be.
pub fn begin(emulate: ?Emulator) bool {
    if (!supported) return false;
    if (!arm()) return false;
    stray_count = 0;
    stray_first = 0;
    stray_args = null;
    stray_path_len = 0;
    stray_trace_len = 0;
    stray_trace_cut = false;
    stray_refused = 0;
    emulator = emulate;
    active = true;
    @atomicStore(u8, &selector, block, .seq_cst);
    return true;
}

/// `count` stray calls, the first of them `number`; `refused` of them
/// would have started a thread or a process and were not made.
/// `path`: what the first one named, if it names a file (cut at 96
/// bytes; valid until the thread's next run). `args`: the first one's
/// first three arguments, when it came by the trap. `trace`: where it was
/// made from, innermost first (valid until the thread's next run), and
/// `trace_cut` if it went on further.
pub const Stray = struct { number: u64, count: u32, refused: u32, path: []const u8 = "", args: ?[3]u64 = null, trace: []const usize = &.{}, trace_cut: bool = false };

/// The run ended: the first system call that left the simulation, if any.
pub fn end() ?Stray {
    if (!supported or !armed) return null;
    @atomicStore(u8, &selector, allow, .seq_cst);
    active = false;
    emulator = null;
    stray_answerer = null;
    if (stray_count == 0) return null;
    return .{ .number = stray_first, .count = stray_count, .refused = stray_refused, .path = stray_path[0..stray_path_len], .args = stray_args, .trace = stray_trace[0..stray_trace_len], .trace_cut = stray_trace_cut };
}

/// A vDSO function the code under test called (`vdso.zig`): answered as
/// the system call it stands for would be. From the simulator when the
/// caller is the code under test of a system-call-mode run; otherwise
/// (the harness, another thread) from the kernel.
pub fn answerFromVdso(number: u64, args: *const [6]u64) u64 {
    sysstep.called();
    const saved = selector;
    @atomicStore(u8, &selector, allow, .seq_cst);
    defer @atomicStore(u8, &selector, saved, .seq_cst);
    if (saved == block and active) if (emulator) |emulate| {
        if (number == 309) { // getcpu: processor 0, node 0, on every machine
            if (args[0] != 0) @as(*align(1) u32, @ptrFromInt(args[0])).* = 0;
            if (args[1] != 0) @as(*align(1) u32, @ptrFromInt(args[1])).* = 0;
            return 0;
        }
        const answer = emulate(number, args);
        if (answer) |value| if (value != refused) return value;
        if (answer == null) if (stray_answerer) |ask| if (ask(number, args)) |value| return value;
        // Declined: stray, refused as one by system call would be.
        if (stray_count == 0) stray_first = number;
        stray_count +|= 1;
        return @bitCast(-@as(i64, @backingInt(linux.E.NOSYS)));
    };
    return raw6(number, args[0], args[1], args[2], 0, 0, 0);
}

/// Whether this thread can trap its system calls (the kernel has syscall
/// user dispatch).
pub fn available() bool {
    return supported and arm();
}

/// The selector is the running fiber's: one inside the handler runs the
/// simulator untrapped, one in the code under test is trapped. The
/// scheduler saves it before a switch and restores it after.
pub inline fn selectorSave() u8 {
    return if (supported) selector else allow;
}

/// The thread's calls go to the kernel until `selectorRestore` of what
/// this returns: for harness code on the code under test's fiber that
/// takes a lock the process shares (`untrappedAllocator`). It must not
/// switch fibers meanwhile.
pub inline fn untrap() u8 {
    const saved = selectorSave();
    selectorRestore(allow);
    return saved;
}

pub inline fn selectorRestore(value: u8) void {
    if (supported) @atomicStore(u8, &selector, value, .seq_cst);
}

/// The real thread's own thread pointer.
pub fn homeBase() usize {
    return fs_home;
}

/// Whether the running fiber is in the code under test of a system-call
/// mode run: a signal that comes now did not interrupt the simulator's
/// handler.
pub inline fn inProgram() bool {
    return supported and active and emulator != null and selector == block;
}

/// Whether a fiber parked with this selector is inside an emulated
/// system call (system-call mode): in the middle of whatever library made
/// it, which may hold that library's locks.
pub inline fn parkedInCall(saved: u8) bool {
    return supported and emulator != null and saved == allow;
}

/// The seed of a run that dropped a task inside an emulated system call,
/// if one has. The process's, as a C library's state is: it outlives runs.
/// Runs on several workers note it at once, so it is published atomically:
/// the first to note one keeps it, and a reader sees a seed only once it is
/// stored whole. Two `check`s on two threads at once share it: one's clear
/// can drop the other's note, or let a run of the other's be named.
var dropped_in_call_state: std.atomic.Value(u8) = .init(dropped_none);
/// Atomic too: after a clear by a `check` on another thread, two notes can
/// store it at once.
var dropped_in_call_seed: std.atomic.Value(u64) = .init(0);
const dropped_none = 0;
const dropped_writing = 1;
const dropped_published = 2;

/// Notes that the run of `seed` dropped a task inside a system call. True
/// for the first note since the last `droppedInCallClear`.
pub fn droppedInCallNote(seed: u64) bool {
    if (dropped_in_call_state.cmpxchgStrong(dropped_none, dropped_writing, .acquire, .monotonic) != null) return false;
    dropped_in_call_seed.store(seed, .monotonic);
    dropped_in_call_state.store(dropped_published, .release);
    return true;
}

/// The seed noted first, if any.
pub fn droppedInCallSeed() ?u64 {
    if (dropped_in_call_state.load(.acquire) != dropped_published) return null;
    return dropped_in_call_seed.load(.monotonic);
}

/// Forgets the note (a new check starts; no run of it is going on).
pub fn droppedInCallClear() void {
    dropped_in_call_state.store(dropped_none, .release);
}

/// A new fiber starts in the code under test.
pub inline fn fiberEntry() void {
    if (supported and active) @atomicStore(u8, &selector, block, .seq_cst);
}

/// The call's name on x86_64 Linux: every number the kernel has a name
/// for, from the standard library's table.
pub fn name(number: u64) []const u8 {
    const e = std.enums.fromInt(linux.syscalls.X64, number) orelse return "a system call";
    return @tagName(e);
}
