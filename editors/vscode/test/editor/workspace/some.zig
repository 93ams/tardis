const std = @import("std");

test "fails until it is mended" {
    try std.testing.expect(false);
}

test "passes" {}
