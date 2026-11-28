//! `tardis.peer` over datagrams: a QUIC-shaped handshake server against a
//! hostile peer, with the network corrupting datagrams too.
//!
//! QUIC (RFC 9000 §8) lets a server send at most three times what it has
//! received from an address it has not validated, and requires a client's
//! Initial to fill 1200 bytes, so the server cannot be used to amplify a
//! spoofed request against someone else. The vulnerable server answers
//! any Initial with its whole handshake; the fixed one ignores a short
//! Initial and keeps to three times what it received. Both check every
//! packet's CRC and drop a damaged one.

const std = @import("std");
const tardis = @import("../root.zig");
const Io = std.Io;
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;

const port = 4433;
const initial_min = 1200;
const handshake_bytes = 3600;

const Variant = enum { fixed, amplifies };

const Quic = struct {
    pub const Message = union(enum) {
        initial: struct { conn: u32, pad: u16 },
        ping: struct { conn: u32 },
        close: struct { conn: u32, code: u8 },
    };

    pub const length_fields: []const tardis.peer.LengthField = &.{.{ .offset = 5, .bytes = 2 }};

    /// Type, connection, a 2-byte length of the padding, the padding, and a
    /// CRC-32 of all that.
    pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
        var buf: [2048]u8 = undefined;
        var b: Io.Writer = .fixed(&buf);
        switch (msg) {
            .initial => |m| {
                const pad = @min(m.pad, 1500);
                b.writeByte(1) catch {};
                b.writeInt(u32, m.conn, .big) catch {};
                b.writeInt(u16, pad, .big) catch {};
                b.splatByteAll(0, pad) catch {};
            },
            .ping => |m| {
                b.writeByte(2) catch {};
                b.writeInt(u32, m.conn, .big) catch {};
                b.writeInt(u16, 0, .big) catch {};
            },
            .close => |m| {
                b.writeByte(3) catch {};
                b.writeInt(u32, m.conn, .big) catch {};
                b.writeInt(u16, 1, .big) catch {};
                b.writeByte(m.code) catch {};
            },
        }
        try w.writeAll(buf[0..b.end]);
        try w.writeInt(u32, std.hash.Crc32.hash(buf[0..b.end]), .big);
    }

    /// A reply is its type, the server's 4-byte packet number, and a CRC-32
    /// at the end; a damaged one (the network corrupts both ways) is not
    /// believed, as QUIC believes no packet it cannot authenticate.
    pub fn classify(frame: []const u8) tardis.peer.Reply {
        if (frame.len < 9) return .{};
        const body = frame[0 .. frame.len - 4];
        if (std.mem.readInt(u32, frame[frame.len - 4 ..][0..4], .big) != std.hash.Crc32.hash(body)) return .{};
        const pn = std.mem.readInt(u32, frame[1..5], .big);
        return switch (frame[0]) {
            3 => .{ .kind = .terminal, .sequence = pn },
            4 => .{ .kind = .application, .sequence = pn },
            else => .{},
        };
    }

    pub const attacks = struct {
        /// Many small Initials, as from spoofed addresses.
        pub fn small_initials(p: anytype) !void {
            const n = 16 + p.draw(48);
            var i: u64 = 0;
            while (i < n) : (i += 1) try p.send(.{ .initial = .{ .conn = @intCast(i), .pad = 0 } });
        }
    };
};

const Peer = tardis.peer.Peer(Quic);

/// A packet whose CRC holds, or null.
fn verify(data: []const u8) ?[]const u8 {
    if (data.len < 11) return null;
    const body = data[0 .. data.len - 4];
    if (std.mem.readInt(u32, data[data.len - 4 ..][0..4], .big) != std.hash.Crc32.hash(body)) return null;
    const pad = std.mem.readInt(u16, body[5..7], .big);
    if (7 + @as(usize, pad) != body.len) return null;
    return body;
}

var acted_on_damage = false;

/// Sends `r` with a CRC-32 of it in its last four bytes.
fn sendSealed(io: Io, sock: *const Io.net.Socket, to: *const Io.net.IpAddress, r: []u8) !void {
    std.mem.writeInt(u32, r[r.len - 4 ..][0..4], std.hash.Crc32.hash(r[0 .. r.len - 4]), .big);
    try sock.send(io, to, r);
}

fn server(io: Io, variant: Variant) !void {
    const any: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = port } };
    const sock = try any.bind(io, .{ .mode = .dgram });
    defer sock.close(io);
    var received: u64 = 0;
    var sent: u64 = 0;
    // After a CONNECTION_CLOSE the connection is over: nothing more is
    // served on it (the oracle `expectQuietAfterTerminal` checks this, and
    // found it missing from the first draft of this test).
    var closed = false;
    var pn: u32 = 0;
    var buf: [2048]u8 = undefined;
    // Zeroed: sending bytes never written would send uninitialized memory, which
    // the security layer reports (CWE-908); it caught the first draft of this test.
    var reply: [1200]u8 = @splat(0);
    while (true) {
        const msg = try sock.receive(io, &buf);
        const body = verify(msg.data) orelse continue;
        // A damaged packet whose CRC still held would be acted on here;
        // with CRC-32 over these sizes that does not happen in a test.
        if (body[0] == 0 or body[0] > 3) acted_on_damage = true;
        received += msg.data.len;
        if (closed) continue;
        switch (body[0]) {
            1 => {
                if (variant == .fixed and msg.data.len < initial_min) continue;
                var left: u64 = handshake_bytes;
                while (left > 0) {
                    const n: usize = @intCast(@min(left, reply.len));
                    // The whole difference: before the client's address is
                    // validated, at most three times what it sent.
                    if (variant == .fixed and sent + n > 3 * received) break;
                    reply[0] = 4;
                    std.mem.writeInt(u32, reply[1..5], pn, .big);
                    pn += 1;
                    try sendSealed(io, &sock, &msg.from, reply[0..n]);
                    sent += n;
                    left -= n;
                }
            },
            2 => {
                var r: [9]u8 = .{ 5, 0, 0, 0, 0, 0, 0, 0, 0 };
                std.mem.writeInt(u32, r[1..5], pn, .big);
                pn += 1;
                try sendSealed(io, &sock, &msg.from, &r);
            },
            else => {
                closed = true;
                var r: [9]u8 = .{ 3, 0, 0, 0, 0, 0, 0, 0, 0 };
                std.mem.writeInt(u32, r[1..5], pn, .big);
                pn += 1;
                try sendSealed(io, &sock, &msg.from, &r);
            },
        }
    }
}

fn Body(comptime variant: Variant) type {
    return struct {
        fn run(env: *Env) !void {
            try env.spawnOn(1, server, .{ env.io, variant });
            var p: Peer = undefined;
            try p.connect(env, 1, port, .{ .transport = .datagram, .close_wait_ns = 20 * std.time.ns_per_ms });
            defer p.finish();
            try p.attack();
            p.finish();
            env.sometimes("the server answered something", p.replyBytes() > 0);
            try p.expectBounded(.{ .reply_per_sent_byte_milli_max = 3000 });
            try p.expectQuietAfterTerminal();
        }
    };
}

fn quietOptions(iterations: u32, corrupt: tardis.Ppm) tardis.Options {
    return .{
        .nodes = 2,
        .iterations = iterations,
        .swarm = false,
        .report = false,
        .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0, .datagram_corrupt_ppm = corrupt },
    };
}

test "peer: a server that answers short Initials in full amplifies, and the campaign finds it" {
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, Body(.amplifies).run, quietOptions(100, 0)));
}

test "peer: the fixed server keeps to three times what it received, over a corrupting network" {
    acted_on_damage = false;
    var o = quietOptions(150, 100_000);
    o.report = true;
    try tardis.check(gpa, Body(.fixed).run, o);
    try testing.expect(!acted_on_damage);
}

// ---------------------------------------------------------------------------
// The mutations, one at a time

const Tlv = struct {
    pub const Message = struct { kind: u8, len: u8 };
    pub const length_fields: []const tardis.peer.LengthField = &.{.{ .offset = 1, .bytes = 1 }};
    pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(&.{ msg.kind, msg.len });
        try w.splatByteAll('x', msg.len);
    }
};

/// The same without `length_fields`, which is optional.
const Plain = struct {
    pub const Message = Tlv.Message;
    pub fn encode(msg: Message, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(&.{ msg.kind, msg.len });
        try w.splatByteAll('x', msg.len);
    }
};

/// Every received datagram, for the mutation test.
var seen_lengths: [8]bool = @splat(false);
var seen_changed = false;

fn sink(io: Io) !void {
    const any: Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = port } };
    const sock = try any.bind(io, .{ .mode = .dgram });
    defer sock.close(io);
    var buf: [600]u8 = undefined;
    while (true) {
        const msg = try sock.receive(io, &buf);
        const d = msg.data;
        const whole = d.len == 7 and d[0] == 9 and d[1] == 5 and std.mem.allEqual(u8, d[2..], 'x');
        if (!whole) seen_changed = true;
        seen_lengths[@min(d.len, 7)] = true;
    }
}

fn mutateBody(env: *Env) !void {
    try env.spawnOn(1, sink, .{env.io});
    const msg: Tlv.Message = .{ .kind = 9, .len = 5 };
    var peer: tardis.peer.Peer(Tlv) = undefined;
    try peer.connect(env, 1, port, .{ .transport = .datagram, .close_wait_ns = std.time.ns_per_ms });
    for (0..8) |_| peer.sendMutated(msg) catch {};
    try env.io.sleep(.fromMilliseconds(5), .awake);
    peer.finish();
}

test "peer: mutations change a message, shorten it and lengthen it" {
    seen_lengths = @splat(false);
    seen_changed = false;
    try tardis.check(gpa, mutateBody, .{ .nodes = 2, .iterations = 30, .swarm = false, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
    try testing.expect(seen_changed);
    try testing.expect(seen_lengths[7]); // same length or longer
    var shorter = false;
    for (seen_lengths[0..7]) |s| shorter = shorter or s;
    try testing.expect(shorter);
}

fn plainBody(env: *Env) !void {
    try env.spawnOn(1, sink, .{env.io});
    var peer: tardis.peer.Peer(Plain) = undefined;
    try peer.connect(env, 1, port, .{ .transport = .datagram, .close_wait_ns = std.time.ns_per_ms });
    defer peer.finish();
    try peer.attack();
}

test "peer: a protocol without length fields mutates and campaigns" {
    try tardis.check(gpa, plainBody, .{ .nodes = 2, .iterations = 10, .swarm = false, .faults = .{ .datagram_loss_ppm = 0, .datagram_duplicate_ppm = 0 } });
}

fn neverAnswers(env: *Env) !void {
    try env.io.sleep(.fromSeconds(10), .awake);
}

fn starvedBody(env: *Env) !void {
    try tardis.peer.expectServes(env, "a probe that never finishes is not served", 10 * std.time.ns_per_ms, neverAnswers, .{env});
}

test "peer: expectServes fails a probe still waiting at its deadline" {
    try testing.expectError(error.AssertionFailed, tardis.check(gpa, starvedBody, .{ .iterations = 3, .swarm = false, .report = false }));
}
