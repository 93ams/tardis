//! Example: a lock kept as an object, taken with a conditional write
//! (`If-None-Match: *`): the one whose write creates the object holds it.
//!
//! The bug class: **a retry that is refused because the first try worked.**
//! The write is done and its answer is lost. The client tries again, and the
//! store says 412: there is such an object. The client concludes that
//! someone else has the lock, and nobody ever gives it back.
//!
//! The fix looks who holds the lock before it believes the 412.
//!
//! The property: when both have tried, one of them has the lock.

const std = @import("std");
const tardis = @import("tardis");
const http = std.http;
const Env = tardis.Env;

const Variant = enum { buggy, fixed };

pub const options: tardis.Options = .{ .nodes = 3, .iterations = 200 };

const Client = struct {
    http: http.Client,
    url: []const u8,
    name: []const u8,

    /// The status; what is read goes to `out`.
    fn ask(c: *Client, method: http.Method, body: ?[]const u8, headers: []const http.Header, out: *std.Io.Writer) !http.Status {
        for (0..10) |_| {
            if (c.http.fetch(.{ .location = .{ .url = c.url }, .method = method, .payload = body, .extra_headers = headers, .response_writer = out })) |result| {
                if (result.status.class() != .server_error and result.status != .too_many_requests) return result.status;
            } else |err| switch (err) {
                error.Canceled, error.OutOfMemory => |e| return e,
                else => {},
            }
            _ = out.consumeAll();
            try c.http.io.sleep(.fromMilliseconds(100), .awake);
        }
        return error.GaveUp;
    }

    fn lock(c: *Client, variant: Variant) !bool {
        var buffer: [512]u8 = undefined;
        var out: std.Io.Writer = .fixed(&buffer);
        const status = try c.ask(.PUT, c.name, &.{.{ .name = "if-none-match", .value = "*" }}, &out);
        if (status == .ok) return true;
        if (status != .precondition_failed) return error.Refused;
        // The whole difference.
        if (variant == .buggy) return false;
        while (true) {
            _ = out.consumeAll();
            if (try c.ask(.GET, null, &.{}, &out) != .ok) return error.Refused;
            // std's client does not mind an answer that is cut short.
            if (out.buffered().len == c.name.len) return std.mem.eql(u8, out.buffered(), c.name);
        }
    }
};

fn contend(env: *Env, variant: Variant, url: []const u8, name: []const u8, holds: *bool) void {
    var c: Client = .{ .http = .{ .allocator = env.allocator, .io = env.io }, .url = url, .name = name };
    defer c.http.deinit();
    holds.* = c.lock(variant) catch |err| std.debug.panic("{s}", .{@errorName(err)});
}

fn scenario(env: *Env, variant: Variant) !void {
    const io = env.io;
    const store = try tardis.services.ObjectStore.start(env, 1, .{});
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "{s}/locks/leader", .{store.http.url});
    var holds: [2]bool = @splat(false);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, contend, .{ env, variant, url, "ann", &holds[0] });
    try group.concurrent(io, contend, .{ env, variant, url, "bob", &holds[1] });
    try group.await(io);
    try env.always("one of the two has the lock", @intFromBool(holds[0]) + @as(u2, @intFromBool(holds[1])) == 1);
}

pub fn buggy(env: *Env) !void {
    return scenario(env, .buggy);
}

pub fn fixed(env: *Env) !void {
    return scenario(env, .fixed);
}

test "object_lock: a lock is taken, and its holder does not know" {
    var o = options;
    o.report = false;
    try std.testing.expectError(error.AssertionFailed, tardis.check(std.testing.allocator, buggy, o));
}

test "object_lock: the one who is refused looks who holds it" {
    try tardis.check(std.testing.allocator, fixed, options);
}
