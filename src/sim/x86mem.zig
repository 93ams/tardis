//! Which memory an x86_64 instruction touches: enough of the encoding to
//! find the address of its operand, for `sysstep.zig`, which asks whether
//! a loop finds the same in memory each time round. Whatever is not known
//! here is `.unknown`, and the loop is then not taken for one that waits.

const std = @import("std");

/// The order the kernel saves them in (`gregs`).
const by_number = [16]u8{ 13, 14, 12, 11, 15, 10, 9, 8, 0, 1, 2, 3, 4, 5, 6, 7 };

pub const Operand = struct {
    address: u64,
    /// From the thread pointer.
    thread: bool = false,
};

pub const Access = union(enum) {
    /// None but the stack, by push, pop, call or ret.
    none,
    one: Operand,
    /// The string instructions': what `rsi` and `rdi` point at.
    two: [2]Operand,
    unknown,
};

/// No operand an answer is given for is larger.
pub const operand_max = 32;

/// No instruction is longer.
pub const code_max = 15;

/// `code`: the instruction at `rip`, and what follows it.
pub fn access(code: *const [code_max + 9]u8, rip: u64, gregs: [*]const u64) Access {
    const read = decode(code, gregs);
    return switch (read.access) {
        // Relative to the instruction's end: `immediate` bytes after the
        // operand's.
        .relative => |r| .{ .one = .{ .address = rip +% r.end +% read.immediate +% r.distance } },
        .none => .none,
        .one => |o| .{ .one = o },
        .two => |t| .{ .two = t },
        .unknown => .unknown,
    };
}

const Found = union(enum) {
    none,
    one: Operand,
    two: [2]Operand,
    relative: struct { end: u64, distance: u64 },
    unknown,
};

const Read = struct {
    access: Found,
    immediate: u8 = 0,

    const none: Read = .{ .access = .none };
    const unknown: Read = .{ .access = .unknown };
};

fn decode(code: *const [code_max + 9]u8, gregs: [*]const u64) Read {
    var i: usize = 0;
    var thread = false;
    var narrow = false;
    var repeated = false;
    var rex: u8 = 0;
    while (i < 11) : (i += 1) switch (code[i]) {
        0x66 => narrow = true,
        0xf2, 0xf3 => repeated = true,
        0xf0, 0x2e, 0x36, 0x3e, 0x26 => {},
        0x64 => thread = true,
        0x65, 0x67 => return .unknown,
        else => break,
    };
    if (code[i] & 0xf0 == 0x40) {
        rex = code[i];
        i += 1;
    }
    const op = code[i];
    i += 1;
    switch (op) {
        0x0f => {
            const second = code[i];
            i += 1;
            switch (second) {
                0x38 => {
                    const third = code[i];
                    i += 1;
                    if (third >= 0xf8 and third <= 0xf9) return .unknown;
                    return operand(code, i, gregs, rex, thread, 0);
                },
                0x3a => {
                    i += 1;
                    return operand(code, i, gregs, rex, thread, 1);
                },
                // No operand byte, or one that names no memory it touches:
                // prefetches and long no-operations.
                0x05, 0x06, 0x08, 0x09, 0x0b, 0x0d, 0x18...0x1f, 0x30...0x37, 0x77, 0x80...0x8f, 0xa0...0xa2, 0xa8...0xaa, 0xc8...0xcf => return .none,
                // A bit's place may be far from the operand's address.
                0xa3, 0xab, 0xb3, 0xbb => return if (code[i] >= 0xc0) .none else .unknown,
                0x01, 0xf7 => return if (code[i] >= 0xc0 and second == 0x01) .none else .unknown,
                0xae => {
                    if (code[i] >= 0xc0) return .none;
                    const which = code[i] >> 3 & 7;
                    if (which != 2 and which != 3 and which != 7) return .unknown;
                },
                0xc7 => if (code[i] < 0xc0 and code[i] >> 3 & 7 != 1) return .unknown,
                else => {},
            }
            return operand(code, i, gregs, rex, thread, twoByteImmediate(second));
        },
        0xc5, 0xc4 => {
            var map: u8 = 1;
            // The bits are kept inverted: R X B, or R alone.
            if (op == 0xc4) {
                map = code[i] & 0x1f;
                rex = ~code[i] >> 5 & 7;
                i += 1;
            }
            i += 1;
            const vop = code[i];
            i += 1;
            switch (map) {
                1 => {
                    if (vop == 0x77) return .none;
                    if (vop == 0xf7) return .unknown;
                },
                // Masked moves and gathers.
                2 => if (vop >= 0x2c and vop <= 0x2f or vop >= 0x8c and vop <= 0x8e or vop >= 0x90 and vop <= 0x93) return .unknown,
                3 => {},
                else => return .unknown,
            }
            return operand(code, i, gregs, rex, thread, if (map == 3) 1 else if (map == 1) twoByteImmediate(vop) else 0);
        },
        0x62, 0xa0...0xa3, 0xd7 => return .unknown, // AVX-512, absolute addresses, xlat
        // The string instructions: movs and cmps use both registers, stos
        // and scas `rdi` alone, lods `rsi` alone; repeated no times, none.
        0xa4...0xa7, 0xaa...0xaf => {
            if (thread) return .unknown;
            if (repeated and gregs[14] == 0) return .none;
            const from: Operand = .{ .address = gregs[9] };
            const to: Operand = .{ .address = gregs[8] };
            return .{ .access = switch (op) {
                0xa4...0xa7 => .{ .two = .{ from, to } },
                0xac, 0xad => .{ .one = from },
                else => .{ .one = to },
            } };
        },
        0x8d => return .none, // lea
        0xd9, 0xdd => {
            const which = code[i] >> 3 & 7;
            if (code[i] < 0xc0 and (which == 4 or which == 6)) return .unknown;
            return operand(code, i, gregs, rex, thread, 0);
        },
        0xff => return operand(code, i, gregs, rex, thread, 0),
        0x63, 0x69, 0x6b, 0x80...0x8c, 0x8e, 0x8f, 0xc0, 0xc1, 0xc6, 0xc7, 0xd0...0xd3, 0xd8, 0xda...0xdc, 0xde, 0xdf, 0xf6, 0xf7, 0xfe => return operand(code, i, gregs, rex, thread, oneByteImmediate(op, code[i], narrow)),
        else => {
            if (op < 0x40 and op & 7 < 4) return operand(code, i, gregs, rex, thread, 0);
            return .none;
        },
    }
}

/// How many bytes follow the operand's, of an instruction with one opcode
/// byte.
fn oneByteImmediate(op: u8, modrm: u8, narrow: bool) u8 {
    const word: u8 = if (narrow) 2 else 4;
    return switch (op) {
        0x6b, 0x80, 0x82, 0x83, 0xc0, 0xc1, 0xc6 => 1,
        0x69, 0x81, 0xc7 => word,
        0xf6 => if (modrm >> 3 & 7 < 2) 1 else 0,
        0xf7 => if (modrm >> 3 & 7 < 2) word else 0,
        else => 0,
    };
}

/// The same after `0f`, and in the first map of the VEX prefix.
fn twoByteImmediate(op: u8) u8 {
    return switch (op) {
        0x70...0x73, 0xa4, 0xac, 0xba, 0xc2, 0xc4...0xc6 => 1,
        else => 0,
    };
}

/// The operand byte at `start`, with `immediate` more bytes after the
/// operand's.
fn operand(code: *const [code_max + 9]u8, start: usize, gregs: [*]const u64, rex: u8, thread: bool, immediate: u8) Read {
    const at = code[start..];
    const mod = at[0] >> 6;
    const rm = at[0] & 7;
    if (mod == 3) return .none;
    var i: usize = 1;
    var address: u64 = 0;
    var displaced = mod;
    if (rm == 4) {
        const sib = at[1];
        i += 1;
        const index = sib >> 3 & 7 | (rex & 2) << 2;
        const base = sib & 7 | (rex & 1) << 3;
        if (index != 4) address = gregs[by_number[index]] << @intCast(sib >> 6);
        if (sib & 7 == 5 and mod == 0) displaced = 2 else address +%= gregs[by_number[base]];
    } else if (rm == 5 and mod == 0) {
        const distance = std.mem.readInt(i32, at[1..5], .little);
        if (thread) return .unknown;
        return .{ .access = .{ .relative = .{ .end = start + 5, .distance = @bitCast(@as(i64, distance)) } }, .immediate = immediate };
    } else address = gregs[by_number[rm | (rex & 1) << 3]];
    const distance: i64 = switch (displaced) {
        0 => 0,
        1 => @as(i8, @bitCast(at[i])),
        else => std.mem.readInt(i32, at[i..][0..4], .little),
    };
    return .{ .access = .{ .one = .{ .address = address +% @as(u64, @bitCast(distance)), .thread = thread } } };
}

test "x86mem: where an instruction's operand is" {
    // rax 1000, rcx 2000, rdx 3000, rbx 4000, rsp 5000, rbp 6000, rsi 7000,
    // rdi 8000, r8 to r15 9000 and up.
    var gregs: [18]u64 = @splat(0);
    for (by_number, 1..) |place, n| gregs[place] = n * 1000;
    const Case = struct { []const u8, ?u64 };
    const cases = [_]Case{
        .{ &.{ 0x48, 0x83, 0x07, 0x01 }, 8000 }, // addq $1, (%rdi)
        .{ &.{ 0x48, 0x39, 0x37 }, 8000 }, // cmpq %rsi, (%rdi)
        .{ &.{ 0xf0, 0x48, 0xff, 0x00 }, 1000 }, // lock incq (%rax)
        .{ &.{ 0x8b, 0x45, 0xfc }, 5996 }, // movl -4(%rbp), %eax
        .{ &.{ 0x8b, 0x44, 0x24, 0x10 }, 5016 }, // movl 16(%rsp), %eax
        .{ &.{ 0x41, 0x8b, 0x04, 0x24 }, 13000 }, // movl (%r12), %eax
        .{ &.{ 0x43, 0x8b, 0x44, 0xe5, 0x08 }, 14000 + 13000 * 8 + 8 }, // movl 8(%r13,%r12,8), %eax
        .{ &.{ 0x8b, 0x04, 0x8d, 0x10, 0, 0, 0 }, 2000 * 4 + 16 }, // movl 16(,%rcx,4), %eax
        .{ &.{ 0x41, 0x0f, 0xb6, 0x80, 0, 1, 0, 0 }, 9256 }, // movzbl 256(%r8), %eax
        .{ &.{ 0xf0, 0x0f, 0xb1, 0x0a }, 3000 }, // lock cmpxchgl %ecx, (%rdx)
        .{ &.{ 0xf0, 0x48, 0x0f, 0xc7, 0x0e }, 7000 }, // lock cmpxchg16b (%rsi)
        .{ &.{ 0xc5, 0xfa, 0x6f, 0x03 }, 4000 }, // vmovdqu (%rbx), %xmm0
        .{ &.{ 0xc4, 0xc1, 0x7a, 0x6f, 0x03 }, 12000 }, // vmovdqu (%r11), %xmm0
        .{ &.{ 0xc4, 0xe2, 0x79, 0x18, 0x03 }, 4000 }, // vbroadcastss (%rbx), %xmm0
        .{ &.{ 0x48, 0x8d, 0x07 }, null }, // leaq (%rdi), %rax
        .{ &.{ 0x0f, 0x1f, 0x00 }, null }, // nopl (%rax)
        .{ &.{ 0xf3, 0x90 }, null }, // pause
        .{ &.{ 0x89, 0xc8 }, null }, // movl %ecx, %eax
        .{ &.{ 0x75, 0xfe }, null }, // jne
        .{ &.{ 0x0f, 0x85, 0, 0, 0, 0 }, null }, // jne, far
        .{ &.{0xc3}, null }, // ret
    };
    const at = struct {
        fn at(code: []const u8, g: [*]const u64) Access {
            var whole: [code_max + 9]u8 = @splat(0xcc);
            @memcpy(whole[0..code.len], code);
            return access(&whole, 0x10000, g);
        }
    }.at;
    for (cases) |c| {
        const got = at(c[0], &gregs);
        if (c[1]) |address| {
            try std.testing.expectEqual(address, got.one.address);
            try std.testing.expect(!got.one.thread);
        } else try std.testing.expectEqual(.none, std.meta.activeTag(got));
    }
    // movq %fs:(%rax), %rax; rep movsb, stosb, lodsq.
    try std.testing.expectEqual(Operand{ .address = 1000, .thread = true }, at(&.{ 0x64, 0x48, 0x8b, 0x00 }, &gregs).one);
    try std.testing.expectEqual([2]Operand{ .{ .address = 7000 }, .{ .address = 8000 } }, at(&.{ 0xf3, 0xa4 }, &gregs).two);
    try std.testing.expectEqual(8000, at(&.{ 0xf3, 0xaa }, &gregs).one.address);
    try std.testing.expectEqual(7000, at(&.{ 0x48, 0xad }, &gregs).one.address);
    // Repeated no times: nothing is touched.
    const count = gregs[14];
    gregs[14] = 0;
    try std.testing.expectEqual(.none, std.meta.activeTag(at(&.{ 0xf3, 0xaa }, &gregs)));
    try std.testing.expectEqual(8000, at(&.{0xaa}, &gregs).one.address);
    gregs[14] = count;
    // Relative to the instruction's end, whatever comes after the operand.
    for ([_][]const u8{
        &.{ 0x8b, 0x05, 16, 0, 0, 0 }, // movl 16(%rip), %eax
        &.{ 0xff, 0x25, 16, 0, 0, 0 }, // jmpq *16(%rip)
        &.{ 0x83, 0x3d, 16, 0, 0, 0, 1 }, // cmpl $1, 16(%rip)
        &.{ 0x48, 0xc7, 0x05, 16, 0, 0, 0, 1, 0, 0, 0 }, // movq $1, 16(%rip)
        &.{ 0x66, 0xc7, 0x05, 16, 0, 0, 0, 1, 0 }, // movw $1, 16(%rip)
        &.{ 0xf6, 0x05, 16, 0, 0, 0, 1 }, // testb $1, 16(%rip)
        &.{ 0xf7, 0x1d, 16, 0, 0, 0 }, // negl 16(%rip)
        &.{ 0x0f, 0xb6, 0x05, 16, 0, 0, 0 }, // movzbl 16(%rip), %eax
        &.{ 0x66, 0x0f, 0x70, 0x05, 16, 0, 0, 0, 1 }, // pshufd $1, 16(%rip), %xmm0
        &.{ 0xc4, 0xe3, 0x79, 0x0f, 0x05, 16, 0, 0, 0, 1 }, // vpalignr $1, 16(%rip), %xmm0, %xmm0
    }) |code| try std.testing.expectEqual(0x10000 + code.len + 16, at(code, &gregs).one.address);
    // A gather, a bit by register, AVX-512, xsave, an absolute address.
    for ([_][]const u8{
        &.{ 0xc4, 0xe2, 0x69, 0x90, 0x04, 0x08 },
        &.{ 0x0f, 0xab, 0x07 },
        &.{ 0x62, 0xf1, 0x7c, 0x48, 0x28, 0x07 },
        &.{ 0x0f, 0xae, 0x27 },
        &.{ 0x48, 0xa1, 0, 0, 0, 0, 0, 0, 0, 0 },
        &.{ 0x65, 0x8b, 0x07 },
    }) |code| try std.testing.expectEqual(.unknown, std.meta.activeTag(at(code, &gregs)));
}
