//! Example: payments sent to an HTTP service, retried when it fails.
//!
//! The bug class: **a retry of something that was done.** An answer that
//! does not come, or a 502, says nothing about whether the payment was
//! made. The client sends it again, and the customer pays twice.
//!
//! The fix sends a key with each payment, the same for every try of it, and
//! the service makes one payment for each key.
//!
//! The property: each customer is charged once.

const std = @import("std");
const tardis = @import("tardis");
const services = tardis.services;
const http = std.http;
const Env = tardis.Env;

const Variant = enum { buggy, fixed };

pub const options: tardis.Options = .{ .nodes = 2, .iterations = 100 };

const payments = 3;

/// The service: `POST /charge/<customer>`.
const Bank = struct {
    charged: [payments]u32 = @splat(0),
    /// The keys it has seen, by customer.
    seen: [payments]bool = @splat(false),

    pub fn handle(bank: *Bank, r: *const services.Request, out: *services.Response) !void {
        const customer = try std.fmt.parseInt(usize, r.path()["/charge/".len..], 10);
        // A key it knows is answered as before, and nothing is charged.
        if (r.header("idempotency-key") != null) {
            if (bank.seen[customer]) return;
            bank.seen[customer] = true;
        }
        bank.charged[customer] += 1;
        out.status = .created;
    }
};

fn pay(client: *http.Client, variant: Variant, url: []const u8, key: []const u8) !void {
    for (0..10) |_| {
        // The whole difference: what tells the service that it is the same
        // payment.
        const headers: []const http.Header = if (variant == .fixed) &.{.{ .name = "idempotency-key", .value = key }} else &.{};
        if (client.fetch(.{ .location = .{ .url = url }, .method = .POST, .payload = "10.00", .extra_headers = headers })) |result| {
            if (result.status.class() == .success) return;
        } else |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => {},
        }
        try client.io.sleep(.fromMilliseconds(100), .awake);
    }
    return error.GaveUp;
}

fn scenario(env: *Env, variant: Variant) !void {
    var bank: Bank = .{};
    const api = try services.Http.start(env, 1, &bank, Bank.handle, .{});
    var client: http.Client = .{ .allocator = env.allocator, .io = env.io };
    defer client.deinit();
    for (0..payments) |customer| {
        var url: [64]u8 = undefined;
        var key: [16]u8 = undefined;
        try pay(&client, variant, try std.fmt.bufPrint(&url, "{s}/charge/{d}", .{ api.url, customer }), try std.fmt.bufPrint(&key, "payment-{d}", .{customer}));
        try env.always("a customer is charged once", bank.charged[customer] == 1);
    }
}

pub fn buggy(env: *Env) !void {
    return scenario(env, .buggy);
}

pub fn fixed(env: *Env) !void {
    return scenario(env, .fixed);
}

test "http_retry: a payment is made again after its answer was lost" {
    var o = options;
    o.report = false;
    try std.testing.expectError(error.AssertionFailed, tardis.check(std.testing.allocator, buggy, o));
}

test "http_retry: a key makes the tries one payment" {
    try tardis.check(std.testing.allocator, fixed, options);
}
