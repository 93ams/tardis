//! Threads of system-call mode stopped between two instructions, and loops
//! that wait by reading memory (revision 215, `src/sim/sysstep.zig`).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const Thread = std.Thread;

const mode: tardis.Options = .{ .iterations = 200, .mode = .syscalls, .report = false, .leak_check = false };

fn usable() bool {
    return tardis.syscall_mode_supported and tardis.syscallModeAvailable() and tardis.syscallThreadsAvailable();
}

/// Locked by spinning on it, and by nothing else.
const SpinLock = struct {
    state: std.atomic.Value(u32) = .init(0),

    fn lock(l: *SpinLock) void {
        while (l.state.swap(1, .acquire) != 0) while (l.state.load(.monotonic) != 0) std.atomic.spinLoopHint();
    }
    fn unlock(l: *SpinLock) void {
        l.state.store(0, .release);
    }
};

const Counter = struct {
    lock: SpinLock = .{},
    value: u64 = 0,
    ready: std.atomic.Value(u32) = .init(0),
};

fn adds(c: *Counter, locked: bool, times: usize) void {
    for (0..times) |_| {
        if (locked) c.lock.lock();
        const p: *volatile u64 = &c.value;
        const was = p.*;
        p.* = was + 1;
        if (locked) c.lock.unlock();
    }
}

fn counts(comptime locked: bool) fn (*Env) anyerror!void {
    return struct {
        fn run(_: *Env) !void {
            var c: Counter = .{};
            const a = try Thread.spawn(.{}, adds, .{ &c, locked, 20 });
            const b = try Thread.spawn(.{}, adds, .{ &c, locked, 20 });
            a.join();
            b.join();
            if (c.value != 40) return error.LostUpdate;
        }
    }.run;
}

test "threads: an update lost between two instructions is found, and only if they can be stopped there" {
    if (!usable()) return error.SkipZigTest;
    if (tardis.syscall_mode_supported) {
        try tardis.check(gpa, counts(false), mode);
        var o = mode;
        o.thread_preempt_ppm = 300_000;
        try testing.expectError(error.LostUpdate, tardis.check(gpa, counts(false), o));
        // Under a spin lock none is lost, and the lock is had in the end.
        try tardis.check(gpa, counts(true), o);
        o.schedule = .pct;
        try tardis.check(gpa, counts(true), o);
    }
}

fn waitsFor(c: *Counter, n: u32) void {
    while (c.ready.load(.acquire) < n) std.atomic.spinLoopHint();
    _ = c.ready.fetchAdd(1, .release);
}

test "threads: a loop that waits by reading memory lets the others run" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var c: Counter = .{};
            const at = env.nowNs();
            var threads: [4]Thread = undefined;
            // Each waits for the one after it; the body for all.
            for (&threads, 0..) |*t, i| t.* = try Thread.spawn(.{}, waitsFor, .{ &c, @as(u32, @intCast(3 - i)) });
            while (c.ready.load(.acquire) < 4) {}
            try testing.expectEqual(at, env.nowNs());
            for (threads) |t| t.join();
        }
    }.run, .{ .iterations = 20, .mode = .syscalls, .determinism_check_every = 2 });
}

fn sleeps(c: *Counter) void {
    const ts: std.os.linux.timespec = .{ .sec = 3, .nsec = 0 };
    _ = std.os.linux.nanosleep(&ts, null);
    c.ready.store(1, .release);
}

test "threads: time passes while a loop waits for one that sleeps" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var c: Counter = .{};
            const at = env.nowNs();
            const a = try Thread.spawn(.{}, sleeps, .{&c});
            const b = try Thread.spawn(.{}, waitsFor, .{ &c, 1 });
            b.join();
            a.join();
            try testing.expect(env.nowNs() - at >= 3 * std.time.ns_per_s);
        }
    }.run, .{ .iterations = 5, .mode = .syscalls });
}

test "threads: a loop that waits for what never comes is a deadlock" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try testing.expectError(error.Deadlock, tardis.check(gpa, struct {
        fn run(_: *Env) !void {
            var c: Counter = .{};
            const a = try Thread.spawn(.{}, waitsFor, .{ &c, 1 });
            const b = try Thread.spawn(.{}, waitsFor, .{ &c, 1 });
            a.join();
            b.join();
        }
    }.run, .{ .iterations = 1, .mode = .syscalls, .report = false }));
}

/// A stack of nodes linked through an array, pushed and popped with one
/// compare and swap each. `tagged`: the head counts its changes, without
/// which a node popped and pushed again meanwhile passes for unchanged
/// (the ABA problem).
fn Stack(comptime tagged: bool) type {
    return struct {
        const S = @This();
        const nodes = 3;
        const none = 0xffff;
        head: std.atomic.Value(u64) = .init(none),
        next: [nodes]std.atomic.Value(u32) = @splat(.init(none)),
        held: [nodes]std.atomic.Value(u32) = @splat(.init(0)),
        broken: std.atomic.Value(bool) = .init(false),

        fn change(old: u64, to: u32) u64 {
            return if (tagged) ((old >> 32) + 1) << 32 | to else to;
        }
        fn push(s: *S, n: u32) void {
            while (true) {
                const h = s.head.load(.acquire);
                s.next[n].store(@truncate(h), .release);
                if (s.head.cmpxchgWeak(h, change(h, n), .acq_rel, .monotonic) == null) return;
            }
        }
        fn pop(s: *S) ?u32 {
            while (true) {
                const h = s.head.load(.acquire);
                const n: u32 = @truncate(h);
                if (n == none) return null;
                const after = s.next[n].load(.acquire);
                if (s.head.cmpxchgWeak(h, change(h, after), .acq_rel, .monotonic) == null) return n;
            }
        }
        /// Takes two, gives them back the other way round.
        fn works(s: *S) void {
            for (0..6) |_| {
                var mine: [2]?u32 = undefined;
                for (&mine) |*m| {
                    m.* = s.pop();
                    if (m.*) |n| if (s.held[n].swap(1, .acq_rel) != 0) s.broken.store(true, .release);
                }
                for (mine) |m| if (m) |n| {
                    s.held[n].store(0, .release);
                    s.push(n);
                };
            }
        }
        fn run(_: *Env) !void {
            var s: S = .{};
            for (0..nodes) |n| s.push(@intCast(n));
            const a = try Thread.spawn(.{}, works, .{&s});
            const b = try Thread.spawn(.{}, works, .{&s});
            a.join();
            b.join();
            if (s.broken.load(.acquire)) return error.HeldTwice;
        }
    };
}

test "threads: a lock-free stack without a count of its changes breaks, and with one does not" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    var o = mode;
    o.iterations = 3000;
    o.thread_preempt_ppm = 500_000;
    o.thread_preempt_instructions = 1000;
    try testing.expectError(error.HeldTwice, tardis.check(gpa, Stack(false).run, o));
    o.iterations = 500;
    try tardis.check(gpa, Stack(true).run, o);
}

/// Counts in memory alone: no register holds the count, and the flags come
/// round every 256 turns.
fn countsInMemory(p: *u64) void {
    if (@import("builtin").cpu.arch != .x86_64) return;
    asm volatile (
        \\1:
        \\ addq $1, (%%rdi)
        \\ cmpq %%rsi, (%%rdi)
        \\ jb 1b
        :
        : [p] "{rdi}" (p),
          [n] "{rsi}" (@as(u64, 200_000_000)),
        : .{ .memory = true, .cc = true });
}

test "threads: a loop that counts in memory alone is not one that waits" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(_: *Env) !void {
            var n: u64 = 0;
            const a = try Thread.spawn(.{}, countsInMemory, .{&n});
            a.join();
            try testing.expectEqual(200_000_000, n);
        }
    }.run, .{ .iterations = 1, .mode = .syscalls });
}

fn takesTurns(c: *Counter, me: u32) void {
    for (0..5) |_| {
        while (c.ready.load(.acquire) % 2 != me) std.atomic.spinLoopHint();
        _ = c.ready.fetchAdd(1, .acq_rel);
    }
}

test "threads: two that take turns by spinning alone both get on" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(_: *Env) !void {
            var c: Counter = .{};
            const a = try Thread.spawn(.{}, takesTurns, .{ &c, 0 });
            const b = try Thread.spawn(.{}, takesTurns, .{ &c, 1 });
            a.join();
            b.join();
            try testing.expectEqual(10, c.ready.load(.acquire));
        }
    }.run, .{ .iterations = 10, .mode = .syscalls, .determinism_check_every = 2 });
}

test "threads: where one is stopped replays" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var c: Counter = .{};
            const a = try Thread.spawn(.{}, adds, .{ &c, false, 20 });
            const b = try Thread.spawn(.{}, adds, .{ &c, false, 20 });
            a.join();
            b.join();
            // How many updates were lost goes into the trace, as a time.
            try env.io.sleep(.fromNanoseconds(@intCast(c.value)), .awake);
        }
    }.run, .{ .iterations = 40, .mode = .syscalls, .thread_preempt_ppm = 500_000, .determinism_check_every = 1 });
}

/// A restartable sequence of its own: says whether it was begun again at
/// its abort handler.
const Restartable = struct {
    var aborted: u32 = 0;
    var completed: u32 = 0;

    const Area = extern struct { cpu_start: u32 = 0, cpu: u32 = 0, sequence: u64 = 0, flags: u32 = 0, rest: [3]u32 = @splat(0) };
    const Sequence = extern struct { version: u32 = 0, flags: u32 = 0, start: u64 = 0, len: u64 = 0, abort: u64 = 0 };

    fn thread() void {
        var area: Area align(32) = .{};
        var sequence: Sequence align(32) = .{};
        if (std.os.linux.syscall4(.rseq, @intFromPtr(&area), @sizeOf(Area), 0, 0x53053053) != 0) return;
        const was = asm volatile (
            \\ leaq 1f(%%rip), %%rax
            \\ movq %%rax, 8(%%rsi)
            \\ leaq 2f(%%rip), %%rcx
            \\ subq %%rax, %%rcx
            \\ movq %%rcx, 16(%%rsi)
            \\ leaq 4f(%%rip), %%rcx
            \\ movq %%rcx, 24(%%rsi)
            \\ xorl %%edx, %%edx
            \\ movq %%rsi, 8(%%rdi)
            \\1:
            \\ movl $2000, %%ecx
            \\3:
            \\ decl %%ecx
            \\ jnz 3b
            \\2:
            \\ jmp 5f
            \\4:
            \\ movl $1, %%edx
            \\5:
            : [was] "={edx}" (-> u32),
            : [area] "{rdi}" (&area),
              [sequence] "{rsi}" (&sequence),
            : .{ .rax = true, .rcx = true, .memory = true, .cc = true });
        _ = std.os.linux.syscall4(.rseq, @intFromPtr(&area), @sizeOf(Area), 1, 0x53053053);
        if (was == 1) aborted += 1 else completed += 1;
    }

    fn run(_: *Env) !void {
        const a = try Thread.spawn(.{}, thread, .{});
        const b = try Thread.spawn(.{}, thread, .{});
        a.join();
        b.join();
    }
};

test "threads: a restartable sequence that is stopped begins again at its abort handler" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    Restartable.aborted = 0;
    Restartable.completed = 0;
    var o = mode;
    try tardis.check(gpa, Restartable.run, o);
    try testing.expectEqual(0, Restartable.aborted);
    try testing.expect(Restartable.completed >= 400);
    Restartable.completed = 0;
    o.thread_preempt_ppm = 1_000_000;
    try tardis.check(gpa, Restartable.run, o);
    try testing.expect(Restartable.aborted > 0);
    try testing.expect(Restartable.completed > 0);
}

/// Counts in a register, and in a vector register, whose flags say nothing
/// of it until the end.
fn countsInRegisters() void {
    if (@import("builtin").cpu.arch != .x86_64) return;
    asm volatile (
        \\ movl $100000000, %%ecx
        \\1:
        \\ decl %%ecx
        \\ jnz 1b
        ::: .{ .rcx = true, .cc = true });
    var sum: f64 = 0;
    asm volatile (
        \\1:
        \\ addsd %%xmm1, %%xmm0
        \\ ucomisd %%xmm2, %%xmm0
        \\ jb 1b
        : [sum] "+{xmm0}" (sum),
        : [one] "{xmm1}" (@as(f64, 1)),
          [n] "{xmm2}" (@as(f64, 50_000_000)),
        : .{ .cc = true });
    std.mem.doNotOptimizeAway(sum);
}

test "threads: a loop that counts in a register alone is not one that waits" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(_: *Env) !void {
            const a = try Thread.spawn(.{}, countsInRegisters, .{});
            a.join();
        }
    }.run, .{ .iterations = 1, .mode = .syscalls });
}

const Fed = struct { step: u64 = 0, sum: u64 = 0 };

/// Adds what it is given until there is enough. Given nothing, it waits;
/// given 256 at a time, its registers and flags are as they were, and only
/// the sum changes.
fn addsWhatIsGiven(f: *Fed) void {
    if (@import("builtin").cpu.arch != .x86_64) return;
    asm volatile (
        \\1:
        \\ movq (%%rdi), %%rax
        \\ addq %%rax, 8(%%rdi)
        \\ xorl %%eax, %%eax
        \\ cmpq %%rsi, 8(%%rdi)
        \\ jb 1b
        :
        : [f] "{rdi}" (f),
          [n] "{rsi}" (@as(u64, 50_000_000 * 256)),
        : .{ .rax = true, .memory = true, .cc = true });
}

fn gives(f: *Fed) void {
    sleepsOneSecond();
    @atomicStore(u64, &f.step, 256, .release);
}

fn sleepsOneSecond() void {
    const ts: std.os.linux.timespec = .{ .sec = 1, .nsec = 0 };
    _ = std.os.linux.nanosleep(&ts, null);
}

test "threads: a loop that waited and now gets on in memory alone is let go on" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(_: *Env) !void {
            var f: Fed = .{};
            const a = try Thread.spawn(.{}, addsWhatIsGiven, .{&f});
            const b = try Thread.spawn(.{}, gives, .{&f});
            a.join();
            b.join();
            try testing.expectEqual(50_000_000 * 256, f.sum);
        }
    }.run, .{ .iterations = 2, .mode = .syscalls });
}

test "threads: one that waits by spinning and is stopped too does so alike each time" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var c: Counter = .{};
            var threads: [3]Thread = undefined;
            for (&threads, 0..) |*t, i| t.* = try Thread.spawn(.{}, struct {
                fn f(x: *Counter, me: u32) void {
                    for (0..4) |_| {
                        while (x.ready.load(.acquire) % 3 != me) std.atomic.spinLoopHint();
                        adds(x, false, 5);
                        _ = x.ready.fetchAdd(1, .acq_rel);
                        adds(x, false, 5);
                    }
                }
            }.f, .{ &c, @as(u32, @intCast(i)) });
            for (threads) |t| t.join();
            try env.io.sleep(.fromNanoseconds(@intCast(c.value)), .awake);
        }
    }.run, .{ .iterations = 30, .mode = .syscalls, .thread_preempt_ppm = 500_000, .determinism_check_every = 1 });
}

// What the review of the first version broke.

const Word = std.atomic.Value(u32);

fn spinsUntil(p: *Word) void {
    while (p.load(.acquire) == 0) std.atomic.spinLoopHint();
}

/// Waits `sec` seconds, then sets the flag.
fn setsAfter(p: *Word, sec: isize) void {
    const ts: std.os.linux.timespec = .{ .sec = sec, .nsec = 0 };
    _ = std.os.linux.nanosleep(&ts, null);
    p.store(1, .release);
}

test "threads: a loop that writes over what another waits to see changed gets both on" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    const Clears = struct {
        var ack: Word = .init(0);
        var quit: Word = .init(0);
        fn clears() void {
            while (quit.load(.acquire) == 0) ack.store(0, .release);
        }
        fn asks() void {
            sleepsOneSecond();
            ack.store(1, .release);
            while (ack.load(.acquire) != 0) std.atomic.spinLoopHint();
            quit.store(1, .release);
        }
        fn run(_: *Env) !void {
            ack.store(0, .release);
            quit.store(0, .release);
            const a = try Thread.spawn(.{}, clears, .{});
            const b = try Thread.spawn(.{}, asks, .{});
            a.join();
            b.join();
        }
    };
    try tardis.check(gpa, Clears.run, .{ .iterations = 5, .mode = .syscalls });
}

test "threads: a string instruction in a loop that waits, and a clock read after one" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    const Fills = struct {
        fn fills(flag: *Word) void {
            if (@import("builtin").cpu.arch != .x86_64) return;
            var buf: [64]u8 = undefined;
            // rsi is no address, and stosb does not read it.
            asm volatile (
                \\1:
                \\ movq %%rbx, %%rdi
                \\ movl $64, %%ecx
                \\ xorl %%eax, %%eax
                \\ rep stosb
                \\ cmpl $0, (%%rdx)
                \\ je 1b
                :
                : [b] "{rbx}" (&buf),
                  [f] "{rdx}" (flag),
                  [s] "{rsi}" (@as(u64, 1)),
                : .{ .memory = true, .cc = true, .rdi = true, .rcx = true, .rax = true });
        }
        fn reads(flag: *Word) void {
            // Long enough a round that the clock is read within two.
            while (flag.load(.acquire) == 0) for (0..200) |_| std.atomic.spinLoopHint();
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        }
        fn run(_: *Env) !void {
            var flag: Word = .init(0);
            const a = try Thread.spawn(.{}, fills, .{&flag});
            const b = try Thread.spawn(.{}, reads, .{&flag});
            const c = try Thread.spawn(.{}, setsAfter, .{ &flag, 1 });
            a.join();
            b.join();
            c.join();
        }
    };
    try tardis.check(gpa, Fills.run, .{ .iterations = 5, .mode = .syscalls });
}

/// Goes round eight flags until one is set. All are set at once, so which
/// it finds is where it waited.
const Scan = struct {
    var flags: [8]Word = @splat(.init(0));

    fn scans(got: *u32, somewhere: *u64) void {
        if (@import("builtin").cpu.arch != .x86_64) return;
        got.* = asm volatile (
            \\ xorl %%eax, %%eax
            \\1:
            \\ incl %%eax
            \\ andl $7, %%eax
            \\ cmpl $0, (%%rdx,%%rax,4)
            \\ je 1b
            : [r] "={eax}" (-> u32),
            : [f] "{rdx}" (&flags),
              [h] "{rsi}" (somewhere),
            : .{ .memory = true, .cc = true });
    }
    fn sets() void {
        sleepsOneSecond();
        for (&flags) |*f| f.store(1, .monotonic);
    }
};

test "threads: where a loop waits does not depend on where things are in memory" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    const places = try gpa.alloc(u64, 24);
    defer gpa.free(places);
    // Another address in one of its registers each time.
    for (places) |*place| {
        const S = struct {
            var at: *u64 = undefined;
            var got: u32 = 0;
            fn run(_: *Env) !void {
                for (&Scan.flags) |*f| f.store(0, .monotonic);
                const a = try Thread.spawn(.{}, Scan.scans, .{ &got, at });
                const b = try Thread.spawn(.{}, Scan.sets, .{});
                a.join();
                b.join();
            }
        };
        S.at = place;
        try tardis.check(gpa, S.run, .{ .iterations = 1, .mode = .syscalls, .seed = 7 });
        // The least in its registers: the flag before the one it finds is 0's.
        try testing.expectEqual(1, S.got);
    }
}

test "threads: flags saved before a call and loaded after it" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    var o = mode;
    o.iterations = 50;
    o.thread_preempt_ppm = 500_000;
    try tardis.check(gpa, struct {
        fn works() void {
            if (@import("builtin").cpu.arch != .x86_64) return;
            for (0..20) |_| asm volatile (
                \\ leaq -128(%%rsp), %%rsp
                \\ pushfq
                \\ movl $24, %%eax
                \\ syscall
                \\ popfq
                \\ leaq 128(%%rsp), %%rsp
                ::: .{ .memory = true, .cc = true, .rax = true, .rcx = true, .r11 = true });
        }
        fn run(_: *Env) !void {
            const a = try Thread.spawn(.{}, works, .{});
            const b = try Thread.spawn(.{}, works, .{});
            a.join();
            b.join();
        }
    }.run, o);
}

test "threads: one that waits on a stack of its own, with nothing above it" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    const linux = std.os.linux;
    const page = 4096;
    // Room for the signal frames, then a page that cannot be read.
    const pages = linux.mmap(null, 65 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    try testing.expect(@as(isize, @bitCast(pages)) > 0);
    defer _ = linux.munmap(@ptrFromInt(pages), 65 * page);
    try testing.expectEqual(0, linux.mprotect(@ptrFromInt(pages + 64 * page), page, .{}));
    const S = struct {
        var top: usize = 0;
        fn waits(flag: *Word) void {
            if (@import("builtin").cpu.arch != .x86_64) return;
            asm volatile (
                \\ movq %%rsp, %%rbx
                \\ movq %%rcx, %%rsp
                \\1:
                \\ cmpl $0, (%%rdx)
                \\ je 1b
                \\ movq %%rbx, %%rsp
                :
                : [t] "{rcx}" (top),
                  [f] "{rdx}" (flag),
                : .{ .memory = true, .cc = true, .rbx = true });
        }
        fn run(_: *Env) !void {
            var flag: Word = .init(0);
            const a = try Thread.spawn(.{}, waits, .{&flag});
            const b = try Thread.spawn(.{}, setsAfter, .{ &flag, 1 });
            a.join();
            b.join();
        }
    };
    S.top = pages + 64 * page - 64;
    try tardis.check(gpa, S.run, .{ .iterations = 5, .mode = .syscalls });
}

test "threads: a task of env waits where a stopped thread was before" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    try tardis.check(gpa, struct {
        fn nothing() void {}
        fn run(env: *Env) !void {
            var flag: Word = .init(0);
            const c = try Thread.spawn(.{}, setsAfter, .{ &flag, 3 });
            const a = try Thread.spawn(.{}, nothing, .{});
            const b = try Thread.spawn(.{}, nothing, .{});
            a.join();
            b.join();
            var f = env.io.async(spinsUntil, .{&flag});
            f.await(env.io);
            c.join();
        }
    }.run, .{ .iterations = 20, .mode = .syscalls, .thread_preempt_ppm = 1_000_000 });
}

test "threads: the body waits by spinning after work of its own through env" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    // Long enough for the timer to come while it is inside the simulator.
    for ([_]usize{ 0, 5_000, 20_000 }) |loops| {
        const S = struct {
            var n: usize = 0;
            fn other(env: *Env) void {
                for (0..n) |_| env.io.sleep(.fromSeconds(1), .awake) catch return;
            }
            fn run(env: *Env) !void {
                var flag: Word = .init(0);
                const t = try Thread.spawn(.{}, setsAfter, .{ &flag, 100_000 });
                var f = env.io.async(other, .{env});
                for (0..n) |_| try env.io.sleep(.fromSeconds(1), .awake);
                f.await(env.io);
                spinsUntil(&flag);
                t.join();
            }
        };
        S.n = loops;
        try tardis.check(gpa, S.run, .{ .iterations = 1, .mode = .syscalls });
    }
}

test "threads: a program's own handler for SIGTRAP is kept, and gets its own" {
    if (!usable()) return error.SkipZigTest;
    if (!tardis.syscall_mode_supported) return;
    const S = struct {
        var hits: u32 = 0;
        fn onTrap(_: std.posix.SIG) callconv(.c) void {
            hits += 1;
        }
        fn works() void {
            for (0..50) |_| _ = std.os.linux.sched_yield();
        }
        fn run(_: *Env) !void {
            const act: std.posix.Sigaction = .{ .handler = .{ .handler = onTrap }, .mask = std.posix.sigemptyset(), .flags = 0 };
            const a = try Thread.spawn(.{}, works, .{});
            const b = try Thread.spawn(.{}, works, .{});
            var before: std.posix.Sigaction = undefined;
            std.posix.sigaction(.TRAP, &act, &before);
            defer std.posix.sigaction(.TRAP, &before, null);
            var now: std.posix.Sigaction = undefined;
            std.posix.sigaction(.TRAP, null, &now);
            try testing.expectEqual(&onTrap, now.handler.handler.?);
            if (@import("builtin").cpu.arch == .x86_64) asm volatile ("int3" ::: .{ .memory = true });
            a.join();
            b.join();
        }
    };
    var o = mode;
    o.iterations = 20;
    o.thread_preempt_ppm = 1_000_000;
    try tardis.check(gpa, S.run, o);
    // Its own breakpoint, once a run (and once more a run made again).
    try testing.expect(S.hits >= 20 and S.hits < 40);
}

/// Threads nobody joins unmap their own stacks, and may be stopped after
/// that, before they have left them.
fn lettingGo(env: *Env) !void {
    const T = struct {
        fn short(done: *std.atomic.Value(u32)) void {
            _ = done.fetchAdd(1, .release);
        }
        fn starts(done: *std.atomic.Value(u32)) void {
            for (0..8) |_| {
                const t = Thread.spawn(.{}, short, .{done}) catch @panic("no thread");
                t.detach();
            }
        }
    };
    var done: std.atomic.Value(u32) = .init(0);
    const a = try Thread.spawn(.{}, T.starts, .{&done});
    const b = try Thread.spawn(.{}, T.starts, .{&done});
    a.join();
    b.join();
    while (done.load(.acquire) < 16) try env.io.sleep(.fromMilliseconds(1), .awake);
}

test "threads: one stopped after it unmapped its own stack still has it" {
    if (!usable()) return error.SkipZigTest;
    if (tardis.syscall_mode_supported) {
        var o = mode;
        o.iterations = 100;
        o.thread_preempt_ppm = 200_000;
        try tardis.check(gpa, lettingGo, o);
        o.thread_preempt_ppm = 1_000_000;
        o.thread_preempt_instructions = 8;
        try tardis.check(gpa, lettingGo, o);
    }
}
