//! Ready-made services that fail as real ones do (plan5.md item 26): an
//! HTTP service with a handler of the test's, and an object store with the
//! interface of S3. Each speaks HTTP/1.1 over the simulated network, so the
//! client under test needs no change. Experimental (docs/stability.md).
//!
//! What a client gets wrong is rarely the answer 500. It is the answer that
//! does not say whether the work was done: the connection that closes after
//! the request went out, the 504 of a proxy whose server went on, the 200
//! with an error in it. So each failure here is one of three: before the
//! work, after it, or in the middle of the answer, and the test sees in the
//! service's state which it was.
//!
//! Failures are the run's decisions: a failing run shrinks to those it
//! needs, and replays. For one method and target at most
//! `Faults.in_a_row_max` follow each other, so a client that tries often
//! enough gets through.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const root = @import("../root.zig");
const Env = root.Env;
const NodeId = root.NodeId;
const Allocator = std.mem.Allocator;

/// How often a service fails, per million requests.
pub const Faults = struct {
    /// Refused, and nothing was done: 500, 502 or 503.
    refuse_ppm: u32 = 60_000,
    /// Refused for asking too often, with `Retry-After`; nothing was done.
    rate_limit_ppm: u32 = 30_000,
    /// Done, and the connection closes without an answer.
    lose_ppm: u32 = 60_000,
    /// Done, and the answer is an error: 500, 502 or 504.
    error_after_ppm: u32 = 40_000,
    /// Done, and the answer's body ends before its length.
    cut_ppm: u32 = 20_000,
    /// Answered late, up to `slow_ns_max`.
    slow_ppm: u32 = 50_000,
    slow_ns_max: u64 = 5 * std.time.ns_per_s,
    /// Done, and never answered: the connection stays open. For a client
    /// that gives up by itself; one that does not waits for ever.
    hang_ppm: u32 = 0,
    /// Answered, and then the connection is closed though it was to be
    /// kept: the next request on it may be lost, and not be read at all.
    close_idle_ppm: u32 = 50_000,
    /// The most failures in a row for one method and target. Late answers
    /// and closed idle connections are not counted, though a request on a
    /// connection just closed is lost too; and another client's success
    /// begins the count anew. So a client has to try more often than this.
    in_a_row_max: u8 = 2,

    pub const none: Faults = .{
        .refuse_ppm = 0,
        .rate_limit_ppm = 0,
        .lose_ppm = 0,
        .error_after_ppm = 0,
        .cut_ppm = 0,
        .slow_ppm = 0,
        .hang_ppm = 0,
        .close_idle_ppm = 0,
    };
};

/// A request, whole.
pub const Request = struct {
    method: http.Method,
    /// As sent: the path and the query.
    target: []const u8,
    /// The request's head, as sent.
    head: []const u8,
    body: []const u8,
    /// For what the answer needs: freed after the run.
    arena: Allocator,

    /// The first header of that name, in any case.
    pub fn header(r: *const Request, name: []const u8) ?[]const u8 {
        var it: http.HeaderIterator = .init(r.head);
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    pub fn path(r: *const Request) []const u8 {
        return r.target[0 .. std.mem.indexOfScalar(u8, r.target, '?') orelse r.target.len];
    }

    /// The value of a parameter of the query, decoded; empty for one
    /// without a value, null for one that is not there.
    pub fn query(r: *const Request, name: []const u8) Allocator.Error!?[]const u8 {
        const q = std.mem.indexOfScalar(u8, r.target, '?') orelse return null;
        var it = std.mem.splitScalar(u8, r.target[q + 1 ..], '&');
        while (it.next()) |part| {
            const eq = std.mem.indexOfScalar(u8, part, '=') orelse part.len;
            if (!std.mem.eql(u8, part[0..eq], name)) continue;
            return try decode(r.arena, part[@min(eq + 1, part.len)..], true);
        }
        return null;
    }
};

/// `%41` as `A`, and in a query `+` as a space.
fn decode(arena: Allocator, text: []const u8, plus: bool) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, text);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16)) |c| {
                out[n] = c;
                i += 3;
                continue;
            } else |_| {}
        }
        out[n] = if (plus and text[i] == '+') ' ' else text[i];
        i += 1;
    }
    return out[0..n];
}

/// A handler's answer.
pub const Response = struct {
    status: http.Status = .ok,
    /// Kept by the handler, or made with `Request.arena`.
    body: []const u8 = "",
    headers: []const http.Header = &.{},
};

pub const HttpOptions = struct {
    port: u16 = 80,
    faults: Faults = .{},
    /// A longer body is answered 413.
    body_bytes_max: usize = 1 << 20,
    /// A connection on which no request comes for so long is closed, as
    /// every real service does, at the latest after twice the time; 0 is
    /// never.
    idle_ns: u64 = 20 * std.time.ns_per_s,
};

/// What a failure did to a request.
pub const Failure = enum { refused, rate_limited, lost, error_after, cut, hung };

/// An HTTP service.
///
/// ```zig
/// var bank: Bank = .{};
/// const api = try tardis.services.Http.start(env, 1, &bank, Bank.handle, .{});
/// const url = api.url; // http://10.0.0.2:80
/// ```
///
/// The handler runs whole, on the service's node, and is not run for a
/// request that is refused. What it keeps is the test's own memory: it is
/// not lost when the node crashes, as a service's data is not, and the
/// service then has to be started again (`restart`).
pub const Http = struct {
    env: *Env,
    node: NodeId,
    /// Where a client finds it, by the node's address.
    url: []const u8,
    context: *anyopaque,
    handler: *const fn (context: *anyopaque, request: *const Request, response: *Response) anyerror!void,
    options: HttpOptions,
    /// Requests the handler did.
    done: u64 = 0,
    /// Failures, by what they were.
    failures: std.EnumArray(Failure, u64) = .initFill(0),
    /// Failures in a row, by the hash of method and target.
    rows: std.AutoHashMapUnmanaged(u64, u8) = .empty,
    /// Of the object store: errors have its form.
    s3: bool = false,

    /// Listens on `node`; the service is there until the run ends. `context`
    /// is a pointer, and `handle` is
    /// `fn (context, *const Request, *Response) anyerror!void`: an error of
    /// it is the run's.
    pub fn start(env: *Env, node: NodeId, context: anytype, comptime handle: anytype, options: HttpOptions) !*Http {
        const Context = @TypeOf(context);
        const Erased = struct {
            fn call(c: *anyopaque, request: *const Request, response: *Response) anyerror!void {
                return handle(@as(Context, @ptrCast(@alignCast(c))), request, response);
            }
        };
        const a = env.sim.fuzz_arena.allocator();
        const h = try a.create(Http);
        h.* = try make(env, node, context, Erased.call, options);
        try h.restart();
        return h;
    }

    fn make(env: *Env, node: NodeId, context: *anyopaque, handler: @FieldType(Http, "handler"), options: HttpOptions) !Http {
        const at = env.address(node, options.port);
        return .{
            .env = env,
            .node = node,
            .url = try std.fmt.allocPrint(env.sim.fuzz_arena.allocator(), "http://{f}", .{at}),
            .context = context,
            .handler = handler,
            .options = options,
        };
    }

    /// Listens again, after a crash of its node. What it was doing then is
    /// gone, as with any program: a request may have been done or not.
    pub fn restart(h: *Http) !void {
        try h.env.spawnOn(h.node, serve, .{h});
    }

    fn arena(h: *Http) Allocator {
        return h.env.sim.fuzz_arena.allocator();
    }

    fn serve(h: *Http) !void {
        const io = h.env.io;
        var server = try h.env.address(h.node, h.options.port).listen(io, .{});
        defer server.deinit(io);
        var group: Io.Group = .init;
        defer group.cancel(io);
        while (true) {
            const stream = server.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.SocketNotListening => return err,
                else => {
                    // Too many files open, say: it may pass.
                    try io.sleep(.fromMilliseconds(10), .awake);
                    continue;
                },
            };
            group.concurrent(io, connection, .{ h, stream }) catch stream.close(io);
        }
    }

    fn connection(h: *Http, stream: Io.net.Stream) Io.Cancelable!void {
        const io = h.env.io;
        defer stream.close(io);
        var idle: Idle = .{};
        var watch = if (h.options.idle_ns > 0) io.concurrent(Idle.wait, .{ &idle, io, stream, h.options.idle_ns }) catch null else null;
        defer if (watch) |*w| w.cancel(io) catch {};
        h.requests(stream, &idle) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            // The client went, or sent what is no request.
            error.Disconnected => {},
            else => h.env.sim.daemonFailed(err),
        };
    }

    /// Closes a connection when nothing has come on it for a while.
    const Idle = struct {
        /// Counts requests begun and ended: even, one is waited for.
        changes: u32 = 0,

        fn change(idle: *Idle, io: Io) void {
            idle.changes +%= 1;
            io.futexWake(u32, &idle.changes, 1);
        }

        fn wait(idle: *Idle, io: Io, stream: Io.net.Stream, ns: u64) Io.Cancelable!void {
            while (true) {
                const before = idle.changes;
                // Not by the clock: a client that waits for ever for what
                // is being done is to be found as a deadlock.
                if (before % 2 == 1) {
                    try io.futexWait(u32, &idle.changes, before);
                    continue;
                }
                try io.sleep(.fromNanoseconds(ns), .awake);
                if (idle.changes != before) continue;
                stream.shutdown(io, .both) catch {};
                return;
            }
        }
    };

    fn requests(h: *Http, stream: Io.net.Stream, idle: *Idle) anyerror!void {
        const io = h.env.io;
        const buffers = try h.arena().alloc(u8, 2 * 16 * 1024);
        var reader = stream.reader(io, buffers[0 .. 16 * 1024]);
        var writer = stream.writer(io, buffers[16 * 1024 ..]);
        var server: http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var received = server.receiveHead() catch |err| switch (err) {
                error.HttpHeadersInvalid, error.HttpHeadersOversize => {
                    writer.interface.writeAll("HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n") catch return gone(&reader, &writer);
                    writer.interface.flush() catch return gone(&reader, &writer);
                    return;
                },
                else => return gone(&reader, &writer),
            };
            idle.change(io);
            // Reading the body takes the head's place in the buffer.
            const head = try h.arena().dupe(u8, received.head_buffer);
            const request: Request = .{
                .method = received.head.method,
                .target = head[@intFromPtr(received.head.target.ptr) - @intFromPtr(received.head_buffer.ptr) ..][0..received.head.target.len],
                .head = head,
                .body = undefined,
                .arena = h.arena(),
            };
            const keep = received.head.keep_alive;
            if (!try h.answer(&received, request, keep, &reader, &writer)) return;
            idle.change(io);
        }
    }

    fn gone(reader: *Io.net.Stream.Reader, writer: *Io.net.Stream.Writer) error{ Canceled, Disconnected } {
        if (reader.err) |e| if (e == error.Canceled) return error.Canceled;
        if (writer.err) |e| if (e == error.Canceled) return error.Canceled;
        return error.Disconnected;
    }

    /// False: the connection is over.
    fn answer(h: *Http, received: *http.Server.Request, asked: Request, keep: bool, reader: *Io.net.Stream.Reader, writer: *Io.net.Stream.Writer) anyerror!bool {
        const io = h.env.io;
        var request = asked;
        var response: Response = .{};
        const expected = received.head.expect;
        if (expected) |e| {
            if (!std.ascii.eqlIgnoreCase(e, "100-continue")) {
                try send(writer, reader, .{ .status = .expectation_failed }, request.method, false, null);
                return false;
            }
            writer.interface.writeAll("HTTP/1.1 100 Continue\r\n\r\n") catch return gone(reader, writer);
            writer.interface.flush() catch return gone(reader, writer);
        }
        // Whatever the method: one that says it has a body has one, and one
        // that does not say so has none (RFC 9112, 6.3).
        const body = received.server.reader.bodyReader(&.{}, received.head.transfer_encoding, received.head.content_length orelse 0);
        request.body = body.allocRemaining(h.arena(), .limited(h.options.body_bytes_max)) catch |err| switch (err) {
            error.StreamTooLong => {
                try send(writer, reader, .{ .status = .payload_too_large }, request.method, false, null);
                return false;
            },
            error.ReadFailed => return gone(reader, writer),
            else => |e| return e,
        };

        const failure = try h.fails(&request);
        const store = h.s3;
        // S3 has answered 200 by the time it does these, and says in the
        // body that they failed.
        const late_error = store and lateError(&request);
        switch (failure orelse .cut) {
            .refused => {
                response = if (late_error)
                    .{ .body = internal_error }
                else if (store)
                    if (h.pick(3) == 0) .{ .status = .internal_server_error, .body = internal_error } else slow_down
                else
                    .{ .status = ([_]http.Status{ .service_unavailable, .bad_gateway, .internal_server_error })[h.pick(3)] };
                try send(writer, reader, response, request.method, keep, null);
                return keep;
            },
            .rate_limited => {
                response = if (store) slow_down else .{ .status = .too_many_requests, .headers = &.{.{ .name = "retry-after", .value = "1" }} };
                try send(writer, reader, response, request.method, keep, null);
                return keep;
            },
            else => {},
        }

        try h.handler(h.context, &request, &response);
        h.done += 1;
        const d = &h.env.sim.decider;
        const f = &h.options.faults;
        if (d.chanceOf(.fault, .service, f.slow_ppm)) {
            const ns = d.uniform(.fault, f.slow_ns_max +| 1);
            try io.sleep(.fromNanoseconds(ns), .awake);
        }
        if (failure) |x| switch (x) {
            .refused, .rate_limited => unreachable,
            .lost => return false,
            .hung => while (true) {
                // Until the client goes.
                _ = reader.interface.discardRemaining() catch return gone(reader, writer);
                return false;
            },
            .error_after => {
                response = if (late_error)
                    .{ .body = internal_error }
                else if (store)
                    .{ .status = .internal_server_error, .body = internal_error }
                else
                    .{ .status = ([_]http.Status{ .gateway_timeout, .bad_gateway, .internal_server_error })[h.pick(3)] };
                try send(writer, reader, response, request.method, keep, null);
                return keep;
            },
            .cut => {
                const n = if (bodiless(response.status)) 0 else response.body.len;
                // Nothing to cut: all of the answer is lost.
                if (n == 0 or request.method == .HEAD) return false;
                try send(writer, reader, response, request.method, keep, n - 1 - h.pick(n));
                return false;
            },
        };
        try send(writer, reader, response, request.method, keep, null);
        return keep and !d.chanceOf(.fault, .service, f.close_idle_ppm);
    }

    /// Whether this request fails, and how.
    fn fails(h: *Http, request: *const Request) !?Failure {
        const f = &h.options.faults;
        const key = std.hash.Wyhash.hash(@backingInt(request.method), request.target);
        const row = try h.rows.getOrPutValue(h.arena(), key, 0);
        const failure: ?Failure = if (row.value_ptr.* >= f.in_a_row_max) null else for ([_]struct { Failure, u32 }{
            .{ .refused, f.refuse_ppm },
            .{ .rate_limited, f.rate_limit_ppm },
            .{ .lost, f.lose_ppm },
            .{ .error_after, f.error_after_ppm },
            .{ .cut, f.cut_ppm },
            .{ .hung, f.hang_ppm },
        }) |x| {
            if (h.env.sim.decider.chanceOf(.fault, .service, x[1])) break x[0];
        } else null;
        if (failure) |x| {
            row.value_ptr.* += 1;
            h.failures.getPtr(x).* += 1;
            h.env.sim.record(.fault, @backingInt(x), 0, 0, switch (x) {
                .refused => "service: refused",
                .rate_limited => "service: rate limited",
                .lost => "service: done, answer lost",
                .error_after => "service: done, answered with an error",
                .cut => "service: done, answer cut short",
                .hung => "service: done, never answered",
            });
        } else row.value_ptr.* = 0;
        return failure;
    }

    /// 0 when nothing is decided.
    fn pick(h: *Http, n: usize) usize {
        return @intCast(h.env.sim.decider.uniform(.fault, n));
    }

    /// `only`: so many bytes of the body, and no more.
    fn send(writer: *Io.net.Stream.Writer, reader: *Io.net.Stream.Reader, r: Response, method: http.Method, keep: bool, only: ?usize) !void {
        const w = &writer.interface;
        sendTo(w, r, method, keep, bodiless(r.status), only) catch return gone(reader, writer);
    }

    fn bodiless(status: http.Status) bool {
        return status == .no_content or status == .not_modified;
    }

    fn sendTo(w: *Io.Writer, r: Response, method: http.Method, keep: bool, bare: bool, only: ?usize) Io.Writer.Error!void {
        try w.print("HTTP/1.1 {d} {s}\r\n", .{ @backingInt(r.status), r.status.phrase() orelse "" });
        // For a client of HTTP/1.0 that asked for it, to be said.
        try w.writeAll(if (keep) "connection: keep-alive\r\n" else "connection: close\r\n");
        const length = for (r.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-length")) break true;
        } else false;
        if (!bare and !length) try w.print("content-length: {d}\r\n", .{r.body.len});
        for (r.headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        try w.writeAll("\r\n");
        if (!bare and method != .HEAD) try w.writeAll(r.body[0 .. only orelse r.body.len]);
        try w.flush();
    }
};

// ---------------------------------------------------------------------------
// An object store

const xml_head = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n";
const internal_error = xml_head ++ "<Error><Code>InternalError</Code><Message>We encountered an internal error. Please try again.</Message></Error>";
const slow_down: Response = .{ .status = .service_unavailable, .body = xml_head ++ "<Error><Code>SlowDown</Code><Message>Please reduce your request rate.</Message></Error>" };

/// Completing an upload, and a copy.
fn lateError(r: *const Request) bool {
    return (r.method == .POST and std.mem.indexOf(u8, r.target, "uploadId=") != null) or
        (r.method == .PUT and r.header("x-amz-copy-source") != null);
}

pub const StoreOptions = struct {
    port: u16 = 80,
    faults: Faults = .{},
    body_bytes_max: usize = 1 << 20,
    idle_ns: u64 = 20 * std.time.ns_per_s,
    /// The most keys in one page of a list; the store may give fewer, and
    /// says there are more.
    page_max: u32 = 1000,
    /// Per million lists: a page holds fewer keys than it could.
    short_page_ppm: u32 = 100_000,
};

/// An object store that speaks S3's REST interface, path style
/// (`http://address/bucket/key`), without looking at signatures. A bucket is
/// there when it is named.
///
/// - `GET` and `HEAD`, with `Range`, `If-Match` and `If-None-Match`;
/// - `PUT`, with `If-None-Match: *` and `If-Match`, and as a copy
///   (`x-amz-copy-source`);
/// - `DELETE`, with `If-Match`;
/// - lists (`list-type=2`) with `prefix`, `delimiter`, `max-keys`,
///   `start-after` and `continuation-token`;
/// - uploads in parts, whose parts may be of any size (S3 wants 5 MiB).
///
/// A parameter of the query that is not here, a condition that is not, or
/// a part that is a copy answers 501. Other headers are not looked at:
/// what an object is besides its bytes (its type, its own metadata, its
/// time) is not kept. A read sees the last write that was done, as in S3
/// since 2020.
pub const ObjectStore = struct {
    http: Http,
    page_max: u32,
    short_page_ppm: u32,
    /// By `bucket/key`.
    objects: std.StringArrayHashMapUnmanaged(Object) = .empty,
    uploads: std.StringArrayHashMapUnmanaged(Upload) = .empty,
    /// Writes and deletes done.
    changes: u64 = 0,
    /// Uploads begun.
    begun: u64 = 0,

    pub const Object = struct {
        bytes: []const u8,
        /// With its quotes.
        etag: []const u8,
        /// `ObjectStore.changes` when it was written.
        written: u64,
    };

    const Upload = struct {
        name: []const u8,
        parts: std.AutoArrayHashMapUnmanaged(u32, Object) = .empty,
        /// Its answer, once completed: completing again gives it again.
        completed: ?[]const u8 = null,
    };

    /// Listens on `node`; the store is there until the run ends.
    pub fn start(env: *Env, node: NodeId, options: StoreOptions) !*ObjectStore {
        const s = try env.sim.fuzz_arena.allocator().create(ObjectStore);
        s.* = .{
            .http = try Http.make(env, node, s, handle, .{ .port = options.port, .faults = options.faults, .body_bytes_max = options.body_bytes_max, .idle_ns = options.idle_ns }),
            .page_max = options.page_max,
            .short_page_ppm = options.short_page_ppm,
        };
        s.http.s3 = true;
        try s.http.restart();
        return s;
    }

    /// As `Http.restart`: what was stored is there.
    pub fn restart(s: *ObjectStore) !void {
        try s.http.restart();
    }

    /// What the store holds, for the test's own checks: `bucket/key`.
    pub fn get(s: *const ObjectStore, name: []const u8) ?Object {
        return s.objects.get(name);
    }

    /// Puts an object there without a request.
    pub fn put(s: *ObjectStore, name: []const u8, bytes: []const u8) !Object {
        const a = s.http.arena();
        return s.write(a, try a.dupe(u8, name), try a.dupe(u8, bytes), try etagOf(a, bytes));
    }

    fn write(s: *ObjectStore, a: Allocator, name: []const u8, bytes: []const u8, etag: []const u8) !Object {
        s.changes += 1;
        const o: Object = .{ .bytes = bytes, .etag = etag, .written = s.changes };
        try s.objects.put(a, name, o);
        return o;
    }

    fn etagOf(a: Allocator, bytes: []const u8) ![]const u8 {
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(bytes, &digest, .{});
        return std.fmt.allocPrint(a, "\"{x}\"", .{digest});
    }

    fn fail(status: http.Status, comptime code: []const u8) Response {
        return .{ .status = status, .body = xml_head ++ "<Error><Code>" ++ code ++ "</Code></Error>" };
    }

    fn handle(context: *anyopaque, r: *const Request, out: *Response) anyerror!void {
        const s: *ObjectStore = @ptrCast(@alignCast(context));
        const name = std.mem.trimStart(u8, try decode(r.arena, r.path(), false), "/");
        const slash = std.mem.indexOfScalar(u8, name, '/') orelse name.len;
        if (slash == 0) return set(out, fail(.not_implemented, "NotImplemented"));
        if (slash + 1 >= name.len) {
            const listed = r.method == .GET and std.mem.eql(u8, try r.query("list-type") orelse "", "2");
            return set(out, if (listed) try s.list(r, name[0..slash]) else fail(.not_implemented, "NotImplemented"));
        }
        if (try unknown(r)) return set(out, fail(.not_implemented, "NotImplemented"));
        if (r.header("content-md5")) |sum| {
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(r.body, &digest, .{});
            var text: [24]u8 = undefined;
            if (!std.mem.eql(u8, sum, std.base64.standard.Encoder.encode(&text, &digest))) return set(out, fail(.bad_request, "BadDigest"));
        }
        const upload = try r.query("uploadId");
        const number = try r.query("partNumber");
        const uploads = try r.query("uploads");
        set(out, switch (r.method) {
            .GET, .HEAD => if (upload != null or number != null or uploads != null) fail(.not_implemented, "NotImplemented") else try s.read(r, name),
            .PUT => if (upload) |id| try s.part(r, name, id, number orelse "") else if (number != null or uploads != null) fail(.not_implemented, "NotImplemented") else try s.store(r, name),
            .POST => if (upload) |id| try s.complete(r, name, id) else if (uploads != null) try s.begin(r, name) else fail(.not_implemented, "NotImplemented"),
            .DELETE => if (upload) |id| s.abort(name, id) else if (number != null or uploads != null) fail(.not_implemented, "NotImplemented") else s.delete(r, name),
            else => fail(.method_not_allowed, "MethodNotAllowed"),
        });
    }

    /// Whether the request asks for what is not here: a parameter that
    /// names another operation or changes this one, or a condition.
    fn unknown(r: *const Request) !bool {
        if (std.mem.indexOfScalar(u8, r.target, '?')) |q| {
            var it = std.mem.tokenizeScalar(u8, r.target[q + 1 ..], '&');
            while (it.next()) |x| {
                const key = x[0 .. std.mem.indexOfScalar(u8, x, '=') orelse x.len];
                for ([_][]const u8{ "uploadId", "uploads", "partNumber", "x-id" }) |known| {
                    if (std.mem.eql(u8, key, known)) break;
                } else if (!std.ascii.startsWithIgnoreCase(key, "X-Amz-")) return true; // a signature in the URL
            }
        }
        var headers: http.HeaderIterator = .init(r.head);
        while (headers.next()) |h| {
            if (std.ascii.startsWithIgnoreCase(h.name, "x-amz-copy-source-")) return true;
            for ([_][]const u8{ "if-modified-since", "if-unmodified-since", "if-range" }) |condition| {
                if (std.ascii.eqlIgnoreCase(h.name, condition)) return true;
            }
        }
        const conditions = r.method == .GET or r.method == .HEAD or r.method == .PUT or r.method == .POST;
        return !conditions and r.header("if-none-match") != null;
    }

    fn delete(s: *ObjectStore, r: *const Request, name: []const u8) Response {
        if (r.header("if-match")) |c| {
            const o = s.objects.get(name) orelse return fail(.not_found, "NoSuchKey");
            if (!matches(c, o.etag)) return fail(.precondition_failed, "PreconditionFailed");
        }
        if (s.objects.orderedRemove(name)) s.changes += 1;
        return .{ .status = .no_content };
    }

    fn set(out: *Response, r: Response) void {
        out.* = r;
    }

    fn withEtag(a: Allocator, etag: []const u8) ![]const http.Header {
        return a.dupe(http.Header, &.{.{ .name = "etag", .value = etag }});
    }

    /// Whether `etag` is one of a condition's.
    fn matches(condition: []const u8, etag: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, condition, ", ");
        while (it.next()) |x| {
            if (std.mem.eql(u8, x, "*") or std.mem.eql(u8, std.mem.trim(u8, x, "\""), std.mem.trim(u8, etag, "\""))) return true;
        }
        return false;
    }

    fn read(s: *ObjectStore, r: *const Request, name: []const u8) !Response {
        const o = s.objects.get(name) orelse return fail(.not_found, "NoSuchKey");
        const headers = try withEtag(r.arena, o.etag);
        if (r.header("if-match")) |c| if (!matches(c, o.etag)) return fail(.precondition_failed, "PreconditionFailed");
        if (r.header("if-none-match")) |c| if (matches(c, o.etag)) return .{ .status = .not_modified, .headers = headers };
        const range = r.header("range") orelse return .{ .body = o.bytes, .headers = headers };
        const from, const to = parseRange(range, o.bytes.len) orelse return .{ .body = o.bytes, .headers = headers };
        if (from >= to) return fail(.range_not_satisfiable, "InvalidRange");
        return .{
            .status = .partial_content,
            .body = o.bytes[from..to],
            .headers = try r.arena.dupe(http.Header, &.{
                headers[0],
                .{ .name = "content-range", .value = try std.fmt.allocPrint(r.arena, "bytes {d}-{d}/{d}", .{ from, to - 1, o.bytes.len }) },
            }),
        };
    }

    /// The bytes one range names; an empty one is outside. Null: not one
    /// range, and then all is sent.
    fn parseRange(text: []const u8, len: usize) ?struct { usize, usize } {
        const prefix = "bytes=";
        if (!std.mem.startsWith(u8, text, prefix)) return null;
        const dash = std.mem.indexOfScalar(u8, text, '-') orelse return null;
        const last = text[dash + 1 ..];
        if (dash == prefix.len) {
            const n = std.fmt.parseInt(usize, last, 10) catch return null;
            return .{ len - @min(n, len), len };
        }
        const from = std.fmt.parseInt(usize, text[prefix.len..dash], 10) catch return null;
        const to = if (last.len == 0) len else (std.fmt.parseInt(usize, last, 10) catch return null) +| 1;
        if (last.len > 0 and to <= from) return null;
        return .{ from, @min(to, len) };
    }

    /// Null: the conditions of a write hold.
    fn refused(s: *ObjectStore, r: *const Request, name: []const u8) ?Response {
        const held = s.objects.get(name);
        if (r.header("if-none-match")) |c| {
            if (!std.mem.eql(u8, c, "*")) return fail(.not_implemented, "NotImplemented");
            if (held != null) return fail(.precondition_failed, "PreconditionFailed");
        }
        if (r.header("if-match")) |c| {
            const o = held orelse return fail(.not_found, "NoSuchKey");
            if (!matches(c, o.etag)) return fail(.precondition_failed, "PreconditionFailed");
        }
        return null;
    }

    fn store(s: *ObjectStore, r: *const Request, name: []const u8) !Response {
        const source = r.header("x-amz-copy-source");
        const bytes = if (source) |x|
            (s.objects.get(std.mem.trimStart(u8, try decode(r.arena, x, false), "/")) orelse return fail(.not_found, "NoSuchKey")).bytes
        else
            r.body;
        if (s.refused(r, name)) |no| return no;
        const o = try s.write(r.arena, name, bytes, try etagOf(r.arena, bytes));
        if (source == null) return .{ .headers = try withEtag(r.arena, o.etag) };
        return .{ .body = try std.fmt.allocPrint(r.arena, xml_head ++ "<CopyObjectResult><ETag>{s}</ETag></CopyObjectResult>", .{o.etag}) };
    }

    fn begin(s: *ObjectStore, r: *const Request, name: []const u8) !Response {
        s.begun += 1;
        const id = try std.fmt.allocPrint(r.arena, "upload-{d}", .{s.begun});
        try s.uploads.put(r.arena, id, .{ .name = name });
        const slash = std.mem.indexOfScalar(u8, name, '/').?;
        return .{ .body = try std.fmt.allocPrint(r.arena, xml_head ++ "<InitiateMultipartUploadResult><Bucket>{f}</Bucket><Key>{f}</Key><UploadId>{s}</UploadId></InitiateMultipartUploadResult>", .{ Xml{ .text = name[0..slash] }, Xml{ .text = name[slash + 1 ..] }, id }) };
    }

    /// An upload of `name` that is under way.
    fn open(s: *ObjectStore, name: []const u8, id: []const u8) ?*Upload {
        const u = s.uploads.getPtr(id) orelse return null;
        return if (u.completed == null and std.mem.eql(u8, u.name, name)) u else null;
    }

    fn part(s: *ObjectStore, r: *const Request, name: []const u8, id: []const u8, which: []const u8) !Response {
        const u = s.open(name, id) orelse return fail(.not_found, "NoSuchUpload");
        if (r.header("x-amz-copy-source") != null) return fail(.not_implemented, "NotImplemented");
        const number = std.fmt.parseInt(u32, which, 10) catch 0;
        if (number < 1 or number > 10_000) return fail(.bad_request, "InvalidArgument");
        const etag = try etagOf(r.arena, r.body);
        try u.parts.put(r.arena, number, .{ .bytes = r.body, .etag = etag, .written = 0 });
        return .{ .headers = try withEtag(r.arena, etag) };
    }

    fn abort(s: *ObjectStore, name: []const u8, id: []const u8) Response {
        if (s.open(name, id) == null) return fail(.not_found, "NoSuchUpload");
        _ = s.uploads.orderedRemove(id);
        return .{ .status = .no_content };
    }

    /// The parts the body names, in the order of their numbers.
    fn complete(s: *ObjectStore, r: *const Request, name: []const u8, id: []const u8) !Response {
        const u = s.uploads.getPtr(id) orelse return fail(.not_found, "NoSuchUpload");
        if (!std.mem.eql(u8, u.name, name)) return fail(.not_found, "NoSuchUpload");
        if (u.completed) |answer| return .{ .body = answer };
        if (s.refused(r, name)) |no| return no;
        var bytes: std.ArrayList(u8) = .empty;
        var digests: std.crypto.hash.Md5 = .init(.{});
        var last: u32 = 0;
        var count: u32 = 0;
        var rest = r.body;
        while (between(&rest, "<Part>", "</Part>")) |x| : (count += 1) {
            var inner = x;
            const number = std.fmt.parseInt(u32, between(&inner, "<PartNumber>", "</PartNumber>") orelse "", 10) catch return fail(.bad_request, "MalformedXML");
            if (number <= last) return fail(.bad_request, "InvalidPartOrder");
            last = number;
            const p = u.parts.get(number) orelse return fail(.bad_request, "InvalidPart");
            inner = x;
            const etag = between(&inner, "<ETag>", "</ETag>") orelse return fail(.bad_request, "MalformedXML");
            const text = std.mem.trim(u8, try unescape(r.arena, etag), " \r\n\t\"");
            if (!std.mem.eql(u8, text, std.mem.trim(u8, p.etag, "\""))) return fail(.bad_request, "InvalidPart");
            try bytes.appendSlice(r.arena, p.bytes);
            var digest: [16]u8 = undefined;
            std.crypto.hash.Md5.hash(p.bytes, &digest, .{});
            digests.update(&digest);
        }
        if (count == 0) return fail(.bad_request, "MalformedXML");
        var digest: [16]u8 = undefined;
        digests.final(&digest);
        const o = try s.write(r.arena, name, bytes.items, try std.fmt.allocPrint(r.arena, "\"{x}-{d}\"", .{ digest, count }));
        u.completed = try std.fmt.allocPrint(r.arena, xml_head ++ "<CompleteMultipartUploadResult><ETag>{s}</ETag></CompleteMultipartUploadResult>", .{o.etag});
        return .{ .body = u.completed.? };
    }

    /// XML's text, as it is meant.
    fn unescape(a: Allocator, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            const end = if (text[i] == '&') std.mem.indexOfScalarPos(u8, text, i, ';') else null;
            const entity = text[i + 1 .. end orelse i + 1];
            const c: ?u8 = if (entity.len == 0) null else for ([_]struct { []const u8, u8 }{ .{ "quot", '"' }, .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "apos", '\'' } }) |x| {
                if (std.mem.eql(u8, entity, x[0])) break x[1];
            } else if (std.mem.startsWith(u8, entity, "#x"))
                std.fmt.parseInt(u8, entity[2..], 16) catch null
            else if (entity[0] == '#')
                std.fmt.parseInt(u8, entity[1..], 10) catch null
            else
                null;
            try out.append(a, c orelse text[i]);
            i = if (c != null) end.? + 1 else i + 1;
        }
        return out.items;
    }

    /// The text between the next `tag` and `close`; `rest` goes past it.
    fn between(rest: *[]const u8, tag: []const u8, close: []const u8) ?[]const u8 {
        const from = (std.mem.indexOf(u8, rest.*, tag) orelse return null) + tag.len;
        const to = std.mem.indexOfPos(u8, rest.*, from, close) orelse return null;
        defer rest.* = rest.*[to + close.len ..];
        return rest.*[from..to];
    }

    fn earlier(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    fn list(s: *ObjectStore, r: *const Request, bucket: []const u8) !Response {
        const a = r.arena;
        if (std.mem.indexOfScalar(u8, r.target, '?')) |q| {
            var it = std.mem.tokenizeScalar(u8, r.target[q + 1 ..], '&');
            while (it.next()) |x| {
                const key = x[0 .. std.mem.indexOfScalar(u8, x, '=') orelse x.len];
                for ([_][]const u8{ "list-type", "prefix", "delimiter", "max-keys", "start-after", "continuation-token", "encoding-type", "x-id" }) |known| {
                    if (std.mem.eql(u8, key, known)) break;
                } else if (!std.ascii.startsWithIgnoreCase(key, "X-Amz-")) return fail(.not_implemented, "NotImplemented");
            }
        }
        const encoding = try r.query("encoding-type");
        if (encoding) |e| if (!std.mem.eql(u8, e, "url")) return fail(.bad_request, "InvalidArgument");
        const encoded = encoding != null;
        const prefix = try r.query("prefix") orelse "";
        const delimiter = try r.query("delimiter") orelse "";
        // A token is the last key or common prefix given.
        const token = try r.query("continuation-token");
        const after = token orelse try r.query("start-after") orelse "";
        const asked = std.fmt.parseInt(u32, try r.query("max-keys") orelse "1000", 10) catch return fail(.bad_request, "InvalidArgument");
        var most = @min(asked, s.page_max);

        var keys: std.ArrayList([]const u8) = .empty;
        for (s.objects.keys()) |name| {
            if (name.len <= bucket.len or name[bucket.len] != '/' or !std.mem.startsWith(u8, name, bucket)) continue;
            const key = name[bucket.len + 1 ..];
            if (std.mem.startsWith(u8, key, prefix)) try keys.append(a, key);
        }
        std.mem.sort([]const u8, keys.items, {}, earlier);

        // What a page counts: keys, and prefixes that stand for many.
        const Item = struct { text: []const u8, common: bool };
        var items: std.ArrayList(Item) = .empty;
        for (keys.items) |key| {
            const end = if (delimiter.len > 0) std.mem.indexOfPos(u8, key, prefix.len, delimiter) else null;
            const item: Item = if (end) |e| .{ .text = key[0 .. e + delimiter.len], .common = true } else .{ .text = key, .common = false };
            if (item.common and items.items.len > 0 and std.mem.eql(u8, items.items[items.items.len - 1].text, item.text)) continue;
            // `start-after` is a key, and a token what was given last.
            if (!std.mem.lessThan(u8, after, if (token != null) item.text else key)) continue;
            try items.append(a, item);
        }
        if (most > 1 and items.items.len > 1 and s.http.env.sim.decider.chanceOf(.fault, .service, s.short_page_ppm)) {
            const n = @min(most, items.items.len);
            most = @intCast(n - 1 - s.http.pick(n - 1));
        }
        const page = items.items[0..@min(most, items.items.len)];
        const more = page.len < items.items.len and page.len > 0;

        var out: Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.print(xml_head ++ "<ListBucketResult><Name>{f}</Name><Prefix>{f}</Prefix><KeyCount>{d}</KeyCount><MaxKeys>{d}</MaxKeys><IsTruncated>{}</IsTruncated>", .{ Xml{ .text = bucket }, Xml{ .text = prefix, .encoded = encoded }, page.len, asked, more });
        if (encoded) try w.writeAll("<EncodingType>url</EncodingType>");
        for (page) |item| if (!item.common) {
            const o = s.objects.get(try std.fmt.allocPrint(a, "{s}/{s}", .{ bucket, item.text })).?;
            try w.print("<Contents><Key>{f}</Key><ETag>{f}</ETag><Size>{d}</Size></Contents>", .{ Xml{ .text = item.text, .encoded = encoded }, Xml{ .text = o.etag }, o.bytes.len });
        };
        for (page) |item| if (item.common) try w.print("<CommonPrefixes><Prefix>{f}</Prefix></CommonPrefixes>", .{Xml{ .text = item.text, .encoded = encoded }});
        if (more) try w.print("<NextContinuationToken>{f}</NextContinuationToken>", .{Xml{ .text = page[page.len - 1].text }});
        try w.writeAll("</ListBucketResult>");
        return .{ .body = out.written(), .headers = &.{.{ .name = "content-type", .value = "application/xml" }} };
    }
};

/// Text in XML.
const Xml = struct {
    text: []const u8,
    /// As in a URL (`encoding-type=url`).
    encoded: bool = false,

    pub fn format(x: Xml, w: *Io.Writer) Io.Writer.Error!void {
        for (x.text) |c| if (x.encoded and !std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.~/", c) == null) {
            try w.print("%{X:0>2}", .{c});
        } else switch (c) {
            '&' => try w.writeAll("&amp;"),
            '<' => try w.writeAll("&lt;"),
            '>' => try w.writeAll("&gt;"),
            '"' => try w.writeAll("&quot;"),
            0...0x1f => try w.print("&#x{x};", .{c}),
            else => try w.writeByte(c),
        };
    }
};
