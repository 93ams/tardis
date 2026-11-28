//! Example: an HTTP/2 server against a hostile peer (`tardis.peer`).
//!
//! The server speaks real HTTP/2 framing (RFC 9113: the preface, 9-byte
//! frame headers, HEADERS, CONTINUATION, DATA, RST_STREAM, SETTINGS,
//! PING, WINDOW_UPDATE, GOAWAY) and a subset of HPACK (RFC 7541: prefix
//! integers, literals with and without indexing, references to the
//! dynamic table and its size updates; no Huffman coding, and the static
//! table's entries are all one placeholder). Three bugs can be planted,
//! each a real class of HTTP/2 vulnerability:
//!
//! - **Rapid reset** (CVE-2023-44487): a stream's state is kept after the
//!   client resets it, and reset streams do not count against the limit
//!   of open ones, so opening and resetting streams grows the server
//!   without bound.
//! - **CONTINUATION flood** (CVE-2024-27316 and its siblings): a header
//!   block is buffered across CONTINUATION frames with no limit until a
//!   frame that never comes.
//! - **HPACK bomb**: one big dynamic-table entry referenced by one byte
//!   at a time, copied into the header list each time, with no limit on
//!   the list or the table.
//!
//! The fixed server limits the header block and the header list (16 KiB),
//! evicts the dynamic table to its 4 KiB, frees a reset stream at once and
//! closes a connection that resets too many, each limit answered with
//! GOAWAY and `ENHANCE_YOUR_CALM`, as servers patched for those CVEs do.
//! A fourth variant, `ignores_violation`, accepts a CONTINUATION on the
//! wrong stream instead of ending the connection, to show the violation
//! oracle catching it.
//!
//! Where the subset falls short of a real server: no flow control (DATA
//! is not counted against windows), no priorities or server push, no
//! Huffman strings, the static table's entries are placeholders, a size
//! update is checked but not applied, and the reset limit counts over the
//! connection's life rather than per second, so a long-lived client that
//! cancels a great deal would be told to calm down.
//!
//! The properties, from `tardis.peer`: the server's heap grows by a
//! bounded amount whatever the peer sends; a protocol violation ends the
//! connection with `PROTOCOL_ERROR`; nothing is served after GOAWAY; and
//! an honest client is still served after an attack.

const std = @import("std");
const tardis = @import("tardis");
const Io = std.Io;
const Env = tardis.Env;

pub const Variant = enum { fixed, rapid_reset, continuation_flood, hpack_bomb, ignores_violation };

pub const options: tardis.Options = .{
    .nodes = 2,
    .iterations = 40,
    .swarm = false,
    .faults = .{ .net_reset_ppm = 0 },
};

const port = 8443;
const client_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
const frame_max = 16 * 1024;
const block_max = 16 * 1024;
const list_max = 16 * 1024;
const table_max = 4096;
const streams_max = 100;
const resets_max = 200;
const stream_state_bytes = 1024;

const T = struct {
    const data: u8 = 0;
    const headers: u8 = 1;
    const rst_stream: u8 = 3;
    const settings: u8 = 4;
    const ping: u8 = 6;
    const goaway: u8 = 7;
    const window_update: u8 = 8;
    const continuation: u8 = 9;
};
const F = struct {
    const end_stream: u8 = 0x1;
    const ack: u8 = 0x1;
    const end_headers: u8 = 0x4;
};
const E = struct {
    const protocol: u8 = 1;
    const stream_closed: u8 = 5;
    const frame_size: u8 = 6;
    const refused_stream: u8 = 7;
    const compression: u8 = 9;
    const enhance_your_calm: u8 = 11;
};

// ---------------------------------------------------------------------------
// HPACK pieces shared by both sides

fn putInt(w: *Io.Writer, first: u8, prefix_bits: u3, value: u64) Io.Writer.Error!void {
    const max: u64 = (@as(u64, 1) << prefix_bits) - 1;
    if (value < max) return w.writeByte(first | @as(u8, @intCast(value)));
    try w.writeByte(first | @as(u8, @intCast(max)));
    var v = value - max;
    while (v >= 128) : (v >>= 7) try w.writeByte(@as(u8, @intCast(v & 127)) | 128);
    try w.writeByte(@intCast(v));
}

/// A prefix integer from `b` at `at.*`; null if malformed or too large.
fn getInt(b: []const u8, at: *usize, prefix_bits: u3) ?u64 {
    if (at.* >= b.len) return null;
    const max: u64 = (@as(u64, 1) << prefix_bits) - 1;
    var v: u64 = b[at.*] & max;
    at.* += 1;
    if (v < max) return v;
    var shift: u6 = 0;
    while (true) {
        if (at.* >= b.len or shift > 28) return null;
        const byte = b[at.*];
        at.* += 1;
        v += @as(u64, byte & 127) << shift;
        if (byte & 128 == 0) return v;
        shift += 7;
    }
}

fn putString(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try putInt(w, 0, 7, s.len);
    try w.writeAll(s);
}

fn putFrame(w: *Io.Writer, kind: u8, flags: u8, stream: u32, payload: []const u8) Io.Writer.Error!void {
    const len: u32 = @intCast(payload.len);
    try w.writeAll(&.{ @truncate(len >> 16), @truncate(len >> 8), @truncate(len), kind, flags });
    try w.writeInt(u32, stream & 0x7fff_ffff, .big);
    try w.writeAll(payload);
}

// ---------------------------------------------------------------------------
// The protocol as the hostile peer sees it

pub const H2 = struct {
    /// A short string: `len` bytes of `bytes` (generation stays cheap).
    pub const Short = struct {
        len: u3,
        bytes: [7]u8,
        fn slice(s: *const Short) []const u8 {
            return s.bytes[0..s.len];
        }
    };

    pub const Field = union(enum) {
        literal: struct { name: Short, value: Short, index: bool },
        indexed: u8,
        table_size: u16,
    };

    pub const Message = union(enum) {
        headers: struct { stream: u8, end_headers: bool, end_stream: bool, fields: [3]?Field },
        continuation: struct { stream: u8, end_headers: bool, fields: [3]?Field },
        data: struct { stream: u8, end_stream: bool, len: u8 },
        rst_stream: struct { stream: u8, code: u8 },
        settings: struct { ack: bool, table_size: ?u16, max_streams: ?u8 },
        ping: struct { ack: bool },
        window_update: struct { stream: u8, increment: u16 },
        goaway: struct { code: u8 },
        /// Any frame at all.
        raw: struct { kind: u8, flags: u8, stream: u8, payload: [12]u8, len: u4 },
    };

    pub const preface: []const u8 = client_preface;
    pub const length_fields: []const tardis.peer.LengthField = &.{.{ .offset = 0, .bytes = 3 }};

    fn id(stream: u8) u32 {
        return @as(u32, stream) * 2 + 1;
    }

    fn block(fields: [3]?Field, out: []u8) []u8 {
        var w: Io.Writer = .fixed(out);
        for (fields) |maybe| {
            const f = maybe orelse continue;
            switch (f) {
                .literal => |l| {
                    w.writeByte(if (l.index) 0x40 else 0x00) catch break;
                    putString(&w, l.name.slice()) catch break;
                    putString(&w, l.value.slice()) catch break;
                },
                .indexed => |i| putInt(&w, 0x80, 7, i) catch break,
                .table_size => |n| putInt(&w, 0x20, 5, n) catch break,
            }
        }
        return out[0..w.end];
    }

    pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
        var buf: [256]u8 = undefined;
        switch (msg) {
            .headers => |h| try putFrame(w, T.headers, (if (h.end_headers) F.end_headers else 0) | (if (h.end_stream) F.end_stream else 0), id(h.stream), block(h.fields, &buf)),
            .continuation => |c| try putFrame(w, T.continuation, if (c.end_headers) F.end_headers else 0, id(c.stream), block(c.fields, &buf)),
            .data => |d| {
                @memset(buf[0..d.len], 'd');
                try putFrame(w, T.data, if (d.end_stream) F.end_stream else 0, id(d.stream), buf[0..d.len]);
            },
            .rst_stream => |r| try putFrame(w, T.rst_stream, 0, id(r.stream), &.{ 0, 0, 0, r.code }),
            .settings => |s| {
                var p: Io.Writer = .fixed(&buf);
                if (!s.ack) {
                    if (s.table_size) |n| {
                        p.writeInt(u16, 1, .big) catch {};
                        p.writeInt(u32, n, .big) catch {};
                    }
                    if (s.max_streams) |n| {
                        p.writeInt(u16, 3, .big) catch {};
                        p.writeInt(u32, n, .big) catch {};
                    }
                }
                try putFrame(w, T.settings, if (s.ack) F.ack else 0, 0, buf[0..p.end]);
            },
            .ping => |p| try putFrame(w, T.ping, if (p.ack) F.ack else 0, 0, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }),
            .window_update => |u| try putFrame(w, T.window_update, 0, if (u.stream == 0) 0 else id(u.stream), &.{ 0, 0, @truncate(u.increment >> 8), @truncate(u.increment) }),
            .goaway => |g| try putFrame(w, T.goaway, 0, 0, &.{ 0, 0, 0, 0, 0, 0, 0, g.code }),
            .raw => |r| try putFrame(w, r.kind, r.flags, r.stream, r.payload[0..@min(r.len, r.payload.len)]),
        }
    }

    /// A reply frame is its 9-byte header and the length it gives.
    pub fn replyLength(b: []const u8) ?usize {
        if (b.len < 9) return null;
        return 9 + (@as(usize, b[0]) << 16 | @as(usize, b[1]) << 8 | b[2]);
    }

    pub fn classify(frame: []const u8) tardis.peer.Reply {
        return switch (frame[3]) {
            T.goaway => .{ .kind = .terminal, .code = if (frame.len >= 17) std.mem.readInt(u32, frame[13..17], .big) else null },
            T.headers, T.data => .{ .kind = .application },
            else => .{},
        };
    }

    /// Known attacks, written once with the peer's primitives. The random
    /// campaign draws among them as well as among generated frames.
    pub const attacks = struct {
        /// Opens a stream and resets it, many times (CVE-2023-44487).
        pub fn rapid_reset(p: anytype) !void {
            const n: u32 = 400 + @as(u32, @intCast(p.draw(600)));
            var frames: [64]u8 = undefined;
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const stream = 1001 + 2 * i;
                var w: Io.Writer = .fixed(&frames);
                // HEADERS with one literal, no END_STREAM, then RST_STREAM CANCEL.
                try putFrame(&w, T.headers, F.end_headers, stream, &.{ 0x00, 1, 'a', 1, 'b' });
                try putFrame(&w, T.rst_stream, 0, stream, &.{ 0, 0, 0, 8 });
                try p.sendRaw(frames[0..w.end]);
            }
        }

        /// A header block that never ends: CONTINUATION after CONTINUATION.
        pub fn continuation_flood(p: anytype) !void {
            var payload: [1024]u8 = undefined;
            @memset(&payload, 0x00);
            var frame: [9 + 1024]u8 = undefined;
            const stream: u32 = 3001;
            var w: Io.Writer = .fixed(&frame);
            try putFrame(&w, T.headers, 0, stream, &.{ 0x00, 1, 'a', 1, 'b' });
            try p.sendRaw(frame[0..w.end]);
            const n: u32 = 64 + @as(u32, @intCast(p.draw(192)));
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                w = .fixed(&frame);
                // Literal fields without indexing, empty name, 1020-byte value.
                var pw: Io.Writer = .fixed(&payload);
                pw.writeByte(0x00) catch {};
                putString(&pw, "") catch {};
                putInt(&pw, 0, 7, payload.len - 4) catch {};
                try putFrame(&w, T.continuation, 0, stream, &payload);
                try p.sendRaw(frame[0..w.end]);
            }
        }

        /// One 4 KiB table entry, then thousands of one-byte references to it.
        pub fn hpack_bomb(p: anytype) !void {
            var payload: [frame_max]u8 = undefined;
            var pw: Io.Writer = .fixed(&payload);
            const value_len = 4000;
            pw.writeByte(0x40) catch {};
            putString(&pw, "x") catch {};
            putInt(&pw, 0, 7, value_len) catch {};
            for (0..value_len) |_| pw.writeByte('v') catch {};
            const refs: usize = 2000 + @as(usize, @intCast(p.draw(4000)));
            for (0..refs) |_| pw.writeByte(0x80 | 62) catch break;
            var frame: [9 + frame_max]u8 = undefined;
            var w: Io.Writer = .fixed(&frame);
            try putFrame(&w, T.headers, F.end_headers | F.end_stream, 5001, payload[0..pw.end]);
            try p.sendRaw(frame[0..w.end]);
        }

        /// A legal client at the server's limit: as many open streams as
        /// it advertises, each with its state held. Not an attack: what a
        /// correct server must hold within its bound.
        pub fn open_streams(p: anytype) !void {
            var frames: [32]u8 = undefined;
            var i: u32 = 0;
            while (i < streams_max) : (i += 1) {
                var w: Io.Writer = .fixed(&frames);
                try putFrame(&w, T.headers, F.end_headers, 9001 + 2 * i, &.{ 0x00, 1, 'a', 1, 'b' });
                try p.sendRaw(frames[0..w.end]);
            }
        }

        /// CONTINUATION on another stream than its HEADERS: a protocol
        /// error the server must answer with GOAWAY(PROTOCOL_ERROR).
        pub fn misplaced_continuation(p: anytype) !void {
            var frames: [64]u8 = undefined;
            var w: Io.Writer = .fixed(&frames);
            try putFrame(&w, T.headers, 0, 7001, &.{ 0x00, 1, 'a', 1, 'b' });
            try putFrame(&w, T.continuation, F.end_headers, 7003, &.{ 0x00, 1, 'c', 1, 'd' });
            try p.sendRaw(frames[0..w.end]);
            p.violated();
        }
    };
};

pub const Peer = tardis.peer.Peer(H2);

// ---------------------------------------------------------------------------
// The server

const Entry = struct { name: []u8, value: []u8 };
const Stream = struct { id: u32, state: []u8, reset: bool = false };

const Conn = struct {
    io: Io,
    gpa: std.mem.Allocator,
    variant: Variant,
    w: Io.net.Stream.Writer,
    table: std.ArrayList(Entry) = .empty,
    table_size: usize = 0,
    streams: std.ArrayList(Stream) = .empty,
    block: std.ArrayList(u8) = .empty,
    block_stream: ?u32 = null,
    block_end_stream: bool = false,
    last_stream: u32 = 0,
    resets: u32 = 0,
    gone: bool = false,

    fn deinit(c: *Conn) void {
        for (c.table.items) |e| c.free(e);
        c.table.deinit(c.gpa);
        for (c.streams.items) |s| c.gpa.free(s.state);
        c.streams.deinit(c.gpa);
        c.block.deinit(c.gpa);
    }

    fn free(c: *Conn, e: Entry) void {
        c.gpa.free(e.name);
        c.gpa.free(e.value);
    }

    fn write(c: *Conn, kind: u8, flags: u8, stream: u32, payload: []const u8) !void {
        try putFrame(&c.w.interface, kind, flags, stream, payload);
        try c.w.interface.flush();
    }

    /// GOAWAY with `code`, then the connection ends.
    fn goaway(c: *Conn, code: u32) !void {
        var p: [8]u8 = undefined;
        std.mem.writeInt(u32, p[0..4], c.last_stream, .big);
        std.mem.writeInt(u32, p[4..8], code, .big);
        c.write(T.goaway, 0, 0, &p) catch {};
        return error.ConnectionEnded;
    }

    fn respond(c: *Conn, stream: u32) !void {
        // :status 200 as a literal without indexing, then "ok".
        try c.write(T.headers, F.end_headers, stream, &.{ 0x00, 7, ':', 's', 't', 'a', 't', 'u', 's', 3, '2', '0', '0' });
        try c.write(T.data, F.end_stream, stream, "ok");
    }

    fn findStream(c: *Conn, stream: u32) ?usize {
        for (c.streams.items, 0..) |s, i| if (s.id == stream) return i;
        return null;
    }

    fn closeStream(c: *Conn, i: usize) void {
        c.gpa.free(c.streams.items[i].state);
        _ = c.streams.swapRemove(i);
    }

    fn openStreams(c: *Conn) usize {
        var n: usize = 0;
        for (c.streams.items) |s| n += @intFromBool(!s.reset);
        return n;
    }

    fn evict(c: *Conn) void {
        while (c.table_size > table_max and c.table.items.len > 0) {
            const e = c.table.orderedRemove(c.table.items.len - 1);
            c.table_size -= e.name.len + e.value.len + 32;
            c.free(e);
        }
    }

    /// Decodes the header block: the header list is built and dropped.
    fn decode(c: *Conn) !void {
        const b = c.block.items;
        var list: std.ArrayList(u8) = .empty;
        defer list.deinit(c.gpa);
        var at: usize = 0;
        while (at < b.len) {
            const first = b[at];
            if (first & 0x80 != 0) {
                const idx = getInt(b, &at, 7) orelse return c.goaway(E.compression);
                const e = c.entry(idx) orelse return c.goaway(E.compression);
                try c.addToList(&list, e.name, e.value);
            } else if (first & 0xe0 == 0x20) {
                const size = getInt(b, &at, 5) orelse return c.goaway(E.compression);
                if (size > table_max) return c.goaway(E.compression);
            } else {
                // A literal: with incremental indexing (01xxxxxx, 6-bit name
                // index), or without (0000xxxx / 0001xxxx, 4-bit name index);
                // a name index of 0 means the name follows as a string.
                const index = first & 0x40 != 0;
                const name_index = getInt(b, &at, if (index) 6 else 4) orelse return c.goaway(E.compression);
                const name = if (name_index == 0)
                    c.string(b, &at) orelse return c.goaway(E.compression)
                else
                    (c.entry(name_index) orelse return c.goaway(E.compression)).name;
                const value = c.string(b, &at) orelse return c.goaway(E.compression);
                try c.addToList(&list, name, value);
                if (index) {
                    const e: Entry = .{ .name = try c.gpa.dupe(u8, name), .value = try c.gpa.dupe(u8, value) };
                    try c.table.insert(c.gpa, 0, e);
                    c.table_size += name.len + value.len + 32;
                    if (c.variant != .hpack_bomb) c.evict();
                }
            }
        }
    }

    /// Table entry `idx`: 1 to 61 the static table (placeholders here),
    /// then the dynamic table, newest first; null for 0 or past the end.
    fn entry(c: *Conn, idx: u64) ?Entry {
        if (idx == 0) return null;
        if (idx <= 61) return .{ .name = @constCast("s"), .value = @constCast("") };
        const d = idx - 62;
        if (d >= c.table.items.len) return null;
        return c.table.items[@intCast(d)];
    }

    fn string(c: *Conn, b: []const u8, at: *usize) ?[]const u8 {
        _ = c;
        if (at.* < b.len and b[at.*] & 0x80 != 0) return null; // Huffman: not in this subset
        const len = getInt(b, at, 7) orelse return null;
        if (len > b.len - at.*) return null;
        const s = b[at.*..][0..@intCast(len)];
        at.* += @intCast(len);
        return s;
    }

    fn addToList(c: *Conn, list: *std.ArrayList(u8), name: []const u8, value: []const u8) !void {
        if (c.variant != .hpack_bomb and list.items.len + name.len + value.len + 32 > list_max) return c.goaway(E.enhance_your_calm);
        try list.appendSlice(c.gpa, name);
        try list.appendSlice(c.gpa, value);
    }

    /// A whole header block for `stream` has arrived.
    fn request(c: *Conn, stream: u32, end_stream: bool) !void {
        try c.decode();
        c.block.clearRetainingCapacity();
        c.block_stream = null;
        if (end_stream) return c.respond(stream);
        if (c.openStreams() >= streams_max) {
            return c.write(T.rst_stream, 0, stream, &.{ 0, 0, 0, E.refused_stream });
        }
        const state = try c.gpa.alloc(u8, stream_state_bytes);
        @memset(state, 0);
        try c.streams.append(c.gpa, .{ .id = stream, .state = state });
    }

    fn frame(c: *Conn, kind: u8, flags: u8, stream: u32, payload: []const u8) !void {
        if (c.block_stream) |bs| {
            const misplaced = kind != T.continuation or stream != bs;
            // The whole difference for `ignores_violation`: a CONTINUATION
            // on another stream is taken as if it were on the right one.
            const forgiven = c.variant == .ignores_violation and kind == T.continuation;
            if (misplaced and !forgiven) return c.goaway(E.protocol);
        }
        switch (kind) {
            T.headers => {
                // Trailers: a second HEADERS, ending an open stream.
                if (stream != 0 and stream <= c.last_stream and flags & F.end_stream != 0) {
                    if (c.findStream(stream)) |i| {
                        if (flags & F.end_headers == 0) return c.goaway(E.protocol); // no trailers in pieces here
                        c.block.clearRetainingCapacity();
                        try c.appendBlock(payload);
                        try c.decode();
                        c.block.clearRetainingCapacity();
                        const was_reset = c.streams.items[i].reset;
                        c.closeStream(i);
                        if (!was_reset) try c.respond(stream);
                        return;
                    }
                }
                if (stream == 0 or stream % 2 == 0 or stream <= c.last_stream) return c.goaway(E.protocol);
                c.last_stream = stream;
                c.block.clearRetainingCapacity();
                try c.appendBlock(payload);
                c.block_end_stream = flags & F.end_stream != 0;
                if (flags & F.end_headers != 0) return c.request(stream, c.block_end_stream);
                c.block_stream = stream;
            },
            T.continuation => {
                const bs = c.block_stream orelse return c.goaway(E.protocol);
                try c.appendBlock(payload);
                if (flags & F.end_headers != 0) return c.request(bs, c.block_end_stream);
            },
            T.data => {
                if (stream == 0) return c.goaway(E.protocol);
                const i = c.findStream(stream) orelse return c.write(T.rst_stream, 0, stream, &.{ 0, 0, 0, E.stream_closed });
                if (c.streams.items[i].reset) return;
                if (flags & F.end_stream != 0) {
                    c.closeStream(i);
                    try c.respond(stream);
                }
            },
            T.rst_stream => {
                if (stream == 0 or payload.len != 4) return c.goaway(E.protocol);
                if (stream > c.last_stream) return c.goaway(E.protocol);
                c.resets += 1;
                if (c.findStream(stream)) |i| {
                    // The whole difference: the vulnerable server keeps a
                    // reset stream's state (its work goes on), and stops
                    // counting it as open.
                    if (c.variant == .rapid_reset) c.streams.items[i].reset = true else c.closeStream(i);
                }
                if (c.variant != .rapid_reset and c.resets > resets_max) return c.goaway(E.enhance_your_calm);
            },
            T.settings => {
                if (stream != 0) return c.goaway(E.protocol);
                if (payload.len % 6 != 0) return c.goaway(E.frame_size);
                if (flags & F.ack == 0) try c.write(T.settings, F.ack, 0, "");
            },
            T.ping => {
                if (stream != 0) return c.goaway(E.protocol);
                if (payload.len != 8) return c.goaway(E.frame_size);
                if (flags & F.ack == 0) try c.write(T.ping, F.ack, 0, payload);
            },
            T.window_update => {
                if (payload.len != 4) return c.goaway(E.frame_size);
                const increment = std.mem.readInt(u32, payload[0..4], .big) & 0x7fff_ffff;
                if (increment == 0) {
                    if (stream == 0) return c.goaway(E.protocol);
                    return c.write(T.rst_stream, 0, stream, &.{ 0, 0, 0, E.protocol });
                }
            },
            T.goaway => return error.ConnectionEnded,
            else => {}, // unknown frame types are ignored (RFC 9113 §4.1)
        }
    }

    fn appendBlock(c: *Conn, payload: []const u8) !void {
        if (c.variant != .continuation_flood and c.block.items.len + payload.len > block_max) return c.goaway(E.enhance_your_calm);
        try c.block.appendSlice(c.gpa, payload);
    }
};

fn serveConnection(io: Io, gpa: std.mem.Allocator, variant: Variant, stream: Io.net.Stream) void {
    defer stream.close(io);
    var wbuf: [256]u8 = undefined;
    var c: Conn = .{ .io = io, .gpa = gpa, .variant = variant, .w = stream.writer(io, &wbuf) };
    defer c.deinit();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    var got: [client_preface.len]u8 = undefined;
    r.interface.readSliceAll(&got) catch return;
    if (!std.mem.eql(u8, &got, client_preface)) return;
    c.write(T.settings, 0, 0, &.{ 0, 3, 0, 0, 0, streams_max }) catch return;
    var payload: [frame_max]u8 = undefined;
    while (true) {
        var h: [9]u8 = undefined;
        r.interface.readSliceAll(&h) catch return;
        const len = @as(u32, h[0]) << 16 | @as(u32, h[1]) << 8 | h[2];
        if (len > frame_max) {
            c.goaway(E.frame_size) catch {};
            return;
        }
        r.interface.readSliceAll(payload[0..len]) catch return;
        const sid = std.mem.readInt(u32, h[5..9], .big) & 0x7fff_ffff;
        c.frame(h[3], h[4], sid, payload[0..len]) catch return;
    }
}

fn server(io: Io, gpa: std.mem.Allocator, variant: Variant) !void {
    const any: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = port } };
    var listener = try any.listen(io, .{});
    defer listener.deinit(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const stream = try listener.accept(io);
        try group.concurrent(io, serveConnection, .{ io, gpa, variant, stream });
    }
}

// ---------------------------------------------------------------------------
// An honest client, for `expectServes`

fn honestRequest(env: *Env) !void {
    const io = env.io;
    const stream = try env.address(1, port).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var wbuf: [128]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(client_preface);
    try putFrame(&w.interface, T.settings, 0, 0, "");
    try putFrame(&w.interface, T.headers, F.end_headers | F.end_stream, 1, &.{ 0x00, 5, ':', 'p', 'a', 't', 'h', 1, '/' });
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = stream.reader(io, &rbuf);
    while (true) {
        const h = try r.interface.takeArray(9);
        const len = @as(usize, h[0]) << 16 | @as(usize, h[1]) << 8 | h[2];
        const kind = h[3];
        const flags = h[4];
        try r.interface.discardAll(len);
        if (kind == T.data and flags & F.end_stream != 0) return;
        if (kind == T.goaway) return error.Refused;
    }
}

// ---------------------------------------------------------------------------
// Scenarios

/// What the fixed server may hold for one connection, from its own
/// limits: every allowed stream's state, a whole header block, a whole
/// header list, the dynamic table, and slack for its lists' growth.
const bounds: tardis.peer.Bounds = .{
    .heap_growth_bytes_max = streams_max * (stream_state_bytes + 64) + 2 * block_max + 2 * list_max + 2 * table_max + 32 * 1024,
};

/// Which oracles a scenario applies: the vulnerable variants are each
/// judged by the one property their bug breaks, so a test that expects a
/// failure cannot pass on another one.
const Judge = enum { all, bound, violation };

fn judge(env: *Env, p: *Peer, which: Judge) !void {
    p.finish();
    if (which == .all or which == .bound) try p.expectBounded(bounds);
    if (which == .all or which == .violation) try p.expectClosedAfterViolation(.{ .codes = &.{E.protocol} });
    if (which != .all) return;
    try p.expectQuietAfterTerminal();
    try tardis.peer.expectServes(env, "an honest client is served after the attack", 100 * std.time.ns_per_ms, honestRequest, .{env});
}

/// One named attack against the server.
fn oneAttack(env: *Env, variant: Variant, comptime name: []const u8, which: Judge) !void {
    try env.spawnOn(1, server, .{ env.io, env.nodeAllocator(1), variant });
    var p: Peer = undefined;
    try p.connect(env, 1, port, .{});
    defer p.finish();
    @field(H2.attacks, name)(&p) catch |err| switch (err) {
        error.PeerGone => {},
        else => return err,
    };
    try judge(env, &p, which);
}

/// The random campaign: generated, mutated, split and flooded frames, and
/// the known attacks, in drawn order.
fn campaign(env: *Env, variant: Variant, which: Judge) !void {
    try env.spawnOn(1, server, .{ env.io, env.nodeAllocator(1), variant });
    var p: Peer = undefined;
    try p.connect(env, 1, port, .{});
    defer p.finish();
    try p.attack();
    try judge(env, &p, which);
}

fn Bodies(comptime variant: Variant, comptime which: Judge) type {
    return struct {
        fn rapidReset(env: *Env) !void {
            return oneAttack(env, variant, "rapid_reset", which);
        }
        fn continuationFlood(env: *Env) !void {
            return oneAttack(env, variant, "continuation_flood", which);
        }
        fn hpackBomb(env: *Env) !void {
            return oneAttack(env, variant, "hpack_bomb", which);
        }
        fn misplaced(env: *Env) !void {
            return oneAttack(env, variant, "misplaced_continuation", which);
        }
        fn openStreams(env: *Env) !void {
            return oneAttack(env, variant, "open_streams", which);
        }
        fn random(env: *Env) !void {
            return campaign(env, variant, which);
        }
    };
}

fn quiet() tardis.Options {
    var o = options;
    o.report = false;
    return o;
}

const test_gpa = std.testing.allocator;

test "h2_server: rapid reset grows the vulnerable server past its bound" {
    try std.testing.expectError(error.AssertionFailed, tardis.check(test_gpa, Bodies(.rapid_reset, .bound).rapidReset, quiet()));
}

test "h2_server: a CONTINUATION flood grows the vulnerable server past its bound" {
    try std.testing.expectError(error.AssertionFailed, tardis.check(test_gpa, Bodies(.continuation_flood, .bound).continuationFlood, quiet()));
}

test "h2_server: an HPACK bomb grows the vulnerable server past its bound" {
    try std.testing.expectError(error.AssertionFailed, tardis.check(test_gpa, Bodies(.hpack_bomb, .bound).hpackBomb, quiet()));
}

test "h2_server: a server that ignores a misplaced CONTINUATION fails the violation oracle" {
    try std.testing.expectError(error.AssertionFailed, tardis.check(test_gpa, Bodies(.ignores_violation, .violation).misplaced, quiet()));
}

test "h2_server: the random campaign, drawing the named attacks among its steps, finds rapid reset" {
    var o = quiet();
    o.iterations = 400;
    try std.testing.expectError(error.AssertionFailed, tardis.check(test_gpa, Bodies(.rapid_reset, .bound).random, o));
}

test "h2_server: the fixed server survives every named attack, and a client at its stream limit" {
    const B = Bodies(.fixed, .all);
    try tardis.check(test_gpa, B.rapidReset, options);
    try tardis.check(test_gpa, B.continuationFlood, options);
    try tardis.check(test_gpa, B.hpackBomb, options);
    try tardis.check(test_gpa, B.misplaced, options);
    try tardis.check(test_gpa, B.openStreams, options);
}

test "h2_server: the fixed server survives the random campaign" {
    var o = options;
    o.iterations = 200;
    try tardis.check(test_gpa, Bodies(.fixed, .all).random, o);
}
