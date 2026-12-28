//! Signals in system-call mode (`src/sim/syssignal.zig`, revision 219):
//! random sequences of calls against the Linux kernel's, and scenarios of
//! threads and processes that signal each other.

const std = @import("std");
const builtin = @import("builtin");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const linux = std.os.linux;

const supported = tardis.syscall_mode_supported;

fn sys(number: linux.SYS, a: usize, b: usize, c: usize, d: usize) isize {
    return @bitCast(linux.syscall4(number, a, b, c, d));
}

fn sys6(number: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) isize {
    return @bitCast(linux.syscall6(number, a, b, c, d, e, f));
}

fn errOf(e: linux.E) isize {
    return -@as(isize, @backingInt(e));
}

const Action = extern struct { handler: usize = 0, flags: u64 = 0, restorer: usize = 0, mask: u64 = 0 };
const Info = extern struct { signo: i32 = 0, errno: i32 = 0, code: i32 = 0, pad: i32 = 0, pid: i32 = 0, uid: u32 = 0, value: u64 = 0, rest: [12]u64 = @splat(0) };
const Context = extern struct { flags: u64, link: u64, stack: Alt, gregs: [23]u64, fpstate: u64, reserved: [8]u64, mask: u64 };
const Alt = extern struct { sp: usize = 0, flags: i32 = 2, pad: u32 = 0, size: usize = 0 };
const sa_restorer = 0x04000000;
const sa_siginfo = 4;
const sa_onstack = 0x08000000;
const sa_restart = 0x10000000;
const sa_nodefer = 0x40000000;
const sa_resethand = 0x80000000;

const usr1 = 10;
const usr2 = 12;
const pipe_sig = 13;
const alrm = 14;
const term = 15;
const winch = 28;

fn restore() callconv(.naked) noreturn {
    asm volatile (
        \\ movl $15, %%eax
        \\ syscall
    );
}

fn setAction(sig: usize, handler: usize, flags: u64, mask: u64) isize {
    const a: Action = .{ .handler = handler, .flags = flags | sa_restorer, .restorer = @intFromPtr(&restore), .mask = mask };
    return sys(.rt_sigaction, sig, @intFromPtr(&a), 0, 8);
}

fn catches(sig: usize, handler: *const fn (i32, *Info, *Context) callconv(.c) void, flags: u64) !void {
    try testing.expectEqual(@as(isize, 0), setAction(sig, @intFromPtr(handler), flags | sa_siginfo, 0));
}

fn setMask(how: usize, set: u64) u64 {
    var old: u64 = 0;
    _ = sys(.rt_sigprocmask, how, @intFromPtr(&set), @intFromPtr(&old), 8);
    return old;
}

fn bit(sig: usize) u64 {
    return @as(u64, 1) << @intCast(sig - 1);
}

fn sleepMs(n: i64) isize {
    const ts = [2]i64{ @divTrunc(n, 1000), @rem(n, 1000) * std.time.ns_per_ms };
    return sys(.nanosleep, @intFromPtr(&ts), 0, 0, 0);
}

fn me() usize {
    return @intCast(sys(.getpid, 0, 0, 0, 0));
}

fn myTid() usize {
    return @intCast(sys(.gettid, 0, 0, 0, 0));
}

const mode: tardis.Options = .{ .iterations = 60, .mode = .syscalls };

// ----------------------------------------------------------------------
// Against the kernel

const signals = [_]u8{ 1, 8, 10, 12, 13, 14, 15, 17, 23, 28, 34, 35, 40, 64 };

/// Those that do nothing to a process that has said nothing of them.
fn harmless(sig: u8) bool {
    return sig == 17 or sig == 23 or sig == 28;
}

const ops_max = 40;
const logs_max = 96;

const Kind = enum { action, query, mask, kill, tgkill, queue, pending, timedwait, read, sigset, readable, suspended, ppoll, pselect, epoll, broken_pipe, altstack, vector, several };

const Op = struct { kind: Kind, sig: u8, set: u64, flags: u64, choice: u8, value: u32 };

/// What a handler saw.
const Log = extern struct { sig: i32, arg: i32, code: i32, own: u32, value: u64, mask: u64, before: u64, on_alt: u32, stack_flags: i32, op: u32, depth: u32 };

const Result = extern struct { rc: i64, a: u64, b: u64, c: u64 };

const Record = extern struct {
    seed: u64,
    ran: u32,
    logged: u32,
    results: [ops_max]Result,
    logs: [logs_max]Log,
};

fn randomSet(r: std.Random) u64 {
    var set: u64 = 0;
    const share = r.uintLessThan(u8, 4);
    for (signals) |sig| if (r.uintLessThan(u8, 4) < share) {
        set |= bit(sig);
    };
    return set;
}

fn generate(seed: u64, ops: *[ops_max]Op) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    for (ops) |*op| {
        op.* = .{
            .kind = r.enumValue(Kind),
            .sig = signals[r.uintLessThan(usize, signals.len)],
            .set = randomSet(r),
            .flags = 0,
            .choice = r.int(u8),
            .value = r.int(u32),
        };
        // More of what sends.
        if (r.uintLessThan(u8, 3) == 0) op.kind = ([_]Kind{ .kill, .tgkill, .queue })[r.uintLessThan(usize, 3)];
        for ([_]u64{ sa_restart, sa_nodefer, sa_onstack, sa_resethand }) |f| if (r.uintLessThan(u8, 3) == 0) {
            op.flags |= f;
        };
    }
}

/// The sequence being made: what its handlers write to.
var now: struct {
    record: *Record = undefined,
    op: u32 = 0,
    depth: u32 = 0,
    pid: usize = 0,
    alt: [2]usize = .{ 0, 0 },
    /// What a handler for each signal sends in turn.
    sends: [65]u8 = @splat(0),
} = .{};

fn logs(sig: i32, info: *Info, context: *Context) callconv(.c) void {
    const n = now.record.logged;
    now.depth += 1;
    defer now.depth -= 1;
    const here = @intFromPtr(&n);
    if (n < logs_max) {
        now.record.logged += 1;
        var mask: u64 = 0;
        _ = sys(.rt_sigprocmask, 0, 0, @intFromPtr(&mask), 8);
        now.record.logs[n] = .{
            .sig = info.signo,
            .arg = sig,
            .code = info.code,
            .own = @intFromBool(info.pid == @as(i32, @intCast(now.pid))),
            .value = if (info.code == -1) info.value else 0,
            .mask = mask,
            .before = context.mask,
            .on_alt = @intFromBool(here >= now.alt[0] and here < now.alt[1]),
            .stack_flags = context.stack.flags,
            .op = now.op,
            .depth = now.depth,
        };
    }
    // What the frame does not put back would show.
    const ones: @Vector(2, u64) = @splat(~@as(u64, 0));
    asm volatile (""
        :
        : [a] "{xmm0}" (ones),
          [b] "{xmm15}" (ones),
    );
    if (now.depth < 4 and n < logs_max) {
        const next = now.sends[@intCast(sig)];
        if (next != 0 and mayBeSent(next)) _ = sys(.kill, now.pid, next, 0, 0);
    }
}

/// Whether `sig` ends the process: its action is the default one.
fn mayBeSent(sig: u8) bool {
    if (harmless(sig)) return true;
    var a: Action = .{};
    _ = sys(.rt_sigaction, sig, 0, @intFromPtr(&a), 8);
    return a.handler != 0;
}

/// A `kill` of this process, and what it did to the registers around it.
fn killKeepsRegisters(pid: usize, sig: usize) u64 {
    const V = @Vector(2, u64);
    const a: V = .{ 0x1111, 0x2222 };
    const b: V = .{ 0x3333, 0x4444 };
    var x0: V = undefined;
    var x15: V = undefined;
    var r12: u64 = undefined;
    var r9: u64 = undefined;
    var rdx: u64 = undefined;
    const rc = asm volatile ("syscall"
        : [rc] "={rax}" (-> isize),
          [r12] "={r12}" (r12),
          [r9] "={r9}" (r9),
          [rdx] "={rdx}" (rdx),
          [x0] "={xmm0}" (x0),
          [x15] "={xmm15}" (x15),
        : [n] "{rax}" (@as(u64, 62)),
          [pid] "{rdi}" (pid),
          [sig] "{rsi}" (sig),
          [k12] "{r12}" (@as(u64, 0xabcdef)),
          [k9] "{r9}" (@as(u64, 0x999)),
          [kd] "{rdx}" (@as(u64, 0xddd)),
          [k0] "{xmm0}" (a),
          [k15] "{xmm15}" (b),
        : .{ .rcx = true, .r11 = true, .memory = true });
    if (rc != 0) return 1;
    return @as(u64, @intFromBool(@reduce(.Or, x0 != a) or @reduce(.Or, x15 != b))) << 1 | @as(u64, @intFromBool(r12 != 0xabcdef or r9 != 0x999 or rdx != 0xddd)) << 2;
}

fn sequence(ops: []const Op, record: *Record, stack: []align(16) u8) void {
    record.logged = 0;
    now = .{ .record = record, .pid = me(), .alt = .{ @intFromPtr(stack.ptr), @intFromPtr(stack.ptr) + stack.len } };
    for (signals) |sig| _ = setAction(sig, 1, 0, 0);
    _ = setMask(2, 0);
    const no_alt: Alt = .{};
    _ = sys(.sigaltstack, @intFromPtr(&no_alt), 0, 0, 0);
    var fd: isize = -1;
    const nothing: u64 = 0;
    fd = sys(.signalfd4, @bitCast(@as(isize, -1)), @intFromPtr(&nothing), 8, 0o4000);
    const ep = sys(.epoll_create1, 0, 0, 0, 0);
    var event: extern struct { events: u32 align(1), data: u64 align(1) } = .{ .events = 1, .data = 7 };
    _ = sys(.epoll_ctl, @intCast(ep), 1, @intCast(fd), @intFromPtr(&event));
    for (ops, record.results[0..ops.len], 0..) |op, *res, i| {
        now.op = @intCast(i);
        res.* = .{ .rc = 0, .a = 0, .b = 0, .c = 0 };
        step(op, res, @intCast(fd), @intCast(ep), stack);
    }
    _ = setMask(2, ~@as(u64, 0));
    for (signals) |sig| _ = setAction(sig, 1, 0, 0);
    _ = setMask(2, 0);
    _ = sys(.sigaltstack, @intFromPtr(&no_alt), 0, 0, 0);
    _ = sys(.close, @intCast(fd), 0, 0, 0);
    _ = sys(.close, @intCast(ep), 0, 0, 0);
}

fn noteInfo(res: *Result, info: *const Info) void {
    res.a = @as(u32, @bitCast(info.signo)) | @as(u64, @as(u32, @bitCast(info.code))) << 32;
    res.b = if (info.code == -1) info.value else 0;
    res.c = @intFromBool(info.pid == @as(i32, @intCast(now.pid)));
}

fn step(op: Op, res: *Result, fd: usize, ep: usize, stack: []align(16) u8) void {
    switch (op.kind) {
        .action => {
            const what: usize = switch (op.choice % 6) {
                0 => 1,
                1 => if (harmless(op.sig)) 0 else 1,
                else => @intFromPtr(&logs),
            };
            now.sends[op.sig] = if (op.choice & 0x40 != 0) signals[op.value % signals.len] else 0;
            var flags = op.flags | sa_siginfo;
            // It would end the process the second time.
            if (!harmless(op.sig)) flags &= ~@as(u64, sa_resethand);
            res.rc = setAction(op.sig, what, flags, op.set);
        },
        .several => {
            // More than one to see at once: their order.
            const old = setMask(2, ~@as(u64, 0));
            for ([_]u8{ op.sig, 8, signals[op.value % signals.len] }, 0..) |sig, i| {
                if (!mayBeSent(sig)) continue;
                if (op.choice >> @intCast(i) & 1 == 0) _ = sys(.kill, now.pid, sig, 0, 0) else _ = sys(.tgkill, now.pid, myTid(), sig, 0);
            }
            _ = setMask(2, old);
        },
        .query => {
            var a: Action = .{};
            res.rc = sys(.rt_sigaction, op.sig, 0, @intFromPtr(&a), 8);
            res.a = if (a.handler == @intFromPtr(&logs)) 2 else a.handler;
            res.b = a.flags;
            res.c = a.mask;
        },
        .mask => {
            var old: u64 = 0;
            res.rc = sys(.rt_sigprocmask, op.choice % 4, @intFromPtr(&op.set), @intFromPtr(&old), 8);
            res.a = old;
        },
        .kill => if (mayBeSent(op.sig)) {
            res.a = killKeepsRegisters(now.pid, op.sig);
        },
        .tgkill => if (mayBeSent(op.sig)) {
            res.rc = sys(.tgkill, now.pid, myTid(), op.sig, 0);
        },
        .queue => if (mayBeSent(op.sig)) {
            const info: Info = .{ .code = -1, .pid = @intCast(now.pid), .value = op.value };
            res.rc = if (op.choice & 1 == 0) sys(.rt_sigqueueinfo, now.pid, op.sig, @intFromPtr(&info), 0) else sys(.rt_tgsigqueueinfo, now.pid, myTid(), op.sig, @intFromPtr(&info));
        },
        .pending => {
            res.rc = sys(.rt_sigpending, @intFromPtr(&res.a), 8, 0, 0);
        },
        .timedwait => {
            const ts: [2]i64 = .{ 0, 0 };
            var info: Info = .{};
            res.rc = sys(.rt_sigtimedwait, @intFromPtr(&op.set), @intFromPtr(&info), @intFromPtr(&ts), 8);
            if (res.rc > 0) noteInfo(res, &info);
        },
        .read, .vector => {
            var words: [2][32]u32 = @splat(@splat(0));
            const len: usize = switch (op.choice % 5) {
                0 => 100,
                1 => 128,
                else => 256,
            };
            if (op.kind == .read) {
                res.rc = sys(.read, fd, @intFromPtr(&words), len, 0);
            } else {
                const bytes: [*]u8 = @ptrCast(&words);
                const iov = [2][2]usize{ .{ @intFromPtr(bytes), 60 }, .{ @intFromPtr(bytes + 60), len - 60 } };
                res.rc = sys(.readv, fd, @intFromPtr(&iov), 2, 0);
            }
            for (&words) |*w| {
                if (w[3] == now.pid) w[3] = 1; // ssi_pid
            }
            var h: std.hash.Wyhash = .init(0);
            h.update(std.mem.asBytes(&words));
            res.a = h.final();
        },
        .sigset => {
            res.rc = @intFromBool(sys(.signalfd4, fd, @intFromPtr(&op.set), 8, 0) == @as(isize, @intCast(fd)));
        },
        .readable => {
            var p: extern struct { fd: i32, events: u16, revents: u16 } = .{ .fd = @intCast(fd), .events = 5, .revents = 0 };
            res.rc = sys(.poll, @intFromPtr(&p), 1, 0, 0);
            res.a = p.revents;
        },
        .suspended => {
            // Only where one is there for a handler: it would wait.
            var there: u64 = 0;
            _ = sys(.rt_sigpending, @intFromPtr(&there), 8, 0, 0);
            var some = false;
            for (signals) |sig| if (there & ~op.set & bit(sig) != 0) {
                var a: Action = .{};
                _ = sys(.rt_sigaction, sig, 0, @intFromPtr(&a), 8);
                some = some or a.handler > 1;
            };
            if (some) res.rc = sys(.rt_sigsuspend, @intFromPtr(&op.set), 8, 0, 0);
        },
        .ppoll => {
            const ts: [2]i64 = .{ 0, 0 };
            res.rc = sys6(.ppoll, 0, 0, @intFromPtr(&ts), @intFromPtr(&op.set), 8, 0);
        },
        .pselect => {
            const ts: [2]i64 = .{ 0, 0 };
            const data = [2]usize{ @intFromPtr(&op.set), 8 };
            res.rc = sys6(.pselect6, 0, 0, 0, 0, @intFromPtr(&ts), @intFromPtr(&data));
        },
        .epoll => {
            var events: [2][12]u8 = @splat(@splat(0));
            res.rc = sys6(.epoll_pwait, ep, @intFromPtr(&events), 2, 0, @intFromPtr(&op.set), 8);
        },
        .broken_pipe => if (mayBeSent(pipe_sig)) {
            var ends: [2]i32 = undefined;
            _ = sys(.pipe2, @intFromPtr(&ends), 0, 0, 0);
            _ = sys(.close, @intCast(ends[0]), 0, 0, 0);
            res.rc = sys(.write, @intCast(ends[1]), @intFromPtr(&ends), 4, 0);
            _ = sys(.close, @intCast(ends[1]), 0, 0, 0);
        },
        .altstack => {
            var alt: Alt = .{
                .sp = @intFromPtr(stack.ptr),
                .size = if (op.choice % 7 == 0) 100 else stack.len,
                .flags = switch (op.choice % 5) {
                    0 => 2,
                    1 => 1,
                    2 => 5,
                    3 => std.math.minInt(i32), // SS_AUTODISARM
                    else => 0,
                },
            };
            var old: Alt = .{};
            res.rc = sys(.sigaltstack, if (op.choice & 0x80 != 0) 0 else @intFromPtr(&alt), @intFromPtr(&old), 0, 0);
            res.a = @as(u32, @bitCast(old.flags));
            res.b = old.size;
        },
    }
}

const sequences = 1500;
var records: []Record = &.{};
var stack_memory: [128 * 1024]u8 align(16) = undefined;

fn body(env: *Env) !void {
    if (env.iteration >= records.len) return;
    const record = &records[env.iteration];
    var ops: [ops_max]Op = undefined;
    generate(env.seed, &ops);
    record.seed = env.seed;
    sequence(&ops, record, &stack_memory);
    record.ran = 1;
}

test "system-call mode: random sequences of signal calls answer as the Linux kernel answers them" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const bytes = 2 * sequences * @sizeOf(Record);
    // Shared with the child the kernel's side is made in.
    const map = sys6(.mmap, 0, bytes, 3, 0x21, @bitCast(@as(isize, -1)), 0);
    try testing.expect(map > 0);
    defer _ = sys(.munmap, @intCast(map), bytes, 0, 0);
    const all = @as([*]Record, @ptrFromInt(@as(usize, @intCast(map))))[0 .. 2 * sequences];
    records = all[0..sequences];
    const real = all[sequences..];
    try tardis.check(gpa, body, .{
        .iterations = sequences,
        .mode = .syscalls,
        .swarm = false,
        .shrink = false,
        .determinism_check_every = 0,
    });
    const pid: isize = @bitCast(linux.fork());
    if (pid == 0) {
        for (records, real) |*sim, *r| {
            if (sim.ran == 0) continue;
            var ops: [ops_max]Op = undefined;
            generate(sim.seed, &ops);
            r.seed = sim.seed;
            sequence(&ops, r, &stack_memory);
            r.ran = 1;
        }
        linux.exit_group(0);
    }
    var status: u32 = 0;
    _ = sys(.wait4, @intCast(pid), @intFromPtr(&status), 0, 0);
    try testing.expectEqual(0, status);

    var different: usize = 0;
    var handled: usize = 0;
    for (records, real) |*got, *want| {
        try testing.expectEqual(1, got.ran);
        try testing.expectEqual(1, want.ran);
        handled += want.logged;
        var ops: [ops_max]Op = undefined;
        generate(got.seed, &ops);
        const at: ?usize = for (0..ops_max) |i| {
            if (!std.meta.eql(got.results[i], want.results[i])) break i;
        } else null;
        const log_at: ?usize = for (0..@max(got.logged, want.logged)) |i| {
            if (i >= got.logged or i >= want.logged or !std.meta.eql(got.logs[i], want.logs[i])) break i;
        } else null;
        if (at == null and log_at == null) continue;
        different += 1;
        if (different > 3) continue;
        std.debug.print("seed 0x{x}:", .{got.seed});
        if (at) |i| std.debug.print(" call {d}: the kernel gave {any}\n  the simulator {any}\n", .{ i, want.results[i], got.results[i] });
        if (log_at) |i| std.debug.print(" handler {d}: the kernel {any}\n  the simulator {any}\n", .{ i, if (i < want.logged) want.logs[i] else null, if (i < got.logged) got.logs[i] else null });
        const until = @min(at orelse ops_max, if (log_at) |i| (if (i < want.logged) want.logs[i].op else got.logs[i].op) else ops_max);
        for (ops[0..@min(until + 1, ops_max)], 0..) |o, k| std.debug.print("    {d}: {t} sig={d} set=0x{x} flags=0x{x} choice={d} value={d} -> {d} 0x{x}\n", .{ k, o.kind, o.sig, o.set, o.flags, o.choice, o.value, want.results[k].rc, want.results[k].a });
    }
    // It is about handlers: enough of them ran.
    try testing.expect(handled > sequences);
    if (different > 0) {
        std.debug.print("{d} of {d} sequences differ\n", .{ different, sequences });
        return error.SimulatorDisagreesWithKernel;
    }
}

// ----------------------------------------------------------------------
// Waits, timers, threads and processes

fn ok(rc: isize) !usize {
    if (rc < 0) {
        std.debug.print("a call failed: {t}\n", .{@as(linux.E, @fromBackingInt(@intCast(-rc)))});
        return error.CallFailed;
    }
    return @intCast(rc);
}

var count: std.atomic.Value(u32) = .init(0);
var last: Info = .{};
var ran_on: std.atomic.Value(usize) = .init(0);

fn counts(_: i32, info: *Info, _: *Context) callconv(.c) void {
    last = info.*;
    ran_on.store(myTid(), .seq_cst);
    _ = count.fetchAdd(1, .seq_cst);
}

fn begin() void {
    count.store(0, .seq_cst);
    ran_on.store(0, .seq_cst);
    last = .{};
}

fn nowNs() i64 {
    var ts: [2]i64 = undefined;
    _ = sys(.clock_gettime, 1, @intFromPtr(&ts), 0, 0);
    return ts[0] * std.time.ns_per_s + ts[1];
}

fn pipes() ![2]usize {
    var ends: [2]i32 = undefined;
    _ = try ok(sys(.pipe2, @intFromPtr(&ends), 0, 0, 0));
    return .{ @intCast(ends[0]), @intCast(ends[1]) };
}

fn close2(ends: [2]usize) void {
    for (ends) |fd| _ = sys(.close, fd, 0, 0, 0);
}

fn alarms(_: *Env) !void {
    begin();
    try catches(alrm, &counts, 0);
    // A sleep ends early, and says what was left of it.
    try testing.expectEqual(@as(isize, 0), sys(.alarm, 10, 0, 0, 0));
    try testing.expectEqual(@as(isize, 10), sys(.alarm, 2, 0, 0, 0));
    const start = nowNs();
    const ts = [2]i64{ 5, 0 };
    var left = [2]i64{ 0, 0 };
    try testing.expectEqual(errOf(.INTR), sys(.nanosleep, @intFromPtr(&ts), @intFromPtr(&left), 0, 0));
    try testing.expectEqual(1, count.load(.seq_cst));
    try testing.expectEqual(0x80, last.code); // SI_KERNEL
    const slept = nowNs() - start;
    try testing.expect(slept >= 2 * std.time.ns_per_s and slept < 3 * std.time.ns_per_s);
    const whole = slept + left[0] * std.time.ns_per_s + left[1];
    try testing.expect(whole >= 5 * std.time.ns_per_s and whole < 5 * std.time.ns_per_s + std.time.ns_per_ms);
    try testing.expectEqual(@as(isize, 0), sys(.alarm, 0, 0, 0, 0));
    // Every 10 ms, three times.
    var every = [4]i64{ 0, 10_000, 0, 10_000 };
    _ = try ok(sys(.setitimer, 0, @intFromPtr(&every), 0, 0));
    for (0..3) |_| try testing.expectEqual(errOf(.INTR), sleepMs(1000));
    try testing.expectEqual(4, count.load(.seq_cst));
    var old: [4]i64 = undefined;
    every = @splat(0);
    _ = try ok(sys(.setitimer, 0, @intFromPtr(&every), @intFromPtr(&old), 0));
    try testing.expectEqual(10_000, old[1]);
    try testing.expect(old[2] == 0 and old[3] > 0 and old[3] <= 10_000);
    try testing.expectEqual(@as(isize, 0), sleepMs(50));
    try testing.expectEqual(4, count.load(.seq_cst));
}

test "system-call mode: alarm and setitimer end a sleep, in virtual time" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, alarms, mode);
}

fn posixTimers(_: *Env) !void {
    begin();
    try catches(40, &counts, 0);
    const Event = extern struct { value: u64, signo: i32, notify: i32, rest: [12]u32 = @splat(0) };
    const event: Event = .{ .value = 0xfeed, .signo = 40, .notify = 0 };
    var ids: [2]i32 = undefined;
    for (&ids) |*id| _ = try ok(sys(.timer_create, 1, @intFromPtr(&event), @intFromPtr(id), 0));
    try testing.expect(ids[0] != ids[1]);
    const id: usize = @intCast(ids[0]);
    const every = [4]i64{ 0, 10 * std.time.ns_per_ms, 0, 5 * std.time.ns_per_ms };
    _ = try ok(sys(.timer_settime, id, 0, @intFromPtr(&every), 0));
    try testing.expectEqual(errOf(.INTR), sleepMs(1000));
    try testing.expectEqual(-2, last.code); // SI_TIMER
    try testing.expectEqual(0xfeed, last.value);
    try testing.expectEqual(ids[0], last.pid);
    // Blocked for a while: one signal, which says how many were missed.
    const old = setMask(0, bit(40));
    try testing.expectEqual(@as(isize, 0), sleepMs(38));
    _ = setMask(2, old);
    try testing.expectEqual(2, count.load(.seq_cst));
    try testing.expect(last.uid >= 2 and last.uid <= 3);
    try testing.expectEqual(@as(isize, last.uid), sys(.timer_getoverrun, id, 0, 0, 0));
    var left: [4]i64 = undefined;
    _ = try ok(sys(.timer_gettime, id, @intFromPtr(&left), 0, 0));
    try testing.expectEqual(every[1], left[1]);
    try testing.expect(left[3] > 0 and left[3] <= every[1]);
    _ = try ok(sys(.timer_delete, id, 0, 0, 0));
    try testing.expectEqual(errOf(.INVAL), sys(.timer_gettime, id, @intFromPtr(&left), 0, 0));
    try testing.expectEqual(@as(isize, 0), sleepMs(50));
    try testing.expectEqual(2, count.load(.seq_cst));
}

test "system-call mode: timer_create sends its signal with its value, and counts the expiries nobody saw" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, posixTimers, mode);
}

/// Sends `sig` to thread `tid` of this process (0: to the process) after a
/// while.
fn signalsLater(tid: usize, sig: usize, after_ms: i64) void {
    _ = sleepMs(after_ms);
    if (tid == 0) _ = sys(.kill, me(), sig, 0, 0) else _ = sys(.tgkill, me(), tid, sig, 0);
}

fn writesLater(fd: usize, after_ms: i64) void {
    _ = sleepMs(after_ms);
    _ = sys(.write, fd, @intFromPtr("x"), 1, 0);
}

fn interruptedReads(_: *Env) !void {
    const ends = try pipes();
    defer close2(ends);
    var byte: u8 = 0;
    for ([_]bool{ false, true }) |restart| {
        begin();
        try catches(usr1, &counts, if (restart) sa_restart else 0);
        const signals_ = try std.Thread.spawn(.{}, signalsLater, .{ 0, usr1, 5 });
        const writes = try std.Thread.spawn(.{}, writesLater, .{ ends[1], 20 });
        const start = nowNs();
        const rc = sys(.read, ends[0], @intFromPtr(&byte), 1, 0);
        const took = nowNs() - start;
        try testing.expectEqual(1, count.load(.seq_cst));
        try testing.expectEqual(if (restart) @as(isize, 1) else errOf(.INTR), rc);
        try testing.expect((took >= 20 * std.time.ns_per_ms) == restart);
        if (!restart) try testing.expectEqual(@as(isize, 1), sys(.read, ends[0], @intFromPtr(&byte), 1, 0));
        signals_.join();
        writes.join();
    }
    // `poll` is never made again.
    begin();
    const t = try std.Thread.spawn(.{}, signalsLater, .{ 0, usr1, 5 });
    var p: extern struct { fd: i32, events: u16, revents: u16 } = .{ .fd = @intCast(ends[0]), .events = 1, .revents = 0 };
    try testing.expectEqual(errOf(.INTR), sys(.poll, @intFromPtr(&p), 1, @bitCast(@as(isize, -1)), 0));
    try testing.expectEqual(1, count.load(.seq_cst));
    t.join();
}

test "system-call mode: a signal ends a wait with EINTR, or it goes on with SA_RESTART" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, interruptedReads, mode);
}

/// A thread that waits for the signals the others block: how a server
/// with threads handles them.
fn waitsForSignals(got: *std.atomic.Value(u32), done: *std.atomic.Value(u32)) void {
    const wanted = bit(usr1) | bit(term);
    while (true) {
        var info: Info = .{};
        const sig = sys(.rt_sigtimedwait, @intFromPtr(&wanted), @intFromPtr(&info), 0, 8);
        if (sig == term) break;
        if (sig == usr1) _ = got.fetchAdd(1, .seq_cst);
    }
    done.store(1, .seq_cst);
}

fn tellsItsNumber(tid: *std.atomic.Value(usize), end: *std.atomic.Value(u32)) void {
    tid.store(myTid(), .seq_cst);
    while (end.load(.seq_cst) == 0) _ = sleepMs(3);
}

fn threadsAndSignals(_: *Env) !void {
    begin();
    const old = setMask(0, bit(usr1) | bit(term));
    var got: std.atomic.Value(u32) = .init(0);
    var done: std.atomic.Value(u32) = .init(0);
    const waits = try std.Thread.spawn(.{}, waitsForSignals, .{ &got, &done });
    for (0..5) |_| {
        _ = try ok(sys(.kill, me(), usr1, 0, 0));
        _ = sleepMs(1);
    }
    try testing.expectEqual(5, got.load(.seq_cst));
    _ = try ok(sys(.kill, me(), term, 0, 0));
    waits.join();
    try testing.expectEqual(1, done.load(.seq_cst));

    // One for a thread runs its handler there; one for the process, on
    // one that does not block it: not this thread.
    try catches(usr2, &counts, 0);
    _ = setMask(0, bit(usr2));
    var end: std.atomic.Value(u32) = .init(0);
    var tid: std.atomic.Value(usize) = .init(0);
    _ = setMask(2, old);
    const other = try std.Thread.spawn(.{}, tellsItsNumber, .{ &tid, &end });
    _ = setMask(0, bit(usr2));
    while (tid.load(.seq_cst) == 0) _ = sleepMs(1);
    for (1..3) |n| {
        if (n == 1) _ = try ok(sys(.tgkill, me(), tid.load(.seq_cst), usr2, 0)) else _ = try ok(sys(.kill, me(), usr2, 0, 0));
        _ = sleepMs(10);
        try testing.expectEqual(n, count.load(.seq_cst));
        try testing.expectEqual(tid.load(.seq_cst), ran_on.load(.seq_cst));
    }
    end.store(1, .seq_cst);
    other.join();
    _ = setMask(2, old);
    try testing.expectEqual(errOf(.SRCH), sys(.tgkill, me(), tid.load(.seq_cst), usr2, 0));
}

test "system-call mode: a thread waits for the signals of its process, and each runs a handler of its own" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, threadsAndSignals, mode);
}

fn suspends(_: *Env) !void {
    begin();
    try catches(usr1, &counts, 0);
    const old = setMask(0, bit(usr1));
    const t = try std.Thread.spawn(.{}, signalsLater, .{ myTid(), usr1, 5 });
    // The classic: blocked but for the moment it waits.
    while (count.load(.seq_cst) == 0) {
        const none: u64 = 0;
        try testing.expectEqual(errOf(.INTR), sys(.rt_sigsuspend, @intFromPtr(&none), 8, 0, 0));
    }
    try testing.expectEqual(old | bit(usr1), setMask(2, old));
    t.join();
    // `pause`.
    const u = try std.Thread.spawn(.{}, signalsLater, .{ myTid(), usr1, 5 });
    try testing.expectEqual(errOf(.INTR), sys(.pause, 0, 0, 0, 0));
    u.join();
    try testing.expectEqual(2, count.load(.seq_cst));

    // Through a descriptor, in an epoll set.
    _ = setMask(0, bit(term));
    const set: u64 = bit(term);
    const fd = try ok(sys(.signalfd4, @bitCast(@as(isize, -1)), @intFromPtr(&set), 8, 0));
    const ep = try ok(sys(.epoll_create1, 0, 0, 0, 0));
    defer close2(.{ fd, ep });
    var event: extern struct { events: u32 align(1), data: u64 align(1) } = .{ .events = 1, .data = 7 };
    _ = try ok(sys(.epoll_ctl, ep, 1, fd, @intFromPtr(&event)));
    for (0..2) |i| {
        const v = try std.Thread.spawn(.{}, signalsLater, .{ 0, term, 5 });
        if (i == 0) try testing.expectEqual(@as(isize, 1), sys(.epoll_wait, ep, @intFromPtr(&event), 1, @bitCast(@as(isize, -1))));
        var info: [32]u32 = undefined;
        try testing.expectEqual(@as(isize, 128), sys(.read, fd, @intFromPtr(&info), 128, 0));
        try testing.expectEqual(term, info[0]);
        v.join();
    }
    _ = setMask(2, old);
}

test "system-call mode: sigsuspend, pause and signalfd wait for a signal" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, suspends, mode);
}

var flag: std.atomic.Value(u32) = .init(0);

fn raisesFlag(_: i32, _: *Info, _: *Context) callconv(.c) void {
    flag.store(1, .seq_cst);
}

fn spinsForAlarm(_: *Env) !void {
    flag.store(0, .seq_cst);
    try catches(alrm, &raisesFlag, 0);
    const start = nowNs();
    _ = try ok(sys(.alarm, 1, 0, 0, 0));
    while (flag.load(.acquire) == 0) std.atomic.spinLoopHint();
    try testing.expect(nowNs() - start >= std.time.ns_per_s);
}

test "system-call mode: a loop that waits for a flag its handler sets ends" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, spinsForAlarm, .{ .iterations = 5, .mode = .syscalls });
}

fn changesAnswer(_: i32, _: *Info, context: *Context) callconv(.c) void {
    context.gregs[13] = 77; // rax
    context.mask |= bit(winch);
}

fn changesFrame(_: *Env) !void {
    const old = setMask(1, 0);
    try catches(usr1, &changesAnswer, 0);
    try testing.expectEqual(@as(isize, 77), sys(.kill, me(), usr1, 0, 0));
    try testing.expectEqual(old | bit(winch), setMask(2, old));
}

test "system-call mode: a handler changes what its thread goes on with" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, changesFrame, .{ .iterations = 5, .mode = .syscalls });
}

const Child = struct {
    pid: std.atomic.Value(u32) = .init(0),
    ticks: std.atomic.Value(u32) = .init(0),
    clean: std.atomic.Value(u32) = .init(0),
};

fn works(_: *Env, c: *Child, graceful: bool) !void {
    if (graceful) try catches(term, &raisesFlag, 0);
    c.pid.store(@intCast(me()), .seq_cst);
    while (!graceful or flag.load(.seq_cst) == 0) {
        _ = sleepMs(1);
        _ = c.ticks.fetchAdd(1, .seq_cst);
    }
    c.clean.store(1, .seq_cst);
}

fn processes(env: *Env) !void {
    for ([_]bool{ true, false }) |graceful| for ([_]bool{ true, false }) |outside| {
        flag.store(0, .seq_cst);
        var c: Child = .{};
        const p = try env.spawnProcess(0, works, .{ env, &c, graceful });
        while (c.ticks.load(.seq_cst) < 3) _ = sleepMs(1);
        const pid = c.pid.load(.seq_cst);
        try testing.expect(pid != me());
        _ = try ok(sys(.kill, pid, 0, 0, 0));
        // Stopped, it does nothing.
        _ = try ok(sys(.kill, pid, 19, 0, 0));
        _ = sleepMs(2);
        const at = c.ticks.load(.seq_cst);
        _ = sleepMs(20);
        try testing.expectEqual(at, c.ticks.load(.seq_cst));
        _ = try ok(sys(.kill, pid, 18, 0, 0));
        _ = sleepMs(20);
        try testing.expect(c.ticks.load(.seq_cst) > at);
        if (outside) try testing.expect(env.signalProcess(p, .TERM)) else _ = try ok(sys(.kill, pid, term, 0, 0));
        _ = sleepMs(20);
        try testing.expect(!env.processAlive(p));
        try testing.expectEqual(@intFromBool(graceful), c.clean.load(.seq_cst));
        try testing.expectEqual(errOf(.SRCH), sys(.kill, pid, 0, 0, 0));
    };
}

test "system-call mode: a process stops, goes on and ends by the signals another sends it, or the test" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, processes, mode);
}

fn readsSomeAndCloses(fd: usize) void {
    var buf: [8192]u8 = undefined;
    _ = sleepMs(5);
    _ = sys(.read, fd, @intFromPtr(&buf), buf.len, 0);
    _ = sleepMs(5);
    _ = sys(.close, fd, 0, 0, 0);
}

fn losesReader(_: *Env) !void {
    begin();
    try catches(13, &counts, 0);
    const ends = try pipes();
    const t = try std.Thread.spawn(.{}, readsSomeAndCloses, .{ends[0]});
    const bytes: [100 * 1024]u8 = @splat(1);
    try testing.expectEqual(@as(isize, 72 * 1024), sys(.write, ends[1], @intFromPtr(&bytes), bytes.len, 0));
    try testing.expectEqual(1, count.load(.seq_cst));
    try testing.expectEqual(13, last.signo);
    try testing.expectEqual(errOf(.PIPE), sys(.write, ends[1], @intFromPtr(&bytes), 1, 0));
    try testing.expectEqual(2, count.load(.seq_cst));
    t.join();
    _ = sys(.close, ends[1], 0, 0, 0);
}

test "system-call mode: a pipe that loses its reader in the middle of a write raises SIGPIPE" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, losesReader, mode);
}

/// The program's own handler for a breakpoint, and the one that steps
/// threads, which it must not see.
fn asksForTrap(_: *Env) !void {
    var was: Action = undefined;
    try testing.expectEqual(@as(isize, 0), sys(.rt_sigaction, 5, 0, @intFromPtr(&was), 8));
    const before = was.handler;
    try catches(5, &counts, 0);
    try testing.expectEqual(@as(isize, 0), sys(.rt_sigaction, 5, 0, @intFromPtr(&was), 8));
    try testing.expectEqual(@intFromPtr(&counts), was.handler);
    was.handler = before;
    try testing.expectEqual(@as(isize, 0), sys(.rt_sigaction, 5, @intFromPtr(&was), 0, 8));
    // Threads are still stepped: nothing else ends this loop.
    flag.store(0, .seq_cst);
    const t = try std.Thread.spawn(.{}, setsFlag, .{});
    while (flag.load(.acquire) == 0) std.atomic.spinLoopHint();
    t.join();
}

fn setsFlag() void {
    _ = sleepMs(1);
    flag.store(1, .seq_cst);
}

test "system-call mode: a program's action for SIGTRAP does not stop its threads from being stepped" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, asksForTrap, mode);
}

/// Loads of what is right below the stack pointer, the red zone, after a
/// handler ran.
fn killKeepsRedZone(pid: usize, sig: usize) bool {
    var got: u64 = undefined;
    asm volatile (
        \\ movq %%r9, -8(%%rsp)
        \\ movq %%r9, -128(%%rsp)
        \\ syscall
        \\ movq -8(%%rsp), %%r8
        \\ addq -128(%%rsp), %%r8
        : [got] "={r8}" (got),
        : [n] "{rax}" (@as(u64, 62)),
          [pid] "{rdi}" (pid),
          [sig] "{rsi}" (sig),
          [k9] "{r9}" (@as(u64, 0x999)),
        : .{ .rcx = true, .r11 = true, .memory = true });
    return got == 2 * 0x999;
}

var alt_seen: Alt = .{};

fn looksAtAlt(_: i32, _: *Info, _: *Context) callconv(.c) void {
    _ = sys(.sigaltstack, 0, @intFromPtr(&alt_seen), 0, 0);
    _ = count.fetchAdd(1, .seq_cst);
}

fn frames(_: *Env) !void {
    begin();
    try catches(usr1, &counts, 0);
    try testing.expect(killKeepsRedZone(me(), usr1));
    try testing.expectEqual(1, count.load(.seq_cst));

    // SS_AUTODISARM: none while the handler is on it, and back after.
    var stack: [32 * 1024]u8 align(16) = undefined;
    const disarm: i32 = @bitCast(@as(u32, 1 << 31));
    for ([_]i32{ 0, disarm }) |flags| {
        const alt: Alt = .{ .sp = @intFromPtr(&stack), .flags = flags, .size = stack.len };
        try testing.expectEqual(@as(isize, 0), sys(.sigaltstack, @intFromPtr(&alt), 0, 0, 0));
        try catches(usr2, &looksAtAlt, sa_onstack);
        _ = try ok(sys(.kill, me(), usr2, 0, 0));
        try testing.expectEqual(@as(i32, if (flags == 0) 1 else 2), alt_seen.flags & 3);
        var after: Alt = .{};
        _ = sys(.sigaltstack, 0, @intFromPtr(&after), 0, 0);
        try testing.expectEqual(alt, after);
    }
    const none: Alt = .{};
    _ = sys(.sigaltstack, @intFromPtr(&none), 0, 0, 0);
}

test "system-call mode: a handler leaves the red zone alone, and its stack is taken away with SS_AUTODISARM" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, frames, .{ .iterations = 5, .mode = .syscalls });
}

fn ignoredOnes(_: *Env) !void {
    begin();
    // Waiting when it is ignored: gone, though a handler comes later.
    const old = setMask(0, bit(usr1));
    try catches(usr1, &counts, 0);
    _ = try ok(sys(.kill, me(), usr1, 0, 0));
    _ = setAction(usr1, 1, 0, 0);
    try catches(usr1, &counts, 0);
    _ = setMask(2, old);
    try testing.expectEqual(0, count.load(.seq_cst));

    // Ignored when it is sent, to a thread that does not block it and is
    // asleep: gone too.
    var tid: std.atomic.Value(usize) = .init(0);
    var end: std.atomic.Value(u32) = .init(0);
    const t = try std.Thread.spawn(.{}, tellsItsNumber, .{ &tid, &end });
    while (tid.load(.seq_cst) == 0) _ = sleepMs(1);
    _ = setAction(usr1, 1, 0, 0);
    _ = try ok(sys(.tgkill, me(), tid.load(.seq_cst), usr1, 0));
    try catches(usr1, &counts, 0);
    _ = sleepMs(20);
    try testing.expectEqual(0, count.load(.seq_cst));
    end.store(1, .seq_cst);
    t.join();
}

test "system-call mode: a signal ignored when it is sent, or while it waits, is gone" {
    if (!supported or !tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, ignoredOnes, mode);
}

fn handlesCont(_: *Env, c: *Child) !void {
    try catches(18, &counts, 0);
    c.pid.store(@intCast(me()), .seq_cst);
    while (true) {
        _ = sleepMs(1);
        _ = c.ticks.fetchAdd(1, .seq_cst);
    }
}

fn endsWithTimer(_: *Env) !void {
    // Its end lets go of what it held.
    const fd: usize = @intCast(try ok(sys(.open, @intFromPtr("/held"), 0o102, 0o600, 0)));
    _ = try ok(sys(.flock, fd, 2, 0, 0));
    _ = try ok(sys(.alarm, 1000, 0, 0, 0));
}

fn goesOnAndEnds(env: *Env) !void {
    begin();
    var c: Child = .{};
    const p = try env.spawnProcess(0, handlesCont, .{ env, &c });
    while (c.ticks.load(.seq_cst) < 3) _ = sleepMs(1);
    const pid = c.pid.load(.seq_cst);
    _ = try ok(sys(.kill, pid, 19, 0, 0));
    _ = sleepMs(5);
    const at = c.ticks.load(.seq_cst);
    // It has a handler, and goes on all the same.
    _ = try ok(sys(.kill, pid, 18, 0, 0));
    _ = sleepMs(20);
    try testing.expect(c.ticks.load(.seq_cst) > at);
    try testing.expectEqual(1, count.load(.seq_cst));
    env.killProcess(p);

    // A timer still to come keeps no process alive.
    const q = try env.spawnProcess(0, endsWithTimer, .{env});
    _ = sleepMs(20);
    try testing.expect(!env.processAlive(q));
    const fd: usize = @intCast(try ok(sys(.open, @intFromPtr("/held"), 0o102, 0o600, 0)));
    _ = try ok(sys(.flock, fd, 2 | 4, 0, 0));
    _ = try ok(sys(.close, fd, 0, 0, 0));
}

test "system-call mode: CONT lets a process go on that handles it, and a timer does not outlive its process" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, goesOnAndEnds, mode);
}

// ----------------------------------------------------------------------
// Found by review

fn alarmIn(ms: i64) !void {
    const when = [4]i64{ 0, 0, 0, ms * 1000 };
    _ = try ok(sys(.setitimer, 0, @intFromPtr(&when), 0, 0));
}

fn futexWait(at: *const u32, ms: ?i64) isize {
    const ts = [2]i64{ 0, (ms orelse 0) * std.time.ns_per_ms };
    return sys(.futex, @intFromPtr(at), 128, 0, if (ms != null) @intFromPtr(&ts) else 0);
}

/// Not one that ended for nothing.
fn futexWaits(at: *const u32, ms: ?i64) isize {
    while (true) {
        const rc = futexWait(at, ms);
        if (rc != 0) return rc;
    }
}

var the_word: std.atomic.Value(u32) = .init(0);

fn setsWord(_: i32, _: *Info, _: *Context) callconv(.c) void {
    the_word.store(1, .seq_cst);
    _ = sys(.futex, @intFromPtr(&the_word), 129, 1, 0);
}

fn futexes(env: *Env) !void {
    _ = env;
    for ([_]u64{ 0, sa_restart }) |flags| {
        begin();
        try catches(alrm, &counts, flags);
        var zero: u32 = 0;
        // With a limit it is never made again.
        const start = nowNs();
        try alarmIn(50);
        try testing.expectEqual(errOf(.INTR), futexWaits(&zero, 200));
        const took = nowNs() - start;
        try testing.expect(took >= 50 * std.time.ns_per_ms and took < 60 * std.time.ns_per_ms);
        try testing.expectEqual(1, count.load(.seq_cst));
    }
    // Only the handler ends this one.
    the_word.store(0, .seq_cst);
    try catches(alrm, &setsWord, sa_restart);
    try alarmIn(50);
    try testing.expectEqual(errOf(.AGAIN), futexWaits(&the_word.raw, null));
    the_word.store(0, .seq_cst);
    try catches(alrm, &setsWord, 0);
    try alarmIn(50);
    try testing.expectEqual(errOf(.INTR), futexWaits(&the_word.raw, null));
}

test "system-call mode: a signal ends a futex's wait" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, futexes, mode);
}

const Server = struct {
    ready: bool = false,
    ended_at: i64 = -1,
    slept: i64 = 0,

    fn run(env: *Env, c: *Server) !void {
        try catches(term, &counts, 0);
        try catches(usr1, &counts, 0);
        c.ready = true;
        while (count.load(.seq_cst) == 0) try env.io.sleep(.fromMilliseconds(1), .awake);
        c.ended_at = nowNs();
        // A sleep runs the handler and goes on for its whole time.
        c.ready = false;
        try env.io.sleep(.fromSeconds(1), .awake);
        c.slept = nowNs() - c.ended_at;
    }
};

fn servers(env: *Env) !void {
    begin();
    var c: Server = .{};
    const p = try env.spawnProcess(0, Server.run, .{ env, &c });
    while (!c.ready) try env.io.sleep(.fromMilliseconds(1), .awake);
    const sent = nowNs();
    try testing.expect(env.signalProcess(p, .TERM));
    while (c.ready) try env.io.sleep(.fromMilliseconds(1), .awake);
    try testing.expect(c.ended_at - sent <= 10 * std.time.ns_per_ms);
    try env.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(1, count.load(.seq_cst));
    try testing.expect(env.signalProcess(p, .USR1));
    try env.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(2, count.load(.seq_cst));
    while (env.processAlive(p)) try env.io.sleep(.fromMilliseconds(50), .awake);
    try testing.expect(c.slept >= std.time.ns_per_s and c.slept < std.time.ns_per_s + 100 * std.time.ns_per_ms);
}

test "system-call mode: a program that waits through std.Io has its handler run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, servers, mode);
}

fn waitsInHandler(_: i32, _: *Info, _: *Context) callconv(.c) void {
    _ = sleepMs(1);
    _ = count.fetchAdd(1, .seq_cst);
}

fn timedWait(env: *Env) !void {
    begin();
    try catches(alrm, &waitsInHandler, 0);
    // `Event.waitTimeout` would end with the signal: as on Linux, it takes
    // whatever ends its futex's wait for the timeout.
    var mutex: std.Io.Mutex = .init;
    var condition: std.Io.Condition = .init;
    try mutex.lock(env.io);
    defer mutex.unlock(env.io);
    try alarmIn(50);
    const start = nowNs();
    try testing.expectError(error.Timeout, condition.waitTimeout(env.io, &mutex, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }));
    try testing.expect(nowNs() - start >= 200 * std.time.ns_per_ms);
    try testing.expectEqual(1, count.load(.seq_cst));
}

test "system-call mode: a handler's own waits do not end the one it runs in" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timedWait, mode);
}

fn asksForUsr1(_: *Env) !void {
    try catches(usr1, &counts, 0);
}

fn many(env: *Env) !void {
    for (0..40) |n| try env.spawnOn(@intCast(n), asksForUsr1, .{env});
    _ = sleepMs(5);
}

test "system-call mode: the kernel is never asked for a program's handler" {
    // The security layer watches 32 nodes and refuses a check with more.
    if (tardis.security_by_default) return error.SkipZigTest;
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 40;
    o.iterations = 5;
    try tardis.check(gpa, many, o);
    var a: Action = .{};
    _ = try ok(sys(.rt_sigaction, usr1, 0, @intFromPtr(&a), 8));
    try testing.expectEqual(0, a.handler);
}

fn listens(env: *Env) !void {
    var address: std.Io.net.IpAddress = .{ .ip4 = .unspecified(4000) };
    var server = try address.listen(env.io, .{});
    while (true) {
        const stream = try server.accept(env.io);
        var byte: [1]u8 = undefined;
        var reader = stream.reader(env.io, &byte);
        _ = reader.interface.takeByte() catch 0;
        stream.close(env.io);
    }
}

fn interruptedConnect(comptime how: enum { polls, again, restarts }) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            begin();
            try env.spawnOn(1, listens, .{env});
            _ = sleepMs(5);
            env.partition(0, 1);
            try catches(alrm, &counts, if (how == .restarts) sa_restart else 0);
            const fd = try ok(sys(.socket, 2, 1, 0, 0));
            const to: extern struct { family: u16 = 2, port: u16 = std.mem.nativeToBig(u16, 4000), address: [4]u8 = .{ 10, 0, 0, 2 }, zero: u64 = 0 } = .{};
            try alarmIn(20);
            if (how == .restarts) {
                var t = try env.io.concurrent(healsLater, .{env});
                _ = try ok(sys(.connect, fd, @intFromPtr(&to), 16, 0));
                t.await(env.io);
            } else {
                try testing.expectEqual(errOf(.INTR), sys(.connect, fd, @intFromPtr(&to), 16, 0));
                // What goes on is no thread of the process.
                const old = setMask(0, bit(alrm));
                _ = try ok(sys(.kill, me(), alrm, 0, 0));
                _ = sleepMs(5);
                try testing.expectEqual(1, count.load(.seq_cst));
                try catches(alrm, &counts, 0);
                _ = setAction(alrm, 1, 0, 0); // ignored: gone
                _ = setMask(2, old);
                env.healAll();
                if (how == .again) {
                    _ = try ok(sys(.connect, fd, @intFromPtr(&to), 16, 0));
                } else {
                    var p: extern struct { fd: i32, events: u16, revents: u16 } = .{ .fd = @intCast(fd), .events = 4, .revents = 0 };
                    try testing.expectEqual(@as(isize, 1), sys(.poll, @intFromPtr(&p), 1, 5000, 0));
                    try testing.expectEqual(4, p.revents);
                }
            }
            try testing.expectEqual(1, count.load(.seq_cst));
            try testing.expectEqual(@as(isize, 1), sys(.write, fd, @intFromPtr("x"), 1, 0));
            _ = try ok(sys(.close, fd, 0, 0, 0));
        }
    }.run;
}

fn healsLater(env: *Env) void {
    _ = sleepMs(50);
    env.healAll();
}

test "system-call mode: a connect a signal interrupts goes on without the call" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.nodes = 2;
    try tardis.check(gpa, interruptedConnect(.polls), o);
    try tardis.check(gpa, interruptedConnect(.again), o);
    try tardis.check(gpa, interruptedConnect(.restarts), o);
}

var other_at: i64 = 0;
var first_until: i64 = 0;

fn staysAWhile(_: i32, _: *Info, _: *Context) callconv(.c) void {
    _ = sleepMs(300);
    first_until = nowNs();
}

fn notesTime(_: i32, _: *Info, _: *Context) callconv(.c) void {
    other_at = nowNs();
}

fn sleepsTwice(ms: i64) void {
    _ = sleepMs(ms);
    _ = sleepMs(ms);
}

/// The thread one was to go to blocks it, or ends: another takes it.
fn handsOver(comptime how: enum { handler, suspends, ends }) fn (*Env) anyerror!void {
    return struct {
        var first_tid: std.atomic.Value(usize) = .init(0);

        fn run(_: *Env) !void {
            other_at = 0;
            first_until = 0;
            first_tid.store(0, .seq_cst);
            try catches(usr2, &notesTime, 0);
            _ = try ok(setAction(usr1, @intFromPtr(&staysAWhile), 0, bit(usr2)));
            const first = try std.Thread.spawn(.{}, takesPart, .{});
            defer first.join();
            const other = try std.Thread.spawn(.{}, sleepsTwice, .{400});
            defer other.join();
            _ = setMask(0, bit(usr1) | bit(usr2));
            defer _ = setMask(1, bit(usr1) | bit(usr2));
            _ = sleepMs(20);
            const start = nowNs();
            const tid = first_tid.load(.seq_cst);
            _ = try ok(sys(.kill, me(), usr2, 0, 0));
            // The lower number comes first, if both wait.
            if (how == .handler) _ = try ok(sys(.tkill, tid, usr1, 0, 0));
            _ = sleepMs(100);
            const at = other_at;
            if (how == .suspends) _ = try ok(sys(.tkill, tid, usr1, 0, 0));
            try testing.expect(at >= start and at - start < 50 * std.time.ns_per_ms);
        }

        fn takesPart() void {
            first_tid.store(myTid(), .seq_cst);
            _ = sleepMs(20);
            const all = ~bit(usr1);
            switch (how) {
                .handler => _ = sleepMs(200),
                .suspends => _ = sys(.rt_sigsuspend, @intFromPtr(&all), 8, 0, 0),
                .ends => {},
            }
        }
    }.run;
}

test "system-call mode: a signal is another thread's once the one it was for blocks it" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, handsOver(.handler), mode);
    try tardis.check(gpa, handsOver(.suspends), mode);
    try tardis.check(gpa, handsOver(.ends), mode);
}

fn timerAfterCrash(env: *Env) !void {
    begin();
    try catches(alrm, &counts, 0);
    _ = try ok(sys(.alarm, 2, 0, 0, 0));
    env.crashNode(0, .process_crash);
    // The body's own process lived on, and what it had set with it.
    try testing.expectEqual(errOf(.INTR), sleepMs(5000));
    _ = try ok(sys(.alarm, 1, 0, 0, 0));
    try testing.expectEqual(errOf(.INTR), sleepMs(5000));
    try testing.expectEqual(2, count.load(.seq_cst));
}

test "system-call mode: a crash of the body's node leaves the body its timers" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, timerAfterCrash, mode);
}

fn exitsWithSeven(_: *tardis.Process) !u8 {
    return 7;
}

fn childrenEnd(env: *Env) !void {
    begin();
    try env.registerProgram("seven", exitsWithSeven);
    try catches(17, &counts, 0);
    var child = try std.process.spawn(env.io, .{ .argv = &.{"seven"} });
    const pid = child.id.?;
    try testing.expectEqual(7, (try child.wait(env.io)).exited);
    _ = sleepMs(1);
    try testing.expectEqual(1, count.load(.seq_cst));
    try testing.expectEqual(1, last.code); // CLD_EXITED
    try testing.expectEqual(pid, last.pid);
    try testing.expectEqual(7, last.value);
    // Asked of `Env`, after a `sigaction` for something else.
    _ = try ok(setAction(17, 0, 0, 0));
    env.catchSignal(.CHLD);
    child = try std.process.spawn(env.io, .{ .argv = &.{"seven"} });
    _ = try child.wait(env.io);
    try testing.expectEqual(tardis.Signal.CHLD, try env.waitSignal());
}

test "system-call mode: a parent hears of its child's end, and how it ended" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, childrenEnd, mode);
}

fn vanishes(env: *Env) !void {
    const T = struct {
        fn sends() void {
            _ = sleepMs(50);
            _ = setMask(0, bit(usr1));
            _ = sys(.kill, me(), usr1, 0, 0);
            _ = setAction(usr1, 1, 0, 0);
        }
    };
    for ([_]enum { sleep, poll, futex }{ .sleep, .poll, .futex }) |how| {
        try catches(usr1, &counts, 0);
        var t = try env.io.concurrent(T.sends, .{});
        const start = nowNs();
        var zero: u32 = 0;
        const rc = switch (how) {
            .sleep => sleepMs(100),
            .poll => sys(.poll, 0, 0, 100, 0),
            .futex => futexWait(&zero, 100),
        };
        const took = nowNs() - start;
        t.await(env.io);
        // Seen before it was ignored, or never; a futex may wake for
        // nothing.
        if (rc == errOf(.INTR) or (how == .futex and rc == 0)) continue;
        try testing.expect(took >= 100 * std.time.ns_per_ms and took < 110 * std.time.ns_per_ms);
    }
}

test "system-call mode: a wait whose signal comes to nothing goes on for what was left" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, vanishes, mode);
}

var library_said: bool = false;

fn libraryHandler(env: *Env) !void {
    begin();
    // As a C library does: once in the life of the test.
    if (!library_said) try catches(33, &counts, 0);
    library_said = true;
    const p = try env.spawnProcess(0, struct {
        fn run(_: *Env) !void {
            _ = sleepMs(20);
        }
    }.run, .{env});
    _ = p;
    _ = try ok(sys(.tkill, myTid(), 33, 0, 0));
    try testing.expectEqual(1, count.load(.seq_cst));
    // A fault's handler is this run's alone.
    var a: Action = .{};
    _ = try ok(sys(.rt_sigaction, 11, 0, @intFromPtr(&a), 8));
    try testing.expect(a.handler != @intFromPtr(&counts));
    try catches(11, &counts, 0);
    _ = try ok(sys(.rt_sigaction, 11, 0, @intFromPtr(&a), 8));
    try testing.expect(a.handler == @intFromPtr(&counts));
}

test "system-call mode: a C library's own handlers last, those for faults go with the run" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    library_said = false;
    var before: Action = .{};
    _ = try ok(sys(.rt_sigaction, 11, 0, @intFromPtr(&before), 8));
    try tardis.check(gpa, libraryHandler, mode);
    var after: Action = .{};
    _ = try ok(sys(.rt_sigaction, 11, 0, @intFromPtr(&after), 8));
    try testing.expectEqual(before, after);
}

fn deletedTimer(_: *Env) !void {
    begin();
    try catches(usr1, &counts, 0);
    const old = setMask(0, bit(usr1));
    const Event = extern struct { value: u64, signo: i32, notify: i32, rest: [12]u32 = @splat(0) };
    const event: Event = .{ .value = 0, .signo = usr1, .notify = 0 };
    var id: i32 = 0;
    _ = try ok(sys(.timer_create, 1, @intFromPtr(&event), @intFromPtr(&id), 0));
    const when = [4]i64{ 0, 0, 0, std.time.ns_per_ms };
    _ = try ok(sys(.timer_settime, @intCast(id), 0, @intFromPtr(&when), 0));
    _ = sleepMs(5);
    _ = try ok(sys(.timer_delete, @intCast(id), 0, 0, 0));
    _ = setMask(2, old);
    try testing.expectEqual(0, count.load(.seq_cst));
}

fn contAnyone(env: *Env) !void {
    const p = try env.spawnProcess(0, struct {
        fn run(e: *Env, pid: *usize) !void {
            e.setUser(.{ .uid = 7, .gid = 7 });
            pid.* = me();
            _ = sleepMs(50);
        }
    }.run, .{ env, &other_pid });
    _ = p;
    _ = sleepMs(5);
    env.setUser(.{ .uid = 8, .gid = 8 });
    try testing.expectEqual(errOf(.PERM), sys(.kill, other_pid, usr1, 0, 0));
    try testing.expectEqual(@as(isize, 0), sys(.kill, other_pid, 18, 0, 0));
}
var other_pid: usize = 0;

test "system-call mode: a deleted timer's signal is gone, and anyone may send CONT" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, deletedTimer, mode);
    var o = mode;
    o.permissions = true;
    try tardis.check(gpa, contAnyone, o);
}

// Found by the second review

fn waitsForever(io: std.Io, e: *std.Io.Event) !void {
    try e.wait(io);
}

fn sleepsAMinute(io: std.Io, _: *std.Io.Event) !void {
    try io.sleep(.fromSeconds(60), .awake);
}

fn slowHandler(_: i32, _: *Info, _: *Context) callconv(.c) void {
    _ = sleepMs(100);
    _ = count.fetchAdd(1, .seq_cst);
}

fn canceledInHandler(env: *Env) !void {
    inline for (.{ waitsForever, sleepsAMinute }) |f| {
        begin();
        try catches(usr1, &slowHandler, 0);
        var e: std.Io.Event = .unset;
        var t = try env.io.concurrent(f, .{ env.io, &e });
        _ = sleepMs(10);
        const old = setMask(0, bit(usr1));
        defer _ = setMask(2, old);
        _ = try ok(sys(.kill, me(), usr1, 0, 0));
        _ = sleepMs(20);
        const start = nowNs();
        try testing.expectError(error.Canceled, t.cancel(env.io));
        try testing.expect(nowNs() - start < 200 * std.time.ns_per_ms);
        try testing.expectEqual(1, count.load(.seq_cst));
    }
}

test "system-call mode: a cancel while a handler waits is for what the handler interrupts" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, canceledInHandler, mode);
}

fn takenElsewhere(env: *Env) !void {
    const T = struct {
        fn sends() void {
            _ = sleepMs(20);
            _ = setMask(0, bit(usr1));
            _ = sys(.kill, me(), usr1, 0, 0);
            _ = setAction(usr1, 1, 0, 0);
        }
    };
    begin();
    try catches(usr1, &counts, 0);
    const t = try std.Thread.spawn(.{}, T.sends, .{});
    const start = nowNs();
    try env.io.sleep(.fromMilliseconds(100), .awake);
    const took = nowNs() - start;
    t.join();
    try testing.expect(took >= 100 * std.time.ns_per_ms and took < 110 * std.time.ns_per_ms);
}

test "system-call mode: a sleep of std.Io whose signal comes to nothing is as long as asked" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, takenElsewhere, mode);
}

fn blocksUsr1() void {
    _ = setMask(0, bit(usr1));
}

fn readsMask(out: *u64) void {
    out.* = setMask(0, 0);
}

fn blocksTerm(_: *Env) !void {
    _ = setMask(0, bit(term));
}

fn catchesTerm(_: *Env) !void {
    try catches(term, &counts, 0);
    _ = sleepMs(50);
}

fn masks(env: *Env) !void {
    begin();
    var m: u64 = 0;
    // A task's mask ends with it.
    var t = try env.io.concurrent(blocksUsr1, .{});
    t.await(env.io);
    var r = try env.io.concurrent(readsMask, .{&m});
    r.await(env.io);
    try testing.expectEqual(0, m);
    // So does a signal that was for it alone.
    try catches(usr2, &counts, 0);
    t = try env.io.concurrent(struct {
        fn run() void {
            _ = setMask(0, bit(usr2));
            _ = sys(.tkill, myTid(), usr2, 0, 0);
        }
    }.run, .{});
    t.await(env.io);
    r = try env.io.concurrent(readsMask, .{&m});
    r.await(env.io);
    try testing.expectEqual(0, count.load(.seq_cst));
    const p = try env.spawnProcess(0, blocksTerm, .{env});
    while (env.processAlive(p)) _ = sleepMs(1);
    const q = try env.spawnProcess(0, catchesTerm, .{env});
    _ = sleepMs(10);
    _ = env.signalProcess(q, .TERM);
    _ = sleepMs(20);
    try testing.expectEqual(1, count.load(.seq_cst));
    // One made has its maker's, but a process that is new.
    const old = setMask(0, bit(usr1) | bit(term));
    defer _ = setMask(2, old);
    r = try env.io.concurrent(readsMask, .{&m});
    r.await(env.io);
    try testing.expectEqual(bit(usr1) | bit(term), m);
    const last_one = try env.spawnProcess(0, catchesTerm, .{env});
    _ = sleepMs(10);
    _ = env.signalProcess(last_one, .TERM);
    _ = sleepMs(20);
    try testing.expectEqual(2, count.load(.seq_cst));
}

test "system-call mode: a task has its maker's mask, and leaves none behind" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, masks, mode);
}

var accepted: u32 = 0;
var closed: u32 = 0;

fn acceptsAll(env: *Env) !void {
    var address: std.Io.net.IpAddress = .{ .ip4 = .unspecified(4000) };
    var server = try address.listen(env.io, .{});
    while (true) {
        const stream = try server.accept(env.io);
        accepted += 1;
        var buf: [8]u8 = undefined;
        var reader = stream.reader(env.io, &buf);
        while (true) _ = reader.interface.takeByte() catch break;
        closed += 1;
        stream.close(env.io);
    }
}

const SockAddr = extern struct { family: u16 = 2, port: u16, address: [4]u8, zero: u64 = 0 };

/// The alarm comes at any moment of the handshake.
fn oneConnection(comptime bound: bool, comptime flags: u64) fn (*Env) anyerror!void {
    return struct {
        fn run(env: *Env) !void {
            begin();
            accepted = 0;
            closed = 0;
            try env.spawnOn(1, acceptsAll, .{env});
            _ = sleepMs(5);
            try catches(alrm, &counts, flags);
            const fd = try ok(sys(.socket, 2, 1, 0, 0));
            const from: SockAddr = .{ .port = std.mem.nativeToBig(u16, 5000), .address = @splat(0) };
            if (bound) _ = try ok(sys(.bind, fd, @intFromPtr(&from), 16, 0));
            const to: SockAddr = .{ .port = std.mem.nativeToBig(u16, 4000), .address = .{ 10, 0, 0, 2 } };
            var word: [2]u8 = undefined;
            env.io.random(&word);
            const when = [4]i64{ 0, 0, 0, 1 + std.mem.readInt(u16, &word, .little) % 1500 };
            _ = try ok(sys(.setitimer, 0, @intFromPtr(&when), 0, 0));
            var rc = sys(.connect, fd, @intFromPtr(&to), 16, 0);
            if (rc == errOf(.INTR)) rc = sys(.connect, fd, @intFromPtr(&to), 16, 0);
            _ = try ok(rc);
            _ = sleepMs(50);
            try testing.expectEqual(1, accepted);
            try testing.expectEqual(@as(isize, 1), sys(.write, fd, @intFromPtr("x"), 1, 0));
            var name: SockAddr = undefined;
            var len: u32 = 16;
            _ = try ok(sys(.getsockname, fd, @intFromPtr(&name), @intFromPtr(&len), 0));
            if (bound) try testing.expectEqual(from.port, name.port) else try testing.expect(name.port != 0);
            // Closed while the rest of the handshake is out: no more of it.
            _ = try ok(sys(.close, fd, 0, 0, 0));
            const other = try ok(sys(.socket, 2, 1, 0, 0));
            _ = try ok(sys(.setitimer, 0, @intFromPtr(&when), 0, 0));
            _ = sys(.connect, other, @intFromPtr(&to), 16, 0);
            _ = try ok(sys(.close, other, 0, 0, 0));
            try env.io.sleep(.fromMilliseconds(200), .awake);
            try testing.expectEqual(accepted, closed);
        }
    }.run;
}

test "system-call mode: a connect a signal interrupts makes one connection" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    const o: tardis.Options = .{ .iterations = 300, .mode = .syscalls, .nodes = 2 };
    try tardis.check(gpa, oneConnection(false, 0), o);
    try tardis.check(gpa, oneConnection(false, sa_restart), o);
    try tardis.check(gpa, oneConnection(true, 0), o);
}

fn ownFaultHandler(_: *Env) !void {
    var a: Action = .{};
    _ = try ok(sys(.rt_sigaction, 7, 0, @intFromPtr(&a), 8));
    try testing.expect(a.handler != @intFromPtr(&counts));
    try catches(7, &counts, 0);
    _ = try ok(sys(.rt_sigaction, 7, 0, @intFromPtr(&a), 8));
    try testing.expect(a.handler == @intFromPtr(&counts));
    for (0..5) |_| _ = sleepMs(1);
}

test "system-call mode: a fault's handlers with several workers" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var before: Action = .{};
    _ = try ok(sys(.rt_sigaction, 7, 0, @intFromPtr(&before), 8));
    for (0..5) |_| {
        try tardis.check(gpa, ownFaultHandler, .{ .iterations = 400, .mode = .syscalls, .workers = 4 });
        var after: Action = .{};
        _ = try ok(sys(.rt_sigaction, 7, 0, @intFromPtr(&after), 8));
        try testing.expectEqual(before, after);
    }
}

fn seesIgnored(_: *tardis.Process) !u8 {
    var a: Action = .{};
    _ = sys(.rt_sigaction, usr1, 0, @intFromPtr(&a), 8);
    var b: Action = .{};
    _ = sys(.rt_sigaction, usr2, 0, @intFromPtr(&b), 8);
    return @intCast(@min(a.handler, 9) + 10 * @min(b.handler, 9));
}

fn ignoredOn(env: *Env) !void {
    try env.registerProgram("sees", seesIgnored);
    _ = try ok(setAction(usr1, 1, 0, 0));
    try catches(usr2, &counts, 0);
    var child = try std.process.spawn(env.io, .{ .argv = &.{"sees"} });
    try testing.expectEqual(1, (try child.wait(env.io)).exited);
}

test "system-call mode: a program ignores what its starter did" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, ignoredOn, mode);
}

// What planted faults showed no test looked at

var handled_at: i64 = 0;

fn notesWhen(_: i32, _: *Info, _: *Context) callconv(.c) void {
    handled_at = nowNs();
    _ = count.fetchAdd(1, .seq_cst);
}

/// However the signal falls between the wait's beginning and its end, the
/// handler runs then, and not when the wait is over.
fn atOnce(env: *Env) !void {
    const T = struct {
        fn sends(tid: usize, sent: *i64, ms: i64) void {
            if (ms != 0) _ = sleepMs(ms);
            sent.* = nowNs();
            _ = sys(.tkill, tid, usr1, 0, 0);
        }
    };
    begin();
    try catches(usr1, &notesWhen, 0);
    const zero: u32 = 0;
    const file = try std.Io.Dir.cwd().createFile(env.io, "f", .{});
    defer file.close(env.io);
    for (0..4) |how| {
        var sent: i64 = 0;
        var t = try env.io.concurrent(T.sends, .{ myTid(), &sent, if (how == 2) 0 else 5 });
        const start = nowNs();
        // No time passes in this one.
        if (how == 2) {
            var after: u32 = 0;
            while (count.load(.seq_cst) == how) {
                try file.writeStreamingAll(env.io, "x");
                if (sent != 0) after += 1;
            }
            // At the end of the operation it came in, or of the next.
            try testing.expect(after <= 2);
        } else _ = sleepMs(5);
        while (how != 2 and nowNs() - start < 100 * std.time.ns_per_ms) switch (how) {
            0 => _ = futexWait(&zero, 100),
            3 => {
                var word: u32 = 0;
                const holder = try std.Thread.spawn(.{}, struct {
                    fn run(at: *u32) void {
                        _ = setMask(0, bit(usr1));
                        _ = sys(.futex, @intFromPtr(at), 6 | 128, 0, 0);
                        _ = sleepMs(150);
                        _ = sys(.futex, @intFromPtr(at), 7 | 128, 0, 0);
                    }
                }.run, .{&word});
                while (@as(*volatile u32, &word).* == 0) tardis.yield();
                _ = sys(.futex, @intFromPtr(&word), 6 | 128, 0, 0);
                _ = sys(.futex, @intFromPtr(&word), 7 | 128, 0, 0);
                holder.join();
            },
            else => _ = sys(.poll, 0, 0, 100, 0),
        };
        t.await(env.io);
        try testing.expectEqual(how + 1, count.load(.seq_cst));
        try testing.expect(handled_at - sent < 2 * std.time.ns_per_ms);
    }
}

test "system-call mode: a handler runs at once, wherever its signal finds the thread" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    var o = mode;
    o.iterations = 300;
    try tardis.check(gpa, atOnce, o);
}

/// Told, and signalled at the same moment: the handler's wait ends by its
/// time, and the one it ran in did not.
fn toldInTime(env: *Env) !void {
    const T = struct {
        fn tells(io: std.Io, m: *std.Io.Mutex, c: *std.Io.Condition, said: *bool, tid: usize) void {
            _ = sleepMs(5);
            m.lockUncancelable(io);
            said.* = true;
            c.signal(io);
            _ = sys(.tkill, tid, usr1, 0, 0);
            m.unlock(io);
        }
    };
    begin();
    try catches(usr1, &waitsInHandler, 0);
    var m: std.Io.Mutex = .init;
    var c: std.Io.Condition = .init;
    var said = false;
    var t = try env.io.concurrent(T.tells, .{ env.io, &m, &c, &said, myTid() });
    try m.lock(env.io);
    while (!said) try c.waitTimeout(env.io, &m, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } });
    m.unlock(env.io);
    t.await(env.io);
    try testing.expectEqual(1, count.load(.seq_cst));
}

test "system-call mode: a wait that is over is not timed out by a handler's" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, toldInTime, mode);
}

fn priorityLock(_: *Env) !void {
    const T = struct {
        fn holds(word: *u32) void {
            _ = sys(.futex, @intFromPtr(word), 6 | 128, 0, 0);
            _ = sleepMs(50);
            _ = sys(.futex, @intFromPtr(word), 7 | 128, 0, 0);
        }
    };
    begin();
    try catches(alrm, &counts, 0);
    var word: u32 = 0;
    const t = try std.Thread.spawn(.{}, T.holds, .{&word});
    _ = sleepMs(10);
    try alarmIn(10);
    // Made again whatever the handler asked for.
    try testing.expectEqual(@as(isize, 0), sys(.futex, @intFromPtr(&word), 6 | 128, 0, 0));
    try testing.expectEqual(1, count.load(.seq_cst));
    try testing.expectEqual(@as(isize, 0), sys(.futex, @intFromPtr(&word), 7 | 128, 0, 0));
    t.join();
}

test "system-call mode: a priority-inheriting lock's wait is never interrupted" {
    if (!supported or !tardis.syscallModeAvailable()) return error.SkipZigTest;
    try tardis.check(gpa, priorityLock, mode);
}
