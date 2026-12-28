//! Where in the code under test an operation was made (`plan5.md` item 16;
//! revision 222): the innermost line of its stack that is neither std's nor
//! TARDIS's.
//!
//! During a run only the addresses are kept (`note`); the debug info is read
//! between runs (`resolve`), each address once in a campaign.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Frames of a stack that are looked at: std's and TARDIS's own are up to
/// some fifteen of them.
pub const depth_max = 40;
/// Distinct places; those past it count as unknown.
pub const places_max = 1 << 12;
const stacks_max = 1 << 14;
/// Of a task's stack left, for walking it: a debug build takes some 20 KiB.
pub const room = 64 * 1024;

/// A line of the code under test. Place 0 is "not known".
pub const Place = struct {
    /// Relative to the current directory if it is under it; `/` between
    /// directories.
    file: []const u8,
    line: u32,
};

pub const Places = struct {
    gpa: Allocator,
    text: std.heap.ArenaAllocator,
    stacks: std.AutoHashMapUnmanaged(u64, u16) = .empty,
    /// Per stack: its addresses one after another in `addresses`, and its
    /// place once it was looked for.
    ends: std.ArrayList(u32) = .empty,
    addresses: std.ArrayList(usize) = .empty,
    place_of: std.ArrayList(u16) = .empty,
    /// What was found for an address: its place, or null for one in std, in
    /// TARDIS or with no name.
    known: std.AutoHashMapUnmanaged(usize, ?u16) = .empty,
    places: std.ArrayList(Place) = .empty,
    /// Where std's libraries (its C libraries too) and TARDIS's sources are.
    own: ?[2][]const u8 = null,
    cwd: []const u8 = "",
    /// Stacks left out: too many, or no memory.
    lost: u32 = 0,
    /// Calls made with less than `room` of their task's stack left.
    no_room: u32 = 0,

    pub fn init(gpa: Allocator) Allocator.Error!Places {
        var p: Places = .{ .gpa = gpa, .text = .init(gpa) };
        errdefer p.deinit();
        try p.places.append(gpa, .{ .file = "", .line = 0 });
        // Stack 0: none.
        try p.ends.append(gpa, 0);
        try p.place_of.append(gpa, 0);
        return p;
    }

    pub fn deinit(p: *Places) void {
        p.stacks.deinit(p.gpa);
        p.ends.deinit(p.gpa);
        p.addresses.deinit(p.gpa);
        p.place_of.deinit(p.gpa);
        p.known.deinit(p.gpa);
        p.places.deinit(p.gpa);
        p.text.deinit();
        p.* = undefined;
    }

    /// A stack's number, for `placeOf` after the run.
    pub fn note(p: *Places, stack: []const usize) u16 {
        if (stack.len == 0) return 0;
        const h = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(stack));
        if (p.stacks.get(h)) |i| return i;
        return p.add(h, stack) catch {
            p.lost += 1;
            return 0;
        };
    }

    fn add(p: *Places, h: u64, stack: []const usize) !u16 {
        const n = p.ends.items.len;
        if (n == stacks_max) return error.TooMany;
        try p.stacks.ensureUnusedCapacity(p.gpa, 1);
        try p.ends.ensureUnusedCapacity(p.gpa, 1);
        try p.addresses.appendSlice(p.gpa, stack);
        p.ends.appendAssumeCapacity(@intCast(p.addresses.items.len));
        p.stacks.putAssumeCapacity(h, @intCast(n));
        return @intCast(n);
    }

    /// Between runs: finds the places of the stacks noted since the last
    /// time.
    pub fn resolve(p: *Places) Allocator.Error!void {
        if (p.place_of.items.len == p.ends.items.len) return;
        // As `std.debug` reads it for a stack trace.
        const io = std.Options.debug_io;
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        if (p.own == null) try p.findOwn(io);
        while (p.place_of.items.len < p.ends.items.len) {
            const i = p.place_of.items.len;
            const place = for (p.addresses.items[p.ends.items[i - 1]..p.ends.items[i]]) |address| {
                if (address == 0) continue;
                if (try p.find(io, address)) |found| break found;
            } else 0;
            try p.place_of.append(p.gpa, place);
        }
    }

    pub fn placeOf(p: *const Places, stack: u16) u16 {
        return p.place_of.items[stack];
    }

    fn find(p: *Places, io: Io, address: usize) Allocator.Error!?u16 {
        const e = try p.known.getOrPut(p.gpa, address);
        if (e.found_existing) return e.value_ptr.*;
        e.value_ptr.* = null;
        var arena: std.heap.ArenaAllocator = .init(names);
        defer arena.deinit();
        // The call, not what comes after it.
        for (symbolsAt(io, arena.allocator(), address - 1)) |sym| {
            const at = sym.source_location orelse continue;
            if (at.line == 0) continue;
            const path = try slashed(arena.allocator(), at.file_name);
            if (p.isOwn(path)) continue;
            const short = if (p.cwd.len > 0 and path.len > p.cwd.len + 1 and std.mem.startsWith(u8, path, p.cwd) and path[p.cwd.len] == '/') path[p.cwd.len + 1 ..] else path;
            const found = try p.placeAt(short, @intCast(at.line));
            e.value_ptr.* = found;
            return found;
        }
        return null;
    }

    fn placeAt(p: *Places, file: []const u8, line: u32) Allocator.Error!u16 {
        for (p.places.items[1..], 1..) |x, i| if (x.line == line and std.mem.eql(u8, x.file, file)) return @intCast(i);
        if (p.places.items.len == places_max) return 0;
        const own = for (p.places.items) |x| {
            if (std.mem.eql(u8, x.file, file)) break x.file;
        } else try p.text.allocator().dupe(u8, file);
        try p.places.append(p.gpa, .{ .file = own, .line = line });
        return @intCast(p.places.items.len - 1);
    }

    fn isOwn(p: *const Places, path: []const u8) bool {
        const lib, const mine = p.own.?;
        if (lib.len > 0 and std.mem.startsWith(u8, path, lib)) return true;
        // TARDIS's tests are code under test.
        return mine.len > 0 and std.mem.startsWith(u8, path, mine) and std.mem.indexOf(u8, path[mine.len..], "tests/") == null;
    }

    fn findOwn(p: *Places, io: Io) Allocator.Error!void {
        const a = p.text.allocator();
        if (std.process.currentPathAlloc(io, a)) |cwd| {
            p.cwd = try slashed(a, cwd);
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        const lib = try p.directoryOf(io, @intFromPtr(&std.debug.defaultPanic), "/std/debug.zig");
        const mine = try p.directoryOf(io, @intFromPtr(&noted), "/search/places.zig");
        p.own = .{ lib, mine };
    }

    /// The directory (with its `/`) in which `name` holds the function at
    /// `address`; "" if the debug info does not say.
    fn directoryOf(p: *Places, io: Io, address: usize, name: []const u8) Allocator.Error![]const u8 {
        var arena: std.heap.ArenaAllocator = .init(names);
        defer arena.deinit();
        for (symbolsAt(io, arena.allocator(), address)) |sym| {
            const at = sym.source_location orelse continue;
            const path = try slashed(arena.allocator(), at.file_name);
            if (std.mem.endsWith(u8, path, name)) return p.text.allocator().dupe(u8, path[0 .. path.len - name.len + 1]);
        }
        return "";
    }
};

/// Something with an address in this file.
noinline fn noted() void {
    std.mem.doNotOptimizeAway(@returnAddress());
}

fn slashed(a: Allocator, path: []const u8) Allocator.Error![]u8 {
    const copy = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, copy, '\\', '/');
    return copy;
}

/// For what the debug info's names are read into: not the caller's allocator,
/// which may take a stack trace of its own (`std.testing.allocator` does)
/// while the lock of the debug info is held.
const names = std.heap.page_allocator;

/// The functions at an address, the innermost of the inlined ones first.
fn symbolsAt(io: Io, a: Allocator, address: usize) []const std.debug.Symbol {
    if (std.debug.SelfInfo == void) return &.{} else {
        const info = std.debug.getSelfDebugInfo() catch return &.{};
        const symbol_allocator = std.debug.getDebugInfoAllocator();
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        defer symbols.deinit(symbol_allocator);
        info.getSymbols(io, symbol_allocator, a, address, true, &symbols) catch return &.{};
        return a.dupe(std.debug.Symbol, symbols.items) catch &.{};
    }
}

test "a place is the innermost line outside std and TARDIS, and is the same for the same line" {
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing or std.debug.SelfInfo == void) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var p: Places = try .init(gpa);
    defer p.deinit();
    var buf: [depth_max]usize = undefined;
    // Every frame of this one is TARDIS's or std's: this file is no test
    // file (the compiler's test runner is std's too).
    const here = p.note(std.debug.captureCurrentStackTrace(.{}, &buf).return_addresses);
    try std.testing.expect(here != 0);
    try std.testing.expectEqual(here, p.note(std.mem.sliceTo(&buf, 0)[0..p.ends.items[1]]));
    try std.testing.expectEqual(@as(u16, 0), p.note(&.{}));
    try p.resolve();
    try std.testing.expect(p.own.?[0].len > 0 and p.own.?[1].len > 0);
    try std.testing.expectEqual(@as(u16, 0), p.placeOf(here));
    try std.testing.expect(p.isOwn(try std.fmt.allocPrint(p.text.allocator(), "{s}std/Io/File.zig", .{p.own.?[0]})));
    try std.testing.expect(!p.isOwn(try std.fmt.allocPrint(p.text.allocator(), "{s}tests/directed_test.zig", .{p.own.?[1]})));
    const a = try p.placeAt("a.zig", 7);
    try std.testing.expectEqual(a, try p.placeAt("a.zig", 7));
    try std.testing.expect(a != try p.placeAt("a.zig", 8));
}
