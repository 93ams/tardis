//! The ready-made services (`src/check/services.zig`, plan5.md item 26),
//! used through the standard library's HTTP client.

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const services = tardis.services;
const http = std.http;
const testing = std.testing;
const gpa = testing.allocator;

const quiet: tardis.Options = .{ .nodes = 2, .iterations = 20, .swarm = false, .report = false };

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

/// Counts what it is asked to add.
const Counter = struct {
    total: u64 = 0,
    times: u32 = 0,

    fn handle(c: *Counter, r: *const services.Request, out: *services.Response) !void {
        if (r.method == .POST and std.mem.eql(u8, r.path(), "/add")) {
            c.times += 1;
            c.total += std.fmt.parseInt(u64, r.body, 10) catch {
                out.status = .bad_request;
                return;
            };
        } else if (!std.mem.eql(u8, r.path(), "/total")) {
            out.* = .{ .status = .not_found, .body = try r.query("why") orelse "" };
            return;
        }
        out.* = .{
            .body = try std.fmt.allocPrint(r.arena, "{d}", .{c.total}),
            .headers = &.{.{ .name = "x-answered-by", .value = "counter" }},
        };
    }
};

test "services: a handler answers the standard library's client, on one connection" {
    const S = struct {
        fn body(env: *Env) !void {
            var counter: Counter = .{};
            const api = try services.Http.start(env, 1, &counter, Counter.handle, .{ .faults = .none });
            var c: Client = .init(env, api.url);
            defer c.deinit();
            try expect(try c.ask(.POST, "/add", &.{}, "5"), .ok, "5");
            const got = try c.ask(.POST, "/add", &.{}, "7");
            try expect(got, .ok, "12");
            try testing.expectEqualStrings("counter", got.header("X-Answered-By").?);
            try expect(try c.ask(.GET, "/total", &.{}, null), .ok, "12");
            try expect(try c.ask(.HEAD, "/total", &.{}, null), .ok, "");
            try expect(try c.ask(.GET, "/other?x=1&why=a%20b+c%26&y", &.{}, null), .not_found, "a b c&");
            try expect(try c.ask(.POST, "/add", &.{}, "no"), .bad_request, "");
            try testing.expectEqual(@as(u64, 6), api.done);
            try testing.expectEqual(@as(usize, 1), c.client.connection_pool.free_len);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a body over the limit and a request that is none are refused" {
    const S = struct {
        fn body(env: *Env) !void {
            var counter: Counter = .{};
            const api = try services.Http.start(env, 1, &counter, Counter.handle, .{ .faults = .none, .body_bytes_max = 8 });
            var c: Client = .init(env, api.url);
            defer c.deinit();
            try expect(try c.ask(.POST, "/add", &.{}, "00000001"), .ok, "1");
            try expect(try c.ask(.POST, "/add", &.{}, "000000001"), .payload_too_large, "");
            const stream = try env.address(1, 80).connect(env.io, .{ .mode = .stream });
            defer stream.close(env.io);
            var w = stream.writer(env.io, &.{});
            try w.interface.writeAll("nonsense\r\n\r\n");
            var in: [256]u8 = undefined;
            var r = stream.reader(env.io, &in);
            try testing.expect(std.mem.startsWith(u8, try r.interface.takeDelimiterExclusive('\r'), "HTTP/1.1 400 "));
            try testing.expectEqual(@as(u64, 1), api.done);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

/// The kinds of failure seen across the runs of a test.
var kinds: std.EnumSet(services.Failure) = .empty;

test "services: every failure is one the client sees, and is or is not done as it says" {
    const S = struct {
        fn body(env: *Env) !void {
            var counter: Counter = .{};
            const api = try services.Http.start(env, 1, &counter, Counter.handle, .{ .faults = .{
                .refuse_ppm = 100_000,
                .rate_limit_ppm = 100_000,
                .lose_ppm = 100_000,
                .error_after_ppm = 100_000,
                .cut_ppm = 100_000,
            } });
            var c: Client = .init(env, api.url);
            defer c.deinit();
            var in_a_row: u32 = 0;
            for (0..12) |_| {
                const before = api.failures;
                const done = counter.times;
                const answer = c.ask(.POST, "/add", &.{}, "1");
                var failure: ?services.Failure = null;
                for (std.enums.values(services.Failure)) |f| {
                    if (api.failures.get(f) == before.get(f)) continue;
                    // The client asks again by itself when a kept
                    // connection was closed: no answer is not one failure.
                    failure = f;
                    kinds.insert(f);
                }
                if (failure == null) {
                    in_a_row = 0;
                    // At most the idle connection closed under it.
                    if (answer) |a| try testing.expect(a.status == .ok) else |_| {}
                    continue;
                }
                in_a_row += 1;
                try testing.expect(in_a_row <= 2);
                switch (failure.?) {
                    .refused => try testing.expect((try answer).status.class() == .server_error and counter.times == done),
                    .rate_limited => {
                        try testing.expect((try answer).status == .too_many_requests and counter.times == done);
                        try testing.expectEqualStrings("1", (try answer).header("retry-after").?);
                    },
                    .error_after => try testing.expect((try answer).status.class() == .server_error and counter.times == done + 1),
                    .lost, .cut => try testing.expect(std.meta.isError(answer) and counter.times == done + 1),
                    .hung => unreachable,
                }
            }
        }
    };
    kinds = .empty;
    var o = quiet;
    o.iterations = 60;
    o.report = true;
    try tardis.check(gpa, S.body, o);
    try testing.expectEqual(@as(usize, 5), kinds.count());
}

test "services: a client that waits for ever for an answer is found" {
    const S = struct {
        fn body(env: *Env) !void {
            var counter: Counter = .{};
            const api = try services.Http.start(env, 1, &counter, Counter.handle, .{ .faults = .{ .hang_ppm = 300_000 } });
            var c: Client = .init(env, api.url);
            defer c.deinit();
            _ = c.ask(.GET, "/total", &.{}, null) catch {};
        }
    };
    try testing.expectError(error.Deadlock, tardis.check(gpa, S.body, quiet));
}

fn between(text: []const u8, open: []const u8, close: []const u8) ?[]const u8 {
    const from = (std.mem.indexOf(u8, text, open) orelse return null) + open.len;
    return text[from .. std.mem.indexOfPos(u8, text, from, close) orelse return null];
}

test "services: an object store: objects, conditions, ranges, copies" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            try testing.expectEqual(http.Status.not_found, (try c.ask(.GET, "/b/a%20key", &.{}, null)).status);
            const first = try c.ask(.PUT, "/b/a%20key", &.{.{ .name = "If-None-Match", .value = "*" }}, "0123456789");
            try expect(first, .ok, "");
            // The MD5 of the bytes, as S3 gives it.
            const etag = first.header("etag").?;
            try testing.expectEqualStrings("\"781e5e245d69b566979b86e28d23f2c7\"", etag);
            try testing.expectEqualStrings("0123456789", store.get("b/a key").?.bytes);
            try testing.expectEqual(http.Status.precondition_failed, (try c.ask(.PUT, "/b/a%20key", &.{.{ .name = "If-None-Match", .value = "*" }}, "x")).status);

            const got = try c.ask(.GET, "/b/a%20key", &.{}, null);
            try expect(got, .ok, "0123456789");
            try testing.expectEqualStrings(etag, got.header("ETag").?);
            const head = try c.ask(.HEAD, "/b/a%20key", &.{}, null);
            try testing.expectEqualStrings("10", head.header("content-length").?);
            try expect(try c.ask(.GET, "/b/a%20key", &.{.{ .name = "If-None-Match", .value = etag }}, null), .not_modified, "");
            try testing.expectEqual(http.Status.precondition_failed, (try c.ask(.GET, "/b/a%20key", &.{.{ .name = "If-Match", .value = "\"0\"" }}, null)).status);
            for ([_]struct { []const u8, http.Status, []const u8 }{
                .{ "bytes=2-4", .partial_content, "234" },
                .{ "bytes=7-", .partial_content, "789" },
                .{ "bytes=-3", .partial_content, "789" },
                .{ "bytes=-30", .partial_content, "0123456789" },
                .{ "bytes=8-99", .partial_content, "89" },
                .{ "bytes=4-2", .ok, "0123456789" },
                .{ "lines=1-2", .ok, "0123456789" },
            }) |x| try expect(try c.ask(.GET, "/b/a%20key", &.{.{ .name = "Range", .value = x[0] }}, null), x[1], x[2]);
            try testing.expectEqualStrings("bytes 2-4/10", (try c.ask(.GET, "/b/a%20key", &.{.{ .name = "Range", .value = "bytes=2-4" }}, null)).header("content-range").?);
            try testing.expectEqual(http.Status.range_not_satisfiable, (try c.ask(.GET, "/b/a%20key", &.{.{ .name = "Range", .value = "bytes=10-" }}, null)).status);

            // A write if the object is still the one read.
            try testing.expectEqual(http.Status.ok, (try c.ask(.PUT, "/b/a%20key", &.{.{ .name = "If-Match", .value = etag }}, "new")).status);
            try testing.expectEqual(http.Status.precondition_failed, (try c.ask(.PUT, "/b/a%20key", &.{.{ .name = "If-Match", .value = etag }}, "newer")).status);
            try testing.expectEqual(http.Status.not_found, (try c.ask(.PUT, "/b/none", &.{.{ .name = "If-Match", .value = etag }}, "x")).status);

            const copied = try c.ask(.PUT, "/b/copy", &.{.{ .name = "x-amz-copy-source", .value = "/b/a%20key" }}, "");
            try testing.expect(between(copied.body, "<ETag>", "</ETag>") != null);
            try testing.expectEqualStrings("new", store.get("b/copy").?.bytes);
            try testing.expectEqual(@as(u64, 3), store.changes);
            try expect(try c.ask(.DELETE, "/b/copy", &.{}, null), .no_content, "");
            try expect(try c.ask(.DELETE, "/b/copy", &.{}, null), .no_content, "");
            try testing.expect(store.get("b/copy") == null);
            try testing.expectEqual(http.Status.not_implemented, (try c.ask(.PUT, "/b", &.{}, "")).status);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: an object store's lists, in pages" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none, .page_max = 3, .short_page_ppm = 400_000 });
            const keys = [_][]const u8{ "a", "b/1", "b/2", "b<&>", "c/1", "c/2", "d" };
            for ([_]usize{ 3, 0, 6, 2, 1, 5, 4 }) |i| _ = try store.put(try std.fmt.allocPrint(env.sim.fuzz_arena.allocator(), "k/{s}", .{keys[i]}), "x");
            _ = try store.put("kk/other", "x");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            try expectList(&c, "/k?list-type=2", "a b/1 b/2 b&lt;&amp;&gt; c/1 c/2 d ");
            try expectList(&c, "/k?list-type=2&prefix=b%2F", "b/1 b/2 ");
            try expectList(&c, "/k/?list-type=2&start-after=b%2F2", "b&lt;&amp;&gt; c/1 c/2 d ");
            try expectList(&c, "/k?list-type=2&delimiter=/", "a b/ b&lt;&amp;&gt; c/ d ");
            try expectList(&c, "/k?list-type=2&delimiter=/&max-keys=1", "a b/ b&lt;&amp;&gt; c/ d ");
            try expectList(&c, "/none?list-type=2", "");
            try testing.expect(between((try c.ask(.GET, "/k?list-type=2&max-keys=0", &.{}, null)).body, "<IsTruncated>false", ">") != null);
        }

        fn expectList(c: *Client, target: []const u8, want: []const u8) !void {
            const a = c.arena.allocator();
            var all: std.ArrayList([]const u8) = .empty;
            var token: ?[]const u8 = null;
            while (true) {
                const page = (try c.ask(.GET, if (token) |t| try std.fmt.allocPrint(a, "{s}&continuation-token={s}", .{ target, t }) else target, &.{}, null)).body;
                var n: usize = 0;
                var rest = page;
                // Keys, then common prefixes.
                for ([_][2][]const u8{ .{ "<Key>", "</Key>" }, .{ "<CommonPrefixes><Prefix>", "</Prefix>" } }) |tag| {
                    while (between(rest, tag[0], tag[1])) |key| : (n += 1) {
                        try all.append(a, key);
                        rest = rest[std.mem.indexOf(u8, rest, tag[0]).? + tag[0].len ..];
                    }
                }
                try testing.expect(n <= 3);
                try testing.expectEqualStrings(between(page, "<KeyCount>", "</KeyCount>").?, try std.fmt.allocPrint(a, "{d}", .{n}));
                if (std.mem.eql(u8, between(page, "<IsTruncated>", "</IsTruncated>").?, "false")) break;
                const raw = between(page, "<NextContinuationToken>", "</NextContinuationToken>").?;
                token = if (std.mem.eql(u8, raw, "b&lt;&amp;&gt;")) "b%3C%26%3E" else raw;
            }
            std.mem.sort([]const u8, all.items, {}, struct {
                fn less(_: void, x: []const u8, y: []const u8) bool {
                    return std.mem.lessThan(u8, if (std.mem.startsWith(u8, x, "b&")) "b<" else x, if (std.mem.startsWith(u8, y, "b&")) "b<" else y);
                }
            }.less);
            var got: std.ArrayList(u8) = .empty;
            for (all.items) |k| try got.print(a, "{s} ", .{k});
            try testing.expectEqualStrings(want, got.items);
        }
    };
    try tardis.check(gpa, S.body, quiet);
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

test "services: an upload in parts is one object when it is completed, and not before" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            var parts: std.ArrayList(u8) = .empty;
            const target = try upload(&c, "/b/big", &parts);
            try testing.expect(store.get("b/big") == null);
            try testing.expectEqual(http.Status.bad_request, (try c.ask(.POST, target, &.{}, "<Part><PartNumber>3</PartNumber><ETag>\"0\"</ETag></Part>")).status);
            for (0..2) |_| {
                const done = try c.ask(.POST, target, &.{}, parts.items);
                try testing.expect(std.mem.endsWith(u8, between(done.body, "<ETag>", "</ETag>").?, "-2\""));
                try testing.expectEqualStrings("one two", store.get("b/big").?.bytes);
                try testing.expectEqual(@as(u64, 1), store.changes);
            }
            try testing.expectEqual(http.Status.not_found, (try c.ask(.DELETE, target, &.{}, null)).status);
            var others: std.ArrayList(u8) = .empty;
            const other = try upload(&c, "/b/other", &others);
            var lasts: std.ArrayList(u8) = .empty;
            const last = try upload(&c, "/b/last", &lasts);
            // Under its own name only.
            const a = c.arena.allocator();
            const id = other[std.mem.indexOfScalar(u8, other, '?').?..];
            try testing.expectEqual(http.Status.not_found, (try c.ask(.DELETE, try std.fmt.allocPrint(a, "/b/last{s}", .{id}), &.{}, null)).status);
            try testing.expectEqual(http.Status.not_found, (try c.ask(.PUT, try std.fmt.allocPrint(a, "/b/last{s}&partNumber=1", .{id}), &.{}, "x")).status);
            try testing.expectEqual(http.Status.no_content, (try c.ask(.DELETE, other, &.{}, null)).status);
            try testing.expectEqual(http.Status.not_found, (try c.ask(.POST, other, &.{}, others.items)).status);
            // One begun after that is another.
            var news: std.ArrayList(u8) = .empty;
            const new = try upload(&c, "/b/new", &news);
            try testing.expectEqual(http.Status.bad_request, (try c.ask(.POST, last, &.{}, "<Part><PartNumber>1</PartNumber><ETag>*</ETag></Part>")).status);
            // Quotes as Go writes them, and as others do.
            const go = try std.mem.replaceOwned(u8, a, lasts.items, "\"", "&#34;");
            try testing.expect(between((try c.ask(.POST, last, &.{}, go)).body, "<ETag>", "</ETag>") != null);
            const others_do = try std.mem.replaceOwned(u8, a, news.items, "\"", "&quot;");
            try testing.expect(between((try c.ask(.POST, new, &.{}, others_do)).body, "<ETag>", "</ETag>") != null);
            try testing.expectEqualStrings("one two", store.get("b/last").?.bytes);
            try testing.expectEqualStrings("one two", store.get("b/new").?.bytes);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

/// Answers 200 with an error in them: of uploads that were not completed,
/// and of ones that were.
var late: [2]u32 = @splat(0);

test "services: a completed upload can answer 200 and have failed" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            var parts: std.ArrayList(u8) = .empty;
            const target = try upload(&c, "/b/big", &parts);
            store.http.options.faults = .{ .refuse_ppm = 300_000, .error_after_ppm = 300_000, .rate_limit_ppm = 0, .lose_ppm = 0, .cut_ppm = 0, .close_idle_ppm = 0 };
            for (0..3) |_| {
                const done = try c.ask(.POST, target, &.{}, parts.items);
                try testing.expectEqual(http.Status.ok, done.status);
                const is = store.get("b/big") != null;
                if (std.mem.indexOf(u8, done.body, "<Error><Code>InternalError</Code>") != null) {
                    late[@intFromBool(is)] += 1;
                } else return testing.expect(is);
            }
            // At most two failures in a row.
            return error.NeverCompleted;
        }
    };
    late = @splat(0);
    try tardis.check(gpa, S.body, quiet);
    try testing.expect(late[0] > 0 and late[1] > 0);
}

test "services: they go on after a crash of their node, with what was stored" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            try expect(try c.ask(.PUT, "/b/k", &.{}, "kept"), .ok, "");
            env.crashNode(1, .power_loss);
            try testing.expect(std.meta.isError(c.ask(.GET, "/b/k", &.{}, null)));
            try store.restart();
            try env.io.sleep(.fromMilliseconds(1), .awake);
            try expect(try c.ask(.GET, "/b/k", &.{}, null), .ok, "kept");
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

/// What comes back on one connection for `sent`, until it is closed or
/// quiet for a while.
fn wire(env: *Env, sent: []const u8, buffer: []u8) ![]const u8 {
    const io = env.io;
    const stream = try env.address(1, 80).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(sent);
    try stream.shutdown(io, .send);
    var r = stream.reader(io, &.{});
    const n = try r.interface.readSliceShort(buffer);
    return buffer[0..n];
}

/// Says what it was asked.
fn echo(times: *u32, r: *const services.Request, out: *services.Response) !void {
    times.* += 1;
    out.body = try std.fmt.allocPrint(r.arena, "[{t} {s} {s}]", .{ r.method, r.target, r.body });
    if (std.mem.eql(u8, r.target, "/none")) out.status = .no_content;
}

test "services: requests on the wire are read as HTTP says" {
    const S = struct {
        fn body(env: *Env) !void {
            var times: u32 = 0;
            _ = try services.Http.start(env, 1, &times, echo, .{ .faults = .none });
            var buffer: [2048]u8 = undefined;
            for ([_]struct { []const u8, []const []const u8 }{
                // No length is no body, for every method.
                .{ "POST /a HTTP/1.1\r\nhost: x\r\n\r\nGET /b HTTP/1.1\r\n\r\n", &.{ "[POST /a ]", "[GET /b ]" } },
                // A body is read, for every method.
                .{ "DELETE /a HTTP/1.1\r\ncontent-length: 5\r\n\r\nhelloGET /b HTTP/1.1\r\n\r\n", &.{ "[DELETE /a hello]", "[GET /b ]" } },
                .{ "PUT /a HTTP/1.1\r\ntransfer-encoding: chunked\r\n\r\n3\r\nabc\r\n2\r\nde\r\n0\r\n\r\nGET /b HTTP/1.1\r\n\r\n", &.{ "[PUT /a abcde]", "[GET /b ]" } },
                .{ "POST /a HTTP/1.1\r\nExpect: 100-Continue\r\ncontent-length: 1\r\n\r\nx", &.{ "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n", "[POST /a x]" } },
                .{ "POST /a HTTP/1.1\r\nexpect: more\r\ncontent-length: 1\r\n\r\n", &.{"HTTP/1.1 417 Expectation Failed\r\nconnection: close\r\ncontent-length: 0\r\n\r\n"} },
                .{ "GET /a HTTP/1.0\r\n\r\n", &.{ "connection: close\r\n", "[GET /a ]" } },
                .{ "GET /a HTTP/1.0\r\nconnection: keep-alive\r\n\r\nGET /b HTTP/1.1\r\nconnection: close\r\n\r\n", &.{ "connection: keep-alive\r\n", "[GET /a ]", "connection: close\r\n", "[GET /b ]" } },
                .{ "GET /none HTTP/1.1\r\n\r\nHEAD /b HTTP/1.1\r\n\r\n", &.{ "HTTP/1.1 204 No Content\r\nconnection: keep-alive\r\n\r\nHTTP/1.1 200 OK\r\n", "content-length: 10\r\n\r\n" } },
            }) |x| {
                times = 0;
                var rest = try wire(env, x[0], &buffer);
                errdefer std.debug.print("{s}\n-> {s}\n", .{ x[0], rest });
                for (x[1]) |want| rest = rest[(std.mem.indexOf(u8, rest, want) orelse return error.NotAnswered) + want.len ..];
                try testing.expectEqualStrings("", rest);
            }
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: an object store does not do what it does not know" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            const kept = try store.put("b/k", "kept");
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            for ([_]struct { http.Method, []const u8, []const http.Header }{
                .{ .PUT, "/b/k?tagging", &.{} },
                .{ .DELETE, "/b/k?tagging", &.{} },
                .{ .GET, "/b/k?acl", &.{} },
                .{ .GET, "/b/k?uploadId=upload-1", &.{} },
                .{ .PUT, "/b/k", &.{.{ .name = "if-unmodified-since", .value = "x" }} },
                .{ .PUT, "/b/k", &.{ .{ .name = "x-amz-copy-source", .value = "/b/k" }, .{ .name = "x-amz-copy-source-if-match", .value = "x" } } },
                .{ .GET, "/b?list-type=2&fetch-owner=true", &.{} },
                .{ .DELETE, "/b?website", &.{} },
            }) |x| {
                errdefer std.debug.print("{t} {s}\n", .{ x[0], x[1] });
                try testing.expectEqual(http.Status.not_implemented, (try c.ask(x[0], x[1], x[2], if (x[0] == .PUT) "new" else null)).status);
            }
            try testing.expectEqual(@as(u64, 1), store.changes);
            // A signed URL, and what an SDK says of itself, are no matter.
            try expect(try c.ask(.GET, "/b/k?X-Amz-Signature=00&x-id=GetObject", &.{}, null), .ok, "kept");
            // A lock given back only by the one who has it.
            try testing.expectEqual(http.Status.precondition_failed, (try c.ask(.DELETE, "/b/k", &.{.{ .name = "if-match", .value = "\"0\"" }}, null)).status);
            try testing.expect(store.get("b/k") != null);
            try testing.expectEqual(http.Status.no_content, (try c.ask(.DELETE, "/b/k", &.{.{ .name = "if-match", .value = kept.etag }}, null)).status);
            try testing.expect(store.get("b/k") == null);
            // The MD5 of nothing.
            try testing.expectEqual(http.Status.bad_request, (try c.ask(.PUT, "/b/m", &.{.{ .name = "content-md5", .value = "1B2M2Y8AsgTpgAmY7PhCfg==" }}, "x")).status);
            try testing.expectEqual(http.Status.ok, (try c.ask(.PUT, "/b/m", &.{.{ .name = "content-md5", .value = "1B2M2Y8AsgTpgAmY7PhCfg==" }}, "")).status);
            _ = try store.put("e/a <b>", "x");
            const list = try c.ask(.GET, "/e?list-type=2&encoding-type=url", &.{}, null);
            try testing.expectEqualStrings("a%20%3Cb%3E", between(list.body, "<Key>", "</Key>").?);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a service with no files left to open waits for them" {
    const S = struct {
        fn body(env: *Env) !void {
            env.setResourceLimits(.{ .open_files = 4 });
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none, .idle_ns = std.time.ns_per_s });
            _ = try store.put("b/k", "kept");
            var clients: [4]Client = undefined;
            for (&clients) |*c| c.* = .init(env, store.http.url);
            defer for (&clients) |*c| c.deinit();
            // Each keeps its connection; the first ones run out of time.
            for (&clients) |*c| try expect(try c.ask(.GET, "/b/k", &.{}, null), .ok, "kept");
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "services: a connection left alone is closed" {
    const S = struct {
        fn body(env: *Env) !void {
            const store = try services.ObjectStore.start(env, 1, .{ .faults = .none });
            var c: Client = .init(env, store.http.url);
            defer c.deinit();
            // std's client waits for a body here that does not come.
            c.careful = false;
            const started = env.nowNs();
            try expect(try c.ask(.DELETE, "/b/k", &.{}, null), .no_content, "");
            const s = std.time.ns_per_s;
            try testing.expect(env.nowNs() - started >= 20 * s and env.nowNs() - started < 41 * s);
            try testing.expectEqual(http.Status.not_found, (try c.ask(.GET, "/b/k", &.{}, null)).status);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "lookup: an address is its own answer" {
    const S = struct {
        fn body(env: *Env) !void {
            const io = env.io;
            var server = try env.address(0, 700).listen(io, .{});
            defer server.deinit(io);
            const stream = try (try std.Io.net.HostName.init("10.0.0.1")).connect(io, 700, .{ .mode = .stream });
            stream.close(io);
            var buffer: [4]std.Io.net.HostName.LookupResult = undefined;
            var found: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buffer);
            const started = env.nowNs();
            const name = try std.Io.net.HostName.init("10.9.8.7");
            try testing.expectError(error.UnknownHostName, name.lookup(io, &found, .{ .port = 5, .family = .ip6 }));
            found = .init(&buffer);
            try name.lookup(io, &found, .{ .port = 5 });
            const address = (try found.getOne(io)).address;
            try testing.expectEqual([4]u8{ 10, 9, 8, 7 }, address.ip4.bytes);
            try testing.expectEqual(@as(u16, 5), address.ip4.port);
            try testing.expectEqualStrings("10.9.8.7", (try found.getOne(io)).canonical_name.bytes);
            try testing.expectError(error.Closed, found.getOne(io));
            // Nobody was asked.
            try testing.expectEqual(started, env.nowNs());
        }
    };
    try tardis.check(gpa, S.body, quiet);
}
