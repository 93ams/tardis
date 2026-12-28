//! Shadow memory for instrumented code (plan2.md §3.6, §3.8): one state
//! byte per byte of the simulated heap, kept by the allocator hooks and
//! checked at every load and store the compiler reports.
//!
//! The reports are LLVM's ThreadSanitizer callbacks (`__tsan_read8`,
//! `__tsan_write4`, `__tsan_memcpy`, `__tsan_atomic32_load`, ...), which
//! Zig emits for Zig code built with `sanitize_thread` and clang for C
//! built with `-fsanitize=thread`. A test that links such code exports
//! this runtime in place of the sanitizer's own with
//! `comptime { tardis_sec.exportSanitizer(); }`.
//!
//! Zig links its own sanitizer runtime into any executable that has a
//! module built with `sanitize_thread`, and the two cannot share a
//! program. An object gets no such runtime. So either the code under test
//! is built as an object (`addInstrumentedObject` in `build.zig`) and
//! linked into a test that is not, or the whole test is one, with a
//! program around it (`addRaceTest`, revision 216).
//!
//! With `SecurityConfig.shadow_memory`, an access to a guard after an
//! allocation, or to a freed block still in quarantine, is a finding at
//! the access itself: CWE-787 (write past the end), CWE-125 (read past
//! the end) or CWE-416 (use after free).

const std = @import("std");
const engine = @import("engine.zig");

pub const State = enum(u8) {
    /// Not heap, or heap the program may use.
    valid = 0,
    /// The guard after an allocation.
    redzone = 1,
    /// Freed, and held back from reuse.
    freed = 2,
};

pub const page_bits = 12;
pub const page_bytes = 1 << page_bits;
/// Heap pages one run can shadow (8 MiB of heap); more are counted in
/// `dropped` and not checked.
pub const pages_max = 2048;
const slots = pages_max * 2;

pub const Hit = struct {
    state: State,
    /// Address of the first byte of the access that is not valid.
    addr: usize,
};

pub const Shadow = struct {
    /// Open addressing: page number + 1, or 0 for an empty slot.
    keys: []usize,
    /// The slot's page in `bytes`.
    index: []u16,
    /// Slot of each page in use, to empty it at `reset`.
    slot_of: []u16,
    bytes: []u8,
    used: u16 = 0,
    /// Bounds of every marked address: an access outside is valid.
    lo: usize = std.math.maxInt(usize),
    hi: usize = 0,
    /// Marks that found no free page.
    dropped: u32 = 0,
    /// Accesses reported by instrumented code this run.
    accesses: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) error{OutOfMemory}!Shadow {
        const keys = try gpa.alloc(usize, slots);
        errdefer gpa.free(keys);
        const index = try gpa.alloc(u16, slots);
        errdefer gpa.free(index);
        const slot_of = try gpa.alloc(u16, pages_max);
        errdefer gpa.free(slot_of);
        const bytes = try gpa.alloc(u8, pages_max * page_bytes);
        @memset(keys, 0);
        return .{ .keys = keys, .index = index, .slot_of = slot_of, .bytes = bytes };
    }

    pub fn deinit(s: *Shadow, gpa: std.mem.Allocator) void {
        gpa.free(s.keys);
        gpa.free(s.index);
        gpa.free(s.slot_of);
        gpa.free(s.bytes);
    }

    /// Forgets every mark (a new run). Costs only the pages the last run
    /// used.
    pub fn reset(s: *Shadow) void {
        for (s.slot_of[0..s.used]) |slot| s.keys[slot] = 0;
        s.used = 0;
        s.lo = std.math.maxInt(usize);
        s.hi = 0;
        s.dropped = 0;
        s.accesses = 0;
    }

    fn page(s: *Shadow, number: usize, create: bool) ?[]u8 {
        var slot: usize = (number *% 0x9E37_79B9_7F4A_7C15) >> (@bitSizeOf(usize) - std.math.log2(slots));
        while (true) : (slot = (slot + 1) % slots) {
            const k = s.keys[slot];
            if (k == number + 1) return s.bytes[@as(usize, s.index[slot]) * page_bytes ..][0..page_bytes];
            if (k != 0) continue;
            if (!create) return null;
            if (s.used == pages_max) {
                s.dropped += 1;
                return null;
            }
            s.keys[slot] = number + 1;
            s.index[slot] = s.used;
            s.slot_of[s.used] = @intCast(slot);
            const p = s.bytes[@as(usize, s.used) * page_bytes ..][0..page_bytes];
            s.used += 1;
            @memset(p, @backingInt(State.valid));
            return p;
        }
    }

    /// Sets the state of `len` bytes at `addr`.
    pub fn mark(s: *Shadow, addr: usize, len: usize, state: State) void {
        if (len == 0) return;
        if (state != .valid) {
            s.lo = @min(s.lo, addr);
            s.hi = @max(s.hi, addr + len);
        }
        var a = addr;
        const end = addr + len;
        while (a < end) {
            const in_page = a & (page_bytes - 1);
            const n = @min(end - a, page_bytes - in_page);
            // A page with no marks is all valid already.
            if (s.page(a >> page_bits, state != .valid)) |p| @memset(p[in_page..][0..n], @backingInt(state));
            a += n;
        }
    }

    /// The first byte of `[addr, addr + len)` that is not valid.
    pub fn check(s: *Shadow, addr: usize, len: usize) ?Hit {
        if (addr >= s.hi or addr + len <= s.lo) return null;
        var a = addr;
        const end = addr + len;
        while (a < end) {
            const in_page = a & (page_bytes - 1);
            const n = @min(end - a, page_bytes - in_page);
            if (s.page(a >> page_bits, false)) |p| {
                for (p[in_page..][0..n], 0..) |b, i| {
                    if (b != @backingInt(State.valid)) return .{ .state = @fromBackingInt(b), .addr = a + i };
                }
            }
            a += n;
        }
        return null;
    }

    /// Bytes from `addr` back to the first valid byte below it (at most
    /// `limit`): how far past the end an access into a guard landed.
    pub fn depth(s: *Shadow, addr: usize, limit: usize) usize {
        var d: usize = 0;
        while (d < limit and addr > d) : (d += 1) {
            const a = addr - d - 1;
            const p = s.page(a >> page_bits, false) orelse break;
            if (p[a & (page_bytes - 1)] == @backingInt(State.valid)) break;
        }
        return d;
    }
};

inline fn read(addr: usize, len: usize) void {
    engine.shadowAccess(addr, len, false, @returnAddress());
}

inline fn write(addr: usize, len: usize) void {
    engine.shadowAccess(addr, len, true, @returnAddress());
}

fn Access(comptime bytes: usize, comptime store: bool) type {
    return struct {
        fn f(addr: usize) callconv(.c) void {
            engine.shadowAccess(addr, bytes, store, @returnAddress());
        }
        fn both(addr: usize) callconv(.c) void {
            engine.shadowAccess(addr, bytes, true, @returnAddress());
        }
    };
}

fn rangeRead(addr: usize, len: usize) callconv(.c) void {
    read(addr, len);
}

fn rangeWrite(addr: usize, len: usize) callconv(.c) void {
    write(addr, len);
}

fn nothing() callconv(.c) void {}
fn nothing1(_: usize) callconv(.c) void {}
fn nothing2(_: usize, _: usize) callconv(.c) void {}

// The sanitizer replaces the memory intrinsics with these, so they do the
// work too. Byte loops, so they cannot call themselves through `@memcpy`.
fn tsanMemcpy(dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) [*]u8 {
    @setRuntimeSafety(false);
    read(@intFromPtr(src), n);
    write(@intFromPtr(dst), n);
    copyUp(dst, src, n);
    return dst;
}

fn tsanMemmove(dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) [*]u8 {
    @setRuntimeSafety(false);
    read(@intFromPtr(src), n);
    write(@intFromPtr(dst), n);
    if (@intFromPtr(dst) -% @intFromPtr(src) >= n) {
        copyUp(dst, src, n);
    } else {
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            (dst + i)[0] = (src + i)[0];
        }
    }
    return dst;
}

/// From the first byte to the last.
inline fn copyUp(dst: [*]u8, src: [*]const u8, n: usize) void {
    @setRuntimeSafety(false);
    if (raw.arch == .x86_64) {
        var d1: usize = undefined;
        var s1: usize = undefined;
        var n1: usize = undefined;
        asm volatile ("rep movsb"
            : [a] "={rdi}" (d1),
              [b] "={rsi}" (s1),
              [c] "={rcx}" (n1),
            : [dst] "{rdi}" (dst),
              [src] "{rsi}" (src),
              [n] "{rcx}" (n),
            : .{ .memory = true });
        return;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) (dst + i)[0] = (src + i)[0];
}

fn tsanMemset(dst: [*]u8, value: c_int, n: usize) callconv(.c) [*]u8 {
    @setRuntimeSafety(false);
    write(@intFromPtr(dst), n);
    const b: u8 = @truncate(@as(c_uint, @bitCast(value)));
    if (raw.arch == .x86_64) {
        var d1: usize = undefined;
        var n1: usize = undefined;
        asm volatile ("rep stosb"
            : [a] "={rdi}" (d1),
              [c] "={rcx}" (n1),
            : [dst] "{rdi}" (dst),
              [b] "{al}" (b),
              [n] "{rcx}" (n),
            : .{ .memory = true });
        return dst;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) (dst + i)[0] = b;
    return dst;
}

test "the memory functions copy and fill what they are given" {
    var x: [40]u8 = undefined;
    for (&x, 0..) |*b, i| b.* = @intCast(i);
    _ = tsanMemmove(x[3..].ptr, x[0..].ptr, 20); // up, over itself
    for (x[3..23], 0..) |b, i| try std.testing.expectEqual(i, b);
    _ = tsanMemmove(x[0..].ptr, x[3..].ptr, 20); // and back down
    for (x[0..20], 0..) |b, i| try std.testing.expectEqual(i, b);
    _ = tsanMemcpy(x[30..].ptr, x[5..].ptr, 9);
    for (x[30..39], 5..) |b, i| try std.testing.expectEqual(i, b);
    try std.testing.expectEqual(39, x[39]);
    _ = tsanMemset(x[1..].ptr, 7, 3);
    _ = tsanMemset(x[9..].ptr, 9, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 7, 7, 7, 4, 5, 6, 7, 8, 9 }, x[0..10]);
}

/// Atomic operations, sequentially consistent, in assembly where this
/// file knows the processor: LLVM's sanitizer replaces every atomic it
/// makes itself, whatever the function is marked with.
const raw = struct {
    const arch = @import("builtin").cpu.arch;
    const Whole = u64;

    fn load(comptime T: type, p: *const T) T {
        return switch (arch) {
            // An aligned load is atomic, and in order: the stores are not
            // plain ones.
            .x86_64 => @as(*const volatile T, p).*,
            .aarch64 => switch (@sizeOf(T)) {
                1 => asm volatile ("ldarb %[r:w], [%[p]]"
                    : [r] "=r" (-> T),
                    : [p] "r" (p),
                    : .{ .memory = true }),
                2 => asm volatile ("ldarh %[r:w], [%[p]]"
                    : [r] "=r" (-> T),
                    : [p] "r" (p),
                    : .{ .memory = true }),
                4 => asm volatile ("ldar %[r:w], [%[p]]"
                    : [r] "=r" (-> T),
                    : [p] "r" (p),
                    : .{ .memory = true }),
                else => asm volatile ("ldar %[r], [%[p]]"
                    : [r] "=r" (-> T),
                    : [p] "r" (p),
                    : .{ .memory = true }),
            },
            else => @atomicLoad(T, p, .seq_cst),
        };
    }

    /// Null when `p` held `expected` and holds `v` now; else what it holds.
    fn cas(comptime T: type, p: *T, expected: T, v: T) ?T {
        switch (arch) {
            .x86_64 => {
                const old: T = switch (@sizeOf(T)) {
                    1 => asm volatile ("lock cmpxchgb %%cl, (%%rdx)"
                        : [old] "={al}" (-> T),
                        : [p] "{rdx}" (p),
                          [e] "{al}" (expected),
                          [v] "{cl}" (v),
                        : .{ .memory = true, .cc = true }),
                    2 => asm volatile ("lock cmpxchgw %%cx, (%%rdx)"
                        : [old] "={ax}" (-> T),
                        : [p] "{rdx}" (p),
                          [e] "{ax}" (expected),
                          [v] "{cx}" (v),
                        : .{ .memory = true, .cc = true }),
                    4 => asm volatile ("lock cmpxchgl %%ecx, (%%rdx)"
                        : [old] "={eax}" (-> T),
                        : [p] "{rdx}" (p),
                          [e] "{eax}" (expected),
                          [v] "{ecx}" (v),
                        : .{ .memory = true, .cc = true }),
                    else => asm volatile ("lock cmpxchgq %%rcx, (%%rdx)"
                        : [old] "={rax}" (-> T),
                        : [p] "{rdx}" (p),
                          [e] "{rax}" (expected),
                          [v] "{rcx}" (v),
                        : .{ .memory = true, .cc = true }),
                };
                return if (old == expected) null else old;
            },
            // One piece: a store of the compiler's own between the two
            // may make the second fail every time.
            .aarch64 => {
                var old: Whole = undefined;
                var failed: u32 = undefined;
                const want: Whole = @as(std.meta.Int(.unsigned, @bitSizeOf(T)), @bitCast(expected));
                switch (@sizeOf(T)) {
                    1 => asm volatile (
                        \\1: ldaxrb %[r:w], [%[p]]
                        \\cmp %[r:w], %[e:w]
                        \\b.ne 2f
                        \\stlxrb %[f:w], %[v:w], [%[p]]
                        \\cbnz %[f:w], 1b
                        \\2:
                        : [r] "=&r" (old),
                          [f] "=&r" (failed),
                        : [p] "r" (p),
                          [e] "r" (want),
                          [v] "r" (v),
                        : .{ .memory = true, .nzcv = true }),
                    2 => asm volatile (
                        \\1: ldaxrh %[r:w], [%[p]]
                        \\cmp %[r:w], %[e:w]
                        \\b.ne 2f
                        \\stlxrh %[f:w], %[v:w], [%[p]]
                        \\cbnz %[f:w], 1b
                        \\2:
                        : [r] "=&r" (old),
                          [f] "=&r" (failed),
                        : [p] "r" (p),
                          [e] "r" (want),
                          [v] "r" (v),
                        : .{ .memory = true, .nzcv = true }),
                    4 => asm volatile (
                        \\1: ldaxr %[r:w], [%[p]]
                        \\cmp %[r:w], %[e:w]
                        \\b.ne 2f
                        \\stlxr %[f:w], %[v:w], [%[p]]
                        \\cbnz %[f:w], 1b
                        \\2:
                        : [r] "=&r" (old),
                          [f] "=&r" (failed),
                        : [p] "r" (p),
                          [e] "r" (want),
                          [v] "r" (v),
                        : .{ .memory = true, .nzcv = true }),
                    else => asm volatile (
                        \\1: ldaxr %[r], [%[p]]
                        \\cmp %[r], %[e]
                        \\b.ne 2f
                        \\stlxr %[f:w], %[v], [%[p]]
                        \\cbnz %[f:w], 1b
                        \\2:
                        : [r] "=&r" (old),
                          [f] "=&r" (failed),
                        : [p] "r" (p),
                          [e] "r" (want),
                          [v] "r" (v),
                        : .{ .memory = true, .nzcv = true }),
                }
                const was: T = @truncate(old);
                return if (was == expected) null else was;
            },
            else => return @cmpxchgStrong(T, p, expected, v, .seq_cst, .seq_cst),
        }
    }

    fn rmw(comptime T: type, comptime op: std.builtin.AtomicRmwOp, p: *T, v: T) T {
        var old = load(T, p);
        while (true) {
            old = cas(T, p, old, switch (op) {
                .Xchg => v,
                .Add => old +% v,
                .Sub => old -% v,
                .And => old & v,
                .Or => old | v,
                .Xor => old ^ v,
                .Nand => ~(old & v),
                else => comptime unreachable,
            }) orelse return old;
        }
    }

    fn store(comptime T: type, p: *T, v: T) void {
        _ = rmw(T, .Xchg, p, v);
    }
};

test "raw: atomic operations of every width" {
    inline for (.{ u8, u16, u32, u64 }) |T| {
        var x: [3]T = .{ 7, 5, 7 }; // its neighbours are left alone
        const p = &x[1];
        try std.testing.expectEqual(5, raw.load(T, p));
        try std.testing.expectEqual(5, raw.cas(T, p, 4, 9));
        try std.testing.expectEqual(null, raw.cas(T, p, 5, 9));
        raw.store(T, p, std.math.maxInt(T));
        try std.testing.expectEqual(std.math.maxInt(T), raw.rmw(T, .Add, p, 3));
        try std.testing.expectEqual(2, raw.rmw(T, .Sub, p, 3));
        try std.testing.expectEqual(std.math.maxInt(T), raw.rmw(T, .And, p, 12));
        try std.testing.expectEqual(12, raw.rmw(T, .Or, p, 3));
        try std.testing.expectEqual(15, raw.rmw(T, .Xor, p, 1));
        try std.testing.expectEqual(14, raw.rmw(T, .Nand, p, 6));
        try std.testing.expectEqual(~@as(T, 6), raw.rmw(T, .Xchg, p, 1));
        try std.testing.expectEqual([3]T{ 7, 1, 7 }, x);
    }
}

/// The orderings as the sanitizer numbers them: relaxed 0, consume 1,
/// acquire 2, release 3, both 4, sequentially consistent 5.
fn acquires(order: c_int) bool {
    return switch (order) {
        1, 2, 4, 5 => true,
        else => false,
    };
}

fn releases(order: c_int) bool {
    return switch (order) {
        3, 4, 5 => true,
        else => false,
    };
}

/// The atomic operations of one width. The sanitizer routes every atomic
/// through its runtime, so these perform them (sequentially consistent:
/// at least as strong as any order asked for) after checking the address.
/// An atomic is never a data race; it orders the tasks that use it
/// (`datarace.zig`). In a program with any module built for the sanitizer,
/// LLVM sends the atomics of every module here, also of those built
/// without: these must not be sent to themselves (`raw`).
fn Atomic(comptime T: type) type {
    return struct {
        /// `std.Io.Mutex` keeps its state in 32 bits: zero is unlocked.
        const lock_shaped = T == u32;

        fn load(p: *const T, order: c_int) callconv(.c) T {
            engine.atomicAccess(@intFromPtr(p), @sizeOf(T), false, @returnAddress());
            const v = raw.load(T, p);
            engine.atomicOrder(@intFromPtr(p), acquires(order), false);
            return v;
        }
        fn store(p: *T, v: T, order: c_int) callconv(.c) void {
            engine.atomicAccess(@intFromPtr(p), @sizeOf(T), true, @returnAddress());
            raw.store(T, p, v);
            engine.atomicOrder(@intFromPtr(p), false, releases(order));
            if (lock_shaped and v == 0) engine.atomicLock(@intFromPtr(p), false);
        }
        fn Rmw(comptime op: std.builtin.AtomicRmwOp) type {
            return struct {
                fn f(p: *T, v: T, order: c_int) callconv(.c) T {
                    engine.atomicAccess(@intFromPtr(p), @sizeOf(T), true, @returnAddress());
                    const old = raw.rmw(T, op, p, v);
                    engine.atomicOrder(@intFromPtr(p), acquires(order), releases(order));
                    if (lock_shaped and op == .Xchg) {
                        if (v == 0) engine.atomicLock(@intFromPtr(p), false) else if (old == 0) engine.atomicLock(@intFromPtr(p), true);
                    }
                    return old;
                }
            };
        }
        /// Null when it stored.
        fn cas(p: *T, expected: T, v: T, success: c_int, failure: c_int, site: usize) ?T {
            engine.atomicAccess(@intFromPtr(p), @sizeOf(T), true, site);
            if (raw.cas(T, p, expected, v)) |old| {
                engine.atomicOrder(@intFromPtr(p), acquires(failure), false);
                return old;
            }
            engine.atomicOrder(@intFromPtr(p), acquires(success), releases(success));
            if (lock_shaped and expected == 0 and v != 0) engine.atomicLock(@intFromPtr(p), true);
            return null;
        }
        fn casVal(p: *T, expected: T, v: T, success: c_int, failure: c_int) callconv(.c) T {
            return cas(p, expected, v, success, failure, @returnAddress()) orelse expected;
        }
        fn casStrong(p: *T, expected: *T, v: T, success: c_int, failure: c_int) callconv(.c) c_int {
            expected.* = cas(p, expected.*, v, success, failure, @returnAddress()) orelse return 1;
            return 0;
        }
    };
}

pub fn exportSymbols() void {
    @export(&nothing, .{ .name = "__tsan_init" });
    @export(&nothing1, .{ .name = "__tsan_func_entry" });
    @export(&nothing, .{ .name = "__tsan_func_exit" });
    @export(&nothing, .{ .name = "__tsan_ignore_thread_begin" });
    @export(&nothing, .{ .name = "__tsan_ignore_thread_end" });
    @export(&nothing2, .{ .name = "__tsan_vptr_update" });
    @export(&nothing1, .{ .name = "__tsan_vptr_read" });
    inline for (.{ 1, 2, 4, 8, 16 }) |n| {
        const r = &Access(n, false).f;
        const w = &Access(n, true).f;
        const rw = &Access(n, true).both;
        inline for (.{ "", "unaligned_", "volatile_", "unaligned_volatile_" }) |prefix| {
            @export(r, .{ .name = std.fmt.comptimePrint("__tsan_{s}read{d}", .{ prefix, n }) });
            @export(w, .{ .name = std.fmt.comptimePrint("__tsan_{s}write{d}", .{ prefix, n }) });
        }
        @export(rw, .{ .name = std.fmt.comptimePrint("__tsan_read_write{d}", .{n}) });
        @export(rw, .{ .name = std.fmt.comptimePrint("__tsan_unaligned_read_write{d}", .{n}) });
    }
    @export(&rangeRead, .{ .name = "__tsan_read_range" });
    @export(&rangeWrite, .{ .name = "__tsan_write_range" });
    @export(&tsanMemcpy, .{ .name = "__tsan_memcpy" });
    @export(&tsanMemmove, .{ .name = "__tsan_memmove" });
    @export(&tsanMemset, .{ .name = "__tsan_memset" });
    @export(&nothing1, .{ .name = "__tsan_atomic_thread_fence" });
    @export(&nothing1, .{ .name = "__tsan_atomic_signal_fence" });
    inline for (.{ u8, u16, u32, u64 }) |T| {
        const A = Atomic(T);
        const bits = @bitSizeOf(T);
        @export(&A.load, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_load", .{bits}) });
        @export(&A.store, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_store", .{bits}) });
        @export(&A.casVal, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_compare_exchange_val", .{bits}) });
        @export(&A.casStrong, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_compare_exchange_strong", .{bits}) });
        @export(&A.casStrong, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_compare_exchange_weak", .{bits}) });
        inline for (.{
            .{ "exchange", .Xchg },
            .{ "fetch_add", .Add },
            .{ "fetch_sub", .Sub },
            .{ "fetch_and", .And },
            .{ "fetch_or", .Or },
            .{ "fetch_xor", .Xor },
            .{ "fetch_nand", .Nand },
        }) |op| {
            @export(&A.Rmw(op[1]).f, .{ .name = std.fmt.comptimePrint("__tsan_atomic{d}_{s}", .{ bits, op[0] }) });
        }
    }
}

test "marks, checks and reset" {
    var s = try Shadow.init(std.testing.allocator);
    defer s.deinit(std.testing.allocator);
    const base: usize = 0x10_0000;
    try std.testing.expectEqual(null, s.check(base, 64));
    // A 24-byte block, its 16-byte guard, across a page boundary.
    const block = base + page_bytes - 30;
    s.mark(block, 24, .valid);
    s.mark(block + 24, 16, .redzone);
    try std.testing.expectEqual(null, s.check(block, 24));
    const hit = s.check(block + 20, 8).?;
    try std.testing.expectEqual(State.redzone, hit.state);
    try std.testing.expectEqual(block + 24, hit.addr);
    try std.testing.expectEqual(@as(usize, 3), s.depth(block + 27, 64));
    try std.testing.expectEqual(@as(u16, 2), s.used);
    s.mark(block, 40, .freed);
    try std.testing.expectEqual(State.freed, s.check(block, 1).?.state);
    s.mark(block, 24, .valid);
    try std.testing.expectEqual(null, s.check(block, 24));
    s.reset();
    try std.testing.expectEqual(null, s.check(block, 40));
    try std.testing.expectEqual(@as(u16, 0), s.used);
}
