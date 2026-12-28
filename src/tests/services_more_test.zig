//! More of the ready-made services (`src/check/services.zig`).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const services = tardis.services;
const http = std.http;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .nodes = 2, .iterations = 5, .swarm = false, .report = false };

/// One request, whole.
const Answer = struct {
    status: http.Status,
    body: []const u8,
    head: []const u8,

    fn header(a: *const Answer, name: []const u8) ?[]const u8 {
        var it: http.HeaderIterator = .init(a.head);
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

const Client = struct {
    env: *Env,
    client: http.Client,
    base: []const u8,
    arena: std.heap.ArenaAllocator,
    careful: bool = true,

    fn init(env: *Env, base: []const u8) Client {
        return .{ .env = env, .client = .{ .allocator = env.allocator, .io = env.io }, .base = base, .arena = .init(env.allocator) };
    }

    fn deinit(c: *Client) void {
        c.client.deinit();
        c.arena.deinit();
    }

    fn ask(c: *Client, method: http.Method, target: []const u8, headers: []const http.Header, body: ?[]const u8) !Answer {
        const a = c.arena.allocator();
        const uri = try std.Uri.parse(try std.fmt.allocPrint(a, "{s}{s}", .{ c.base, target }));
        var req = try c.client.request(method, uri, .{ .extra_headers = headers, .redirect_behavior = .unhandled, .headers = .{ .accept_encoding = .omit } });
        defer req.deinit();
        if (body) |b| {
            req.transfer_encoding = .{ .content_length = b.len };
            var w = try req.sendBodyUnflushed(&.{});
            try w.writer.writeAll(b);
            try w.end();
            try req.connection.?.flush();
        } else try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const head = try a.dupe(u8, response.head.bytes);
        const status = response.head.status;
        // Neither has a body, and std would wait for its end, also in
        // `deinit`.
        if (c.careful and (status == .no_content or status == .not_modified)) {
            req.reader.state = .ready;
            return .{ .status = status, .body = "", .head = head };
        }
        const length = response.head.content_length;
        var out: std.Io.Writer.Allocating = .init(a);
        _ = try response.reader(&.{}).streamRemaining(&out.writer);
        // Which std does not mind.
        if (method != .HEAD and out.written().len < length orelse 0) return error.Cut;
        return .{ .status = status, .body = out.written(), .head = head };
    }
};

fn expect(a: Answer, status: http.Status, body: []const u8) !void {
    try testing.expectEqual(status, a.status);
    try testing.expectEqualStrings(body, a.body);
}

fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const from = (std.mem.indexOf(u8, text, open) orelse return null) + open.len;
    return text[from .. std.mem.indexOfPos(u8, text, from, close) orelse return null];
}

fn upload(c: *Client, target: []const u8, completing: *std.ArrayList(u8)) ![]const u8 {
    const a = c.arena.allocator();
    const begun = try c.ask(.POST, try std.fmt.allocPrint(a, "{s}?uploads", .{target}), &.{}, "");
    const id = between(begun.body, "<UploadId>", "</UploadId>").?;
    try completing.appendSlice(a, "<CompleteMultipartUpload>");
    for ([_][]const u8{ "one ", "two" }, 1..) |bytes, n| {
        const p = try c.ask(.PUT, try std.fmt.allocPrint(a, "{s}?partNumber={d}&uploadId={s}", .{ target, n, id }), &.{}, bytes);
        try testing.expectEqual(http.Status.ok, p.status);
        try completing.print(a, "<Part><PartNumber>{d}</PartNumber><ETag>{s}</ETag></Part>", .{ n, p.header("etag").? });
    }
    try completing.appendSlice(a, "</CompleteMultipartUpload>");
    return std.fmt.allocPrint(a, "{s}?uploadId={s}", .{ target, id });
}

/// Says what it was asked.
fn echo(times: *u32, r: *const services.Request, out: *services.Response) !void {
    times.* += 1;
    out.body = try std.fmt.allocPrint(r.arena, "[{t} {s} {s}]", .{ r.method, r.target, r.body });
    if (std.mem.eql(u8, r.target, "/none")) out.status = .no_content;
}

test "services: a success lets the same request fail again" {
    const S = struct {
        fn body(env: *Env) !void {
            var times: u32 = 0;
            var faults: services.Faults = .none;
            faults.refuse_ppm = 1_000_000;
            _ = try services.Http.start(env, 1, &times, echo, .{ .faults = faults });
            var c: Client = .init(env, "http://10.0.0.2:80");
            defer c.deinit();
            for ([_]bool{ false, false, true, false, false, true }) |ok| {
                const a = try c.ask(.GET, "/a", &.{}, null);
                try testing.expectEqual(ok, a.status == .ok);
            }
            try testing.expectEqual(2, times);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a connection to be kept may be closed after its answer" {
    const S = struct {
        fn body(env: *Env) !void {
            var times: u32 = 0;
            var faults: services.Faults = .none;
            faults.close_idle_ppm = 1_000_000;
            _ = try services.Http.start(env, 1, &times, echo, .{ .faults = faults });
            const stream = try env.address(1, 80).connect(env.io, .{ .mode = .stream });
            defer stream.close(env.io);
            var w = stream.writer(env.io, &.{});
            try w.interface.writeAll("GET /a HTTP/1.1\r\n\r\n");
            // Read to the end, which comes long before the connection would
            // be closed for being idle.
            var r = stream.reader(env.io, &.{});
            var buffer: [2048]u8 = undefined;
            const started = env.nowNs();
            const got = buffer[0..try r.interface.readSliceShort(&buffer)];
            try testing.expect(std.mem.indexOf(u8, got, "connection: keep-alive") != null);
            try testing.expect(env.nowNs() - started < std.time.ns_per_s);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a copy can answer 200 and have failed" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            _ = try store.put("b/k", "kept");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            const copy: []const http.Header = &.{.{ .name = "x-amz-copy-source", .value = "/b/k" }};
            var faults: services.Faults = .none;
            faults.error_after_ppm = 1_000_000;
            store.http.options.faults = faults;
            const after = try c.ask(.PUT, "/b/after", copy, "");
            try testing.expectEqual(http.Status.ok, after.status);
            try testing.expect(std.mem.indexOf(u8, after.body, "<Code>InternalError</Code>") != null);
            try testing.expect(store.get("b/after") != null);
            faults = .none;
            faults.refuse_ppm = 1_000_000;
            store.http.options.faults = faults;
            const before = try c.ask(.PUT, "/b/before", copy, "");
            try testing.expectEqual(http.Status.ok, before.status);
            try testing.expect(std.mem.indexOf(u8, before.body, "<Code>InternalError</Code>") != null);
            try testing.expect(store.get("b/before") == null);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a range that ends before it begins is no range" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            _ = try store.put("b/k", "0123456789");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            try expect(try c.ask(.GET, "/b/k", &.{.{ .name = "Range", .value = "bytes=4-3" }}, null), .ok, "0123456789");
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a page that holds the last key says there is no more" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none, .short_page_ppm = 0 });
            for ([_][]const u8{ "k/a", "k/b", "k/c" }) |name| _ = try store.put(name, "x");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            for ([_][]const u8{ "/k?list-type=2", "/k?list-type=2&max-keys=3" }) |target| {
                const page = (try c.ask(.GET, target, &.{}, null)).body;
                try testing.expectEqualStrings("3", between(page, "<KeyCount>", "</KeyCount>").?);
                try testing.expectEqualStrings("false", between(page, "<IsTruncated>", "</IsTruncated>").?);
                try testing.expect(std.mem.indexOf(u8, page, "NextContinuationToken") == null);
            }
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a part named twice does not complete an upload" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            var parts: std.ArrayList(u8) = .empty;
            const target = try upload(&c, "/b/big", &parts);
            const from = std.mem.indexOf(u8, parts.items, "<Part>").?;
            const first = parts.items[from .. std.mem.indexOf(u8, parts.items, "</Part>").? + "</Part>".len];
            const twice = try std.fmt.allocPrint(c.arena.allocator(), "{s}{s}", .{ first, first });
            const got = try c.ask(.POST, target, &.{}, twice);
            try testing.expectEqual(http.Status.bad_request, got.status);
            try testing.expect(std.mem.indexOf(u8, got.body, "InvalidPartOrder") != null);
            try testing.expect(store.get("b/big") == null);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a delete on condition that there is nothing is not done" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            _ = try store.put("b/k", "kept");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            const got = try c.ask(.DELETE, "/b/k", &.{.{ .name = "if-none-match", .value = "*" }}, null);
            try testing.expectEqual(http.Status.not_implemented, got.status);
            try testing.expect(store.get("b/k") != null);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: If-Match with a star holds for any object that is there" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            _ = try store.put("b/k", "kept");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            const any: []const http.Header = &.{.{ .name = "if-match", .value = "*" }};
            try expect(try c.ask(.GET, "/b/k", any, null), .ok, "kept");
            try testing.expectEqual(http.Status.ok, (try c.ask(.PUT, "/b/k", any, "new")).status);
            try testing.expectEqualStrings("new", store.get("b/k").?.bytes);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}
