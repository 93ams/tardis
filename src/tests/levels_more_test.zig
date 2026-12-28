//! More of `elle`'s levels (revision 227).

const std = @import("std");
const testing = std.testing;
const elle = @import("../check/elle.zig");
const gpa = testing.allocator;

test "elle: a lost update of a list is named though another cycle is there too" {
    var h: elle.History = .init(gpa);
    defer h.deinit();
    const none: []const u64 = &.{};
    try h.finishIn(0, h.begin(), .committed, &.{ .{ .read = .{ .key = 1, .values = none } }, .{ .append = .{ .key = 1, .value = 2 } } });
    try h.finishIn(1, h.begin(), .committed, &.{ .{ .read = .{ .key = 1, .values = none } }, .{ .append = .{ .key = 1, .value = 3 } } });
    // Two that read each other's writes, on other keys.
    try h.finishIn(2, h.begin(), .committed, &.{ .{ .write = .{ .key = 5, .value = 1 } }, .{ .read_reg = .{ .key = 6, .value = 1 } } });
    try h.finishIn(3, h.begin(), .committed, &.{ .{ .write = .{ .key = 6, .value = 1 } }, .{ .read_reg = .{ .key = 5, .value = 1 } } });
    const report = try elle.check(gpa, &h, .{ .level = .snapshot_isolation });
    try testing.expect(report.found.contains(.g1c));
    try testing.expect(report.found.contains(.lost_update));
}

test "elle: an aborted write is not one a causal read can miss" {
    var h: elle.History = .init(gpa);
    defer h.deinit();
    try h.finishIn(0, h.begin(), .aborted, &.{.{ .write = .{ .key = 1, .value = 1 } }});
    try h.finishIn(1, h.begin(), .committed, &.{.{ .read_reg = .{ .key = 1, .value = 1 } }});
    try h.finishIn(1, h.begin(), .committed, &.{.{ .read_reg = .{ .key = 1, .value = null } }});
    for ([_]elle.Level{ .causal, .convergent_causal }) |level| {
        const report = try elle.check(gpa, &h, .{ .level = level });
        try testing.expect(report.found.contains(.aborted_read));
        try testing.expectEqual(1, report.found.count());
    }
}
