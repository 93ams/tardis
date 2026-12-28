//! More of answered commands (`src/check/answers.zig`).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

test "answers: what was said is kept, whatever becomes of the caller's memory" {
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            var out = "out".*;
            var err = "err".*;
            _ = try env.answerProgram("x", &.{.{ .stdout = &out, .stderr = &err }});
            @memset(&out, '?');
            @memset(&err, '?');
            const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{"x"} });
            defer env.allocator.free(r.stdout);
            defer env.allocator.free(r.stderr);
            try testing.expectEqualStrings("out", r.stdout);
            try testing.expectEqualStrings("err", r.stderr);
        }
    }.body, .{ .iterations = 5, .report = false });
}
