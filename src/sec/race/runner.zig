//! The test runner of an instrumented test (`build.zig`'s `addRaceTest`):
//! the test is an object, so that Zig links no sanitizer runtime of its
//! own, and `main.zig` is the program around it. It does what the standard
//! runner does without the build system's protocol, and takes no
//! arguments.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;

/// For `tardis_sec`: the standard library reports its accesses too.
pub const tardis_std_instrumented = {};

pub const std_options: std.Options = .{ .logFn = log };

var errors_logged: usize = 0;

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) errors_logged +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level))
        std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}

/// What the C library, which an instrumented object is built for, has.
fn environment() std.process.Environ {
    const Block = std.process.Environ.Block;
    if (Block == std.process.Environ.GlobalBlock) return .{ .block = .global };
    var len: usize = 0;
    while (std.c.environ[len] != null) len += 1;
    return .{ .block = .{ .slice = @ptrCast(std.c.environ[0..len :null]) } };
}

/// Runs every test; 0 when none failed.
export fn tardis_race_tests() c_int {
    testing.environ = environment();
    var failed: u32 = 0;
    var skipped: u32 = 0;
    for (builtin.test_functions) |t| {
        testing.allocator_instance = .init(std.heap.page_allocator, .{});
        testing.io_instance = .init(testing.allocator, .{ .environ = testing.environ });
        testing.log_level = .warn;
        errors_logged = 0;
        const result = t.func();
        testing.io_instance.deinit();
        const leaks = testing.allocator_instance.deinit();
        var bad = leaks != 0 or errors_logged != 0;
        if (result) |_| {} else |err| if (err == error.SkipZigTest) {
            skipped += 1;
        } else {
            bad = true;
            std.debug.print("{s}...FAIL ({t})\n", .{ t.name, err });
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
        }
        if (leaks != 0) std.debug.print("{s}...{d} leaked\n", .{ t.name, leaks });
        if (errors_logged != 0) std.debug.print("{s}...{d} errors logged\n", .{ t.name, errors_logged });
        failed += @intFromBool(bad);
    }
    const n = builtin.test_functions.len;
    if (failed > 0) std.debug.print("{d} of {d} tests failed, {d} skipped.\n", .{ failed, n, skipped });
    return @intFromBool(failed > 0);
}

/// `std.testing.fuzz` in such a test: its corpus, and the empty input.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
