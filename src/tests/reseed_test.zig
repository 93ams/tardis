//! A process-wide `std.Io.Threaded`'s random generator, reseeded from each
//! run's seed (`Env.reseedThreaded`).

const std = @import("std");
const testing = std.testing;
const tardis = @import("../root.zig");
const Env = tardis.Env;

/// One blocking `Io` for the whole process, as a library's file layer
/// might keep (zusql's SQLite-file layer does).
var process_io: std.Io.Threaded = undefined;
var reseed = false;

/// Names a temporary file from the process-wide `Io`'s randomness, as such
/// a layer does, and creates it in the simulation: the name is in the trace.
fn namesATempFile(env: *Env) !void {
    if (reseed) env.reseedThreaded(&process_io);
    var raw: [4]u8 = undefined;
    process_io.io().random(&raw);
    var name: [16]u8 = undefined;
    const text = try std.fmt.bufPrint(&name, "tmp-{x}", .{std.mem.readInt(u32, &raw, .little)});
    var f = try env.dir.createFile(env.io, text, .{});
    f.close(env.io);
    try env.dir.deleteFile(env.io, text);
}

test "a process-wide Threaded's randomness makes a run differ from its repeat, unless reseeded from the run's seed" {
    process_io = .init(std.heap.page_allocator, .{});
    defer process_io.deinit();
    reseed = false;
    // Under the stray-call trap the generator's first seeding, from the
    // system, is a stray call, and that is reported first.
    if (tardis.check(testing.allocator, namesATempFile, .{
        .iterations = 8,
        .determinism_check_every = 1,
        .report = false,
    })) |_| return error.TestUnexpectedResult else |err| try testing.expect(err == error.NonDeterministic or err == error.StraySyscall);
    reseed = true;
    try tardis.check(testing.allocator, namesATempFile, .{ .iterations = 8, .determinism_check_every = 1 });
}
