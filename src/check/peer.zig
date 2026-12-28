//! Hostile peers: a protocol-aware attacker for a server under test, and
//! the oracles that judge how the server held up (docs/guide.md §10,
//! "Hostile peers"). Experimental (docs/stability.md).
//!
//! A protocol is described once, by a type `P` with:
//!
//! - `Message`: what the peer may send, a type `tardis.fuzz` can generate
//!   (a tagged union of frames, say). Each generated value comes from the
//!   run's decisions, so a failing attack shrinks and replays. Generation
//!   is stateless: each message is drawn on its own, so a sequence that
//!   only works in order (stream ids that increase, a handshake before
//!   data) is reached through `attacks`, not by chance.
//! - `encode(msg: Message, w: *std.Io.Writer) std.Io.Writer.Error!void`:
//!   its bytes on the wire. A message too large for the peer's scratch
//!   buffer is sent as far as it fits.
//!
//! and, optionally:
//!
//! - `preface: []const u8`, sent once on connecting (HTTP/2's preface).
//! - `length_fields: []const LengthField`, where in an encoded message a
//!   length lives, for mutations that lie about it.
//! - `replyLength(bytes: []const u8) ?usize`: the length of the first
//!   whole reply frame in `bytes`, or null until more has arrived (never
//!   0). Without it, a stream's replies are counted in bytes only; each
//!   datagram is always one reply.
//! - `classify(frame: []const u8) Reply`: what a reply frame means, for
//!   the oracles about closing and about quiet after a terminal frame. It
//!   must check a frame before it believes it when the network corrupts
//!   (`FaultOptions.datagram_corrupt_ppm`).
//! - `attacks`: a struct whose every `pub` declaration is a recipe
//!   `fn (p: anytype) !void` (keep helpers outside it), each one known
//!   attack written with the peer's primitives (`send`, `sendRaw`,
//!   `flood`, `drip`, `sendSplit`, `sendMutated`, `draw`, `violated`).
//!   The random campaign (`attack`) draws among them and among generated
//!   messages.
//!
//! The oracles: `expectBounded` (the server's heap and its replies grow no
//! faster than what the peer sent), `expectClosedAfterViolation` (a
//! protocol violation ends the connection in time, with an expected error
//! code), `expectQuietAfterTerminal` (no application frame after a GOAWAY
//! or a CONNECTION_CLOSE), and `expectServes` (an honest client is still
//! served after the attack).
//!
//! What this cannot see: CPU time (the simulation has none; count work
//! with `tardis_sec.work` and the security layer's amplification ledger),
//! timing side channels, and cryptography. It finds what an attack it
//! generates reaches; it proves nothing about attacks it does not try.

const std = @import("std");
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const root = @import("../root.zig");
const Env = root.Env;
const NodeId = root.NodeId;

/// Where an encoded message keeps a length, for `Mutation.lie_length`.
pub const LengthField = struct {
    /// Byte offset of the field in the encoded message.
    offset: u32,
    /// Its width: 1 to 8 bytes.
    bytes: u8,
    big_endian: bool = true,
};

/// What a reply frame means to the oracles.
pub const Reply = struct {
    kind: Kind = .other,
    /// The error code a terminal frame carries, if any.
    code: ?u64 = null,
    /// Where the server put this frame in its own order (QUIC's packet
    /// number). Over datagrams, which reorder, `expectQuietAfterTerminal`
    /// needs it: a frame sent before the terminal one may arrive after it.
    sequence: ?u64 = null,
    /// Which numbering `sequence` belongs to: a connection, or one of
    /// QUIC's packet-number spaces (Initial, Handshake, 1-RTT), each of
    /// which starts again at 0. Sequences are compared within a space only.
    space: u64 = 0,

    pub const Kind = enum {
        /// Control traffic: settings, acknowledgements, pings, window updates.
        other,
        /// Work done for the peer: a response's headers or data, a socket
        /// opened.
        application,
        /// The server says the connection is over: GOAWAY, CONNECTION_CLOSE.
        terminal,
    };
};

/// How the peer reaches the server.
pub const Transport = enum { stream, datagram };

pub const Options = struct {
    transport: Transport = .stream,
    /// Scratch for one encoded message; a longer one is cut to this.
    frame_bytes_max: u32 = 16 * 1024 + 9,
    /// The longest reply frame that is classified (larger ones are counted
    /// in bytes and skipped), and the largest datagram read whole.
    reply_bytes_max: u32 = 64 * 1024,
    /// Steps in a random campaign (`attack`); the number is drawn from 1 up
    /// to it (0 is taken as 1).
    steps_max: u32 = 48,
    /// Most copies of one message in a flood step (0 is taken as 1).
    flood_max: u32 = 512,
    /// Longest pause a campaign step draws.
    pause_ns_max: u64 = 5 * std.time.ns_per_ms,
    /// How long `finish` waits for the server to react: after a violation,
    /// before the peer half-closes (keep it at least the `within_ns` of
    /// `expectClosedAfterViolation`); and after the half-close, for the
    /// server to close.
    close_wait_ns: u64 = 200 * std.time.ns_per_ms,
    /// Connect retries while the server is not listening yet, 10 ms apart.
    connect_attempts: u32 = 50,
};

/// Byte-level changes to an encoded message.
pub const Mutation = enum(u8) {
    flip_bit,
    /// A byte set to 0, 0x7f, 0x80 or 0xff.
    boundary_byte,
    truncate,
    /// Bytes added at the end.
    extend,
    duplicate_range,
    delete_range,
    /// A declared length field set to 0, its maximum, or off by one.
    lie_length,
};

/// Limits for `expectBounded`; null is no limit.
///
/// Every allocation on the server's node counts against the heap limits,
/// whoever made it: keep other clients and the test's own allocations off
/// that node. The reply ratio is of bytes received over bytes sent, so it
/// is exact on a stream; over datagrams, duplication makes the server
/// receive more than was sent (and may then rightly answer more), and loss
/// or corruption hides replies: judge amplification with those faults off.
pub const Bounds = struct {
    /// The server node's heap may grow by at most this many bytes over
    /// what it held at `connect`, at its peak (a burst freed again counts).
    heap_growth_bytes_max: ?u64 = null,
    /// ... and by at most this many thousandths of a byte per byte sent.
    heap_growth_per_sent_byte_milli_max: ?u64 = null,
    /// Below this many bytes sent, `heap_growth_per_sent_byte_milli_max`
    /// is not checked: a short exchange's fixed costs would dominate it.
    heap_sent_bytes_min: u64 = 512,
    /// Bytes the server sent back per byte the peer sent, in thousandths
    /// (QUIC's limit before address validation is 3000). Checked from the
    /// first byte: one small spoofed request answered in full is the
    /// classic amplification attack.
    reply_per_sent_byte_milli_max: ?u64 = null,
};

/// What the reader task saw; shared with it.
const Rx = struct {
    bytes: u64 = 0,
    frames: u64 = 0,
    /// Frames `classify` called application.
    applications: u64 = 0,
    /// When the server closed or reset the connection (not when the peer
    /// gave up reading).
    closed_at: ?u64 = null,
    /// The connection ended with a reset, not an orderly close.
    reset: bool = false,
    terminal_seen: bool = false,
    terminal_at: u64 = 0,
    terminal_code: ?u64 = null,
    /// Application frames after the first terminal one, in arrival order
    /// (a stream only).
    after_terminal: u64 = 0,
    /// Per `Reply.space`: the lowest terminal sequence and the highest
    /// application one (datagrams, and streams that give sequences).
    spaces: [spaces_max]Space = undefined,
    spaces_len: u8 = 0,
    /// Unframed bytes of a stream reply, waiting for the rest of a frame.
    pending: []u8 = &.{},
    pending_len: usize = 0,
    /// Bytes of a frame too long to classify, still to be skipped.
    skip: u64 = 0,
    /// `replyLength` said 0: framing cannot go on, and replies are only
    /// counted in bytes from there.
    framing_lost: bool = false,
    /// A datagram reader's buffer.
    datagram: []u8 = &.{},

    const spaces_max = 16;
    const Space = struct { space: u64, terminal: ?u64 = null, application: ?u64 = null };

    fn spaceOf(rx: *Rx, space: u64) ?*Space {
        for (rx.spaces[0..rx.spaces_len]) |*s| if (s.space == space) return s;
        if (rx.spaces_len == spaces_max) return null;
        rx.spaces[rx.spaces_len] = .{ .space = space };
        rx.spaces_len += 1;
        return &rx.spaces[rx.spaces_len - 1];
    }
};

/// A hostile peer of protocol `P` (see the file's comment). Make one with
/// `connect`, which starts its reader task; end it with `finish` (put an
/// `errdefer p.finish()` after `connect`: `finish` may be called more than
/// once), then ask the oracles. It must not move while connected, and
/// must not be connected twice.
pub fn Peer(comptime P: type) type {
    comptime {
        if (!@hasDecl(P, "Message")) @compileError("tardis.peer: the protocol type needs `Message`");
        if (!@hasDecl(P, "encode")) @compileError("tardis.peer: the protocol type needs `encode`");
    }
    const has_lengths = @hasDecl(P, "length_fields") and P.length_fields.len != 0;
    return struct {
        const Self = @This();

        env: *Env,
        io: Io,
        options: Options,
        server: NodeId,
        to: IpAddress,
        stream: ?Io.net.Stream = null,
        socket: ?Io.net.Socket = null,
        writer: Io.net.Stream.Writer = undefined,
        scratch: []u8 = &.{},
        rx: Rx = .{},
        group: Io.Group = .init,
        heap: root.Env.HeapWatch = undefined,
        sent_bytes: u64 = 0,
        sent_frames: u64 = 0,
        /// The server closed or reset the connection while the peer wrote.
        gone: bool = false,
        gone_at: u64 = 0,
        violation_at: ?u64 = null,
        /// Campaign steps that sent something (see `violated`).
        steps_done: u64 = 0,
        /// When `finish` began to half-close: an ending after it answers
        /// that, not the violation.
        finish_at: ?u64 = null,
        finished: bool = false,

        /// Connects to `server_node` at `port` and starts reading replies.
        /// The server node's heap is watched from here. A server that
        /// refuses the preface leaves the peer `gone`, not an error.
        pub fn connect(self: *Self, env: *Env, server_node: NodeId, port: u16, options: Options) !void {
            self.* = .{ .env = env, .io = env.io, .options = options, .server = server_node, .to = env.address(server_node, port) };
            env.sim.orderUnknown();
            const gpa = env.allocator;
            self.scratch = try gpa.alloc(u8, options.frame_bytes_max);
            errdefer gpa.free(self.scratch);
            const pending_len: usize = if (@hasDecl(P, "replyLength") and options.transport == .stream) options.reply_bytes_max else 0;
            self.rx.pending = try gpa.alloc(u8, pending_len);
            errdefer gpa.free(self.rx.pending);
            const datagram_len: usize = if (options.transport == .datagram) options.reply_bytes_max else 0;
            self.rx.datagram = try gpa.alloc(u8, datagram_len);
            errdefer gpa.free(self.rx.datagram);
            switch (options.transport) {
                .stream => {
                    var attempts: u32 = 0;
                    const stream = while (true) : (attempts += 1) {
                        break self.to.connect(self.io, .{ .mode = .stream }) catch |err| switch (err) {
                            error.ConnectionRefused => {
                                if (attempts + 1 >= options.connect_attempts) return err;
                                try self.io.sleep(.fromMilliseconds(10), .awake);
                                continue;
                            },
                            else => return err,
                        };
                    };
                    self.stream = stream;
                    self.writer = stream.writer(self.io, &.{});
                },
                .datagram => {
                    const any: IpAddress = .{ .ip4 = .{ .bytes = .{ 0, 0, 0, 0 }, .port = 0 } };
                    self.socket = try any.bind(self.io, .{ .mode = .dgram });
                },
            }
            errdefer self.closeTransport();
            self.heap = try env.heapWatch(server_node);
            errdefer self.heap.stop(env);
            try self.group.concurrent(self.io, readLoop, .{self});
            if (@hasDecl(P, "preface")) self.sendRaw(P.preface) catch {};
        }

        fn closeTransport(self: *Self) void {
            if (self.stream) |s| s.close(self.io);
            if (self.socket) |s| s.close(self.io);
        }

        fn ended(self: *const Self) bool {
            return self.rx.terminal_seen or self.rx.closed_at != null or self.gone;
        }

        fn waitFor(self: *Self, ns: u64, comptime done: fn (*const Self) bool) void {
            var waited: u64 = 0;
            const tick: u64 = std.time.ns_per_ms;
            while (!done(self) and waited < ns) : (waited += tick) {
                self.io.sleep(.fromNanoseconds(@intCast(tick)), .awake) catch return;
            }
        }

        fn closedByServer(self: *const Self) bool {
            return self.rx.closed_at != null;
        }

        /// Stops sending; after a violation, waits up to
        /// `Options.close_wait_ns` for the server to end the connection;
        /// then half-closes, waits as long again for the server to close,
        /// and releases the connection. Call before the oracles and before
        /// the body returns (the buffers are on `env.allocator`). A second
        /// call does nothing.
        pub fn finish(self: *Self) void {
            if (self.finished) return;
            self.finished = true;
            if (self.violation_at != null) self.waitFor(self.options.close_wait_ns, ended);
            self.finish_at = self.env.nowNs();
            if (self.stream) |s| s.shutdown(self.io, .send) catch {};
            self.waitFor(self.options.close_wait_ns, closedByServer);
            self.group.cancel(self.io);
            self.closeTransport();
            self.heap.stop(self.env);
            const gpa = self.env.allocator;
            gpa.free(self.scratch);
            gpa.free(self.rx.pending);
            gpa.free(self.rx.datagram);
        }

        // --- sending -------------------------------------------------------

        /// Sends bytes as they are. Returns `error.PeerGone` once the
        /// server has closed or reset the connection; campaigns stop there.
        pub fn sendRaw(self: *Self, bytes: []const u8) !void {
            if (self.gone or self.finished) return error.PeerGone;
            switch (self.options.transport) {
                .stream => {
                    self.writer.interface.writeAll(bytes) catch return self.wentAway();
                    self.writer.interface.flush() catch return self.wentAway();
                },
                .datagram => self.socket.?.send(self.io, &self.to, bytes) catch |err| switch (err) {
                    error.MessageOversize => return,
                    else => return self.wentAway(),
                },
            }
            self.sent_bytes += bytes.len;
            self.sent_frames += 1;
        }

        fn wentAway(self: *Self) error{PeerGone} {
            if (!self.gone) self.gone_at = self.env.nowNs();
            self.gone = true;
            return error.PeerGone;
        }

        /// The encoding of `msg` in the scratch buffer (cut to fit).
        pub fn encode(self: *Self, msg: P.Message) []u8 {
            var w: Io.Writer = .fixed(self.scratch);
            P.encode(msg, &w) catch {};
            return self.scratch[0..w.end];
        }

        pub fn send(self: *Self, msg: P.Message) !void {
            try self.sendRaw(self.encode(msg));
        }

        /// `msg` encoded, then changed by one drawn `Mutation`.
        pub fn sendMutated(self: *Self, msg: P.Message) !void {
            const bytes = self.encode(msg);
            const n = self.mutate(bytes.len);
            self.note("peer: mutated");
            try self.sendRaw(self.scratch[0..n]);
        }

        /// `count` copies of `msg`: a flood of one frame type (SETTINGS,
        /// PING, CONTINUATION, empty DATA). The copies are the same bytes:
        /// a frame that must change from one to the next (a new stream id)
        /// needs an attack of its own.
        pub fn flood(self: *Self, msg: P.Message, count: u32) !void {
            const bytes = self.encode(msg);
            var i: u32 = 0;
            while (i < count) : (i += 1) try self.sendRaw(bytes);
        }

        /// `msg` a byte at a time, `gap_ns` apart (slowloris).
        pub fn drip(self: *Self, msg: P.Message, gap_ns: u64) !void {
            const bytes = self.encode(msg);
            for (0..bytes.len) |i| {
                try self.sendRaw(bytes[i..][0..1]);
                if (gap_ns != 0) self.io.sleep(.fromNanoseconds(@intCast(gap_ns)), .awake) catch return error.PeerGone;
            }
        }

        /// `msg` in pieces cut at drawn places, for a parser that assumes
        /// a frame arrives whole. Datagrams cannot be split; it sends whole.
        pub fn sendSplit(self: *Self, msg: P.Message) !void {
            const bytes = self.encode(msg);
            if (self.options.transport == .datagram or bytes.len < 2) return self.sendRaw(bytes);
            var at: usize = 0;
            while (at < bytes.len) {
                const left = bytes.len - at;
                const n: usize = 1 + @as(usize, @intCast(self.draw(@min(left, 64))));
                try self.sendRaw(bytes[at..][0..n]);
                at += n;
            }
        }

        /// Says the peer has just sent something the protocol forbids, for
        /// `expectClosedAfterViolation`. The first call counts. A call does
        /// not count once the server has ended the connection (nothing is
        /// left to judge), nor after a step of the random campaign has
        /// sent something: after arbitrary bytes, the server may rightly
        /// have framed the violation as part of an earlier frame (one that
        /// claimed a longer length, say), or have answered an earlier
        /// violation first, with its own code.
        pub fn violated(self: *Self) void {
            if (self.violation_at != null or self.ended() or self.steps_done != 0) return;
            self.violation_at = self.env.nowNs();
        }

        /// A generated message, from the run's decisions.
        pub fn generate(self: *Self) !P.Message {
            return self.env.fuzz(P.Message);
        }

        /// Uniform in `[0, n)`, from the run's decisions (shrinkable); 0
        /// when `n` is 0.
        pub fn draw(self: *Self, n: u64) u64 {
            if (n == 0) return 0;
            var g = self.env.sim.generator();
            return g.uniform(n);
        }

        // --- the random campaign -------------------------------------------

        /// A drawn number of steps, each one of: a generated message, a
        /// mutated one, one split into pieces, a flood of one, a pause, or
        /// one of `P.attacks`. Stops early when the server goes away, which
        /// is not itself a failure: the oracles judge it.
        pub fn attack(self: *Self) !void {
            const steps = 1 + self.draw(@max(self.options.steps_max, 1));
            var i: u64 = 0;
            while (i < steps) : (i += 1) {
                self.step() catch |err| switch (err) {
                    error.PeerGone => return,
                    else => return err,
                };
            }
        }

        const attack_names: []const [:0]const u8 = if (@hasDecl(P, "attacks")) std.meta.declarations(P.attacks) else &.{};

        fn step(self: *Self) !void {
            const kinds: u64 = 5 + @as(u64, @intFromBool(attack_names.len != 0));
            const kind = self.draw(kinds);
            // A pause sends nothing.
            defer if (kind != 4) {
                self.steps_done += 1;
            };
            switch (kind) {
                0 => try self.send(try self.generate()),
                1 => try self.sendMutated(try self.generate()),
                2 => try self.sendSplit(try self.generate()),
                3 => {
                    const msg = try self.generate();
                    const count: u32 = 1 + @as(u32, @intCast(self.draw(@max(self.options.flood_max, 1))));
                    self.note("peer: flood");
                    try self.flood(msg, count);
                },
                4 => {
                    const ns = self.draw(self.options.pause_ns_max + 1);
                    self.io.sleep(.fromNanoseconds(@intCast(ns)), .awake) catch return error.PeerGone;
                },
                else => {
                    const which = self.draw(attack_names.len);
                    inline for (attack_names, 0..) |name, k| {
                        if (k == which) {
                            self.note("peer: attack " ++ name);
                            try @field(P.attacks, name)(self);
                        }
                    }
                },
            }
        }

        fn note(self: *Self, comptime label: []const u8) void {
            const s = self.env.sim;
            s.trace.record(s.now_ns, s.current, .note, self.sent_bytes, self.sent_frames, 0, label);
        }

        /// Changes `scratch[0..len]` by one drawn mutation; the new length.
        /// Every mutation changes something: one that has no room (a full
        /// buffer to extend) flips a bit instead.
        fn mutate(self: *Self, len: usize) usize {
            const buf = self.scratch;
            if (len == 0) {
                if (buf.len == 0) return 0;
                buf[0] = @intCast(self.draw(256));
                return 1;
            }
            const kinds: u64 = if (has_lengths) 7 else 6;
            const room = buf.len - len;
            var m: Mutation = @fromBackingInt(@intCast(self.draw(kinds)));
            if (room == 0 and (m == .extend or m == .duplicate_range)) m = .flip_bit;
            switch (m) {
                .flip_bit => {
                    const at = self.draw(len);
                    buf[@intCast(at)] ^= @as(u8, 1) << @intCast(self.draw(8));
                    return len;
                },
                .boundary_byte => {
                    const values = [_]u8{ 0, 0x7f, 0x80, 0xff };
                    buf[@intCast(self.draw(len))] = values[@intCast(self.draw(values.len))];
                    return len;
                },
                .truncate => return @intCast(self.draw(len)),
                .extend => {
                    const n: usize = 1 + @as(usize, @intCast(self.draw(@min(room, 64))));
                    for (buf[len..][0..n]) |*b| b.* = @intCast(self.draw(256));
                    return len + n;
                },
                .duplicate_range => {
                    const at: usize = @intCast(self.draw(len));
                    const n = @min(1 + @as(usize, @intCast(self.draw(len - at))), room);
                    std.mem.copyBackwards(u8, buf[at + n .. len + n], buf[at..len]);
                    return len + n;
                },
                .delete_range => {
                    const at: usize = @intCast(self.draw(len));
                    const n: usize = 1 + @as(usize, @intCast(self.draw(len - at)));
                    std.mem.copyForwards(u8, buf[at .. len - n], buf[at + n .. len]);
                    return len - n;
                },
                .lie_length => if (comptime has_lengths) {
                    const fields = P.length_fields;
                    const f = fields[@intCast(self.draw(fields.len))];
                    const width: usize = @min(f.bytes, 8);
                    if (f.offset + width > len or width == 0) {
                        buf[0] ^= 1;
                        return len;
                    }
                    const field = buf[f.offset..][0..width];
                    const max: u64 = if (width == 8) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(width * 8)) - 1;
                    const old = readField(field, f.big_endian);
                    var new: u64 = switch (self.draw(4)) {
                        0 => 0,
                        1 => max,
                        2 => (old +% 1) & max,
                        else => (old -% 1) & max,
                    };
                    if (new == old) new = old ^ 1;
                    writeField(field, f.big_endian, new);
                    return len;
                } else unreachable,
            }
        }

        // --- reading ---------------------------------------------------------

        fn readLoop(self: *Self) void {
            switch (self.options.transport) {
                .stream => {
                    var buf: [4096]u8 = undefined;
                    const s = self.stream.?;
                    var r = s.reader(self.io, &.{});
                    while (true) {
                        var vec = [_][]u8{&buf};
                        const n = r.interface.readVec(&vec) catch {
                            // The peer giving up (a cancel) is not the
                            // server closing.
                            if (r.err) |e| if (e == error.Canceled) return;
                            self.closed(r.err != null);
                            return;
                        };
                        if (n == 0) continue;
                        self.received(buf[0..n]);
                    }
                },
                .datagram => {
                    const s = self.socket.?;
                    while (true) {
                        const msg = s.receive(self.io, self.rx.datagram) catch |err| switch (err) {
                            error.Canceled => return,
                            else => continue,
                        };
                        self.rx.bytes += msg.data.len;
                        self.frame(msg.data);
                    }
                },
            }
        }

        fn closed(self: *Self, reset: bool) void {
            if (self.rx.closed_at != null) return;
            self.rx.closed_at = self.env.nowNs();
            self.rx.reset = reset;
        }

        fn received(self: *Self, bytes: []const u8) void {
            self.rx.bytes += bytes.len;
            if (!@hasDecl(P, "replyLength") or self.rx.framing_lost) return;
            var rest = bytes;
            while (rest.len > 0) {
                if (self.rx.skip > 0) {
                    const n: usize = @intCast(@min(self.rx.skip, rest.len));
                    self.rx.skip -= n;
                    rest = rest[n..];
                    continue;
                }
                const room = self.rx.pending.len - self.rx.pending_len;
                const n = @min(room, rest.len);
                @memcpy(self.rx.pending[self.rx.pending_len..][0..n], rest[0..n]);
                self.rx.pending_len += n;
                rest = rest[n..];
                while (self.rx.pending_len > 0) {
                    const have = self.rx.pending[0..self.rx.pending_len];
                    const len = P.replyLength(have) orelse {
                        // A head longer than the buffer: framing is lost.
                        if (have.len == self.rx.pending.len) self.loseFraming();
                        break;
                    };
                    if (len == 0) {
                        self.loseFraming();
                        return;
                    }
                    if (len > self.rx.pending.len) {
                        // Too long to classify: counted, and skipped whole.
                        self.rx.skip = len - have.len;
                        self.rx.pending_len = 0;
                        break;
                    }
                    if (len > have.len) break;
                    self.frame(have[0..len]);
                    std.mem.copyForwards(u8, self.rx.pending[0 .. have.len - len], have[len..]);
                    self.rx.pending_len -= len;
                }
                if (self.rx.framing_lost) return;
            }
        }

        fn loseFraming(self: *Self) void {
            self.rx.framing_lost = true;
            self.rx.pending_len = 0;
        }

        fn frame(self: *Self, bytes: []const u8) void {
            self.rx.frames += 1;
            if (!@hasDecl(P, "classify")) return;
            const reply: Reply = P.classify(bytes);
            const datagram = self.options.transport == .datagram;
            const space = if (reply.sequence != null) self.rx.spaceOf(reply.space) else null;
            switch (reply.kind) {
                .terminal => {
                    if (space) |sp| sp.terminal = @min(reply.sequence.?, sp.terminal orelse reply.sequence.?);
                    if (!self.rx.terminal_seen) {
                        self.rx.terminal_seen = true;
                        self.rx.terminal_at = self.env.nowNs();
                        self.rx.terminal_code = reply.code;
                    }
                },
                .application => {
                    self.rx.applications += 1;
                    if (space) |sp| sp.application = @max(reply.sequence.?, sp.application orelse reply.sequence.?);
                    if (self.rx.terminal_seen and !datagram) self.rx.after_terminal += 1;
                },
                .other => {},
            }
        }

        // --- oracles ---------------------------------------------------------

        /// Bytes the server sent back.
        pub fn replyBytes(self: *const Self) u64 {
            return self.rx.bytes;
        }

        /// Reply frames `classify` called application (a response served,
        /// a socket opened): zero is what an unauthenticated peer must see.
        pub fn applicationReplies(self: *const Self) u64 {
            return self.rx.applications;
        }

        /// The server node's heap growth at its peak since `connect`.
        pub fn heapGrowth(self: *const Self) u64 {
            return self.heap.growth(self.env);
        }

        /// The server's memory and its replies stayed within `bounds`.
        pub fn expectBounded(self: *Self, bounds: Bounds) !void {
            const growth = self.heapGrowth();
            if (bounds.heap_growth_bytes_max) |max|
                try self.env.always("peer: the server's heap stays bounded", growth <= max);
            if (bounds.heap_growth_per_sent_byte_milli_max) |max|
                try self.env.always("peer: the server's heap grows no faster than the peer sends", self.sent_bytes < bounds.heap_sent_bytes_min or milli(growth, self.sent_bytes) <= max);
            if (bounds.reply_per_sent_byte_milli_max) |max|
                try self.env.always("peer: the server's replies are not amplified", milli(self.rx.bytes, self.sent_bytes) <= max);
        }

        pub const CloseExpectation = struct {
            /// The connection is ended (a terminal frame, a close, a reset)
            /// at most this long after the violation.
            within_ns: u64 = 100 * std.time.ns_per_ms,
            /// Error codes a terminal frame may carry; empty is any.
            codes: []const u64 = &.{},
        };

        /// If `violated` was called: the server ended the connection in
        /// time, by a terminal frame, a close or a reset, before the peer
        /// half-closed (an ending after that answers the half-close), and
        /// with a terminal frame carrying one of `codes` if it sent one.
        pub fn expectClosedAfterViolation(self: *Self, e: CloseExpectation) !void {
            const at = self.violation_at orelse return;
            const cutoff = self.finish_at orelse std.math.maxInt(u64);
            var end: ?u64 = null;
            if (self.rx.terminal_seen and self.rx.terminal_at < cutoff) end = self.rx.terminal_at;
            if (self.rx.closed_at) |c| if (c < cutoff) {
                end = @min(c, end orelse c);
            };
            if (self.gone) end = @min(self.gone_at, end orelse self.gone_at);
            try self.env.always("peer: a protocol violation ends the connection", end != null);
            try self.env.always("peer: a protocol violation ends the connection in time", end.? -| at <= e.within_ns);
            // A terminal frame stamped before the violation answered
            // something earlier (it was on its way when the peer wrote).
            if (e.codes.len != 0 and self.rx.terminal_seen and self.rx.terminal_at >= at and self.rx.terminal_at < cutoff) {
                const code = self.rx.terminal_code orelse 0;
                const known = std.mem.indexOfScalar(u64, e.codes, code) != null;
                try self.env.always("peer: a protocol violation ends the connection with an expected error code", known);
            }
        }

        /// No application frame after the server's first terminal frame:
        /// in arrival order over a stream; and, for frames that carry a
        /// `Reply.sequence`, by sequence within each `Reply.space` (over
        /// datagrams, which reorder, only those are judged).
        pub fn expectQuietAfterTerminal(self: *Self) !void {
            var quiet = self.rx.after_terminal == 0;
            for (self.rx.spaces[0..self.rx.spaces_len]) |sp| {
                if (sp.terminal) |t| if (sp.application) |a| {
                    quiet = quiet and a < t;
                };
            }
            try self.env.always("peer: nothing is served after a terminal frame", quiet);
        }
    };
}

/// `probe(args...)` completes, without an error, within `within_ns` of
/// virtual time: an honest client is still served (after an attack, or
/// during one). The probe runs as its own task; one still waiting at the
/// deadline is canceled and the run fails.
pub fn expectServes(env: *Env, comptime name: []const u8, within_ns: u64, comptime probe: anytype, args: std.meta.ArgsTuple(@TypeOf(probe))) !void {
    const State = struct {
        done: bool = false,
        failed: ?anyerror = null,
        fn run(st: *@This(), a: @TypeOf(args)) void {
            const R = @typeInfo(@TypeOf(probe)).@"fn".return_type.?;
            switch (@typeInfo(R)) {
                .error_union => _ = @call(.auto, probe, a) catch |err| {
                    st.failed = err;
                },
                else => _ = @call(.auto, probe, a),
            }
            st.done = true;
        }
    };
    var st: State = .{};
    var group: Io.Group = .init;
    try group.concurrent(env.io, State.run, .{ &st, args });
    var waited: u64 = 0;
    const tick: u64 = std.time.ns_per_ms;
    while (!st.done and waited < within_ns) : (waited += tick) {
        env.io.sleep(.fromNanoseconds(@intCast(tick)), .awake) catch break;
    }
    // Decided before the cancel: a probe the cancel ends did not finish.
    const served = st.done and st.failed == null;
    group.cancel(env.io);
    try env.always(name, served);
}

fn milli(num: u64, den: u64) u64 {
    // Nothing sent: a server that speaks first (a banner, its settings)
    // amplifies nothing of the peer's.
    return if (den == 0) 0 else num *| 1000 / den;
}

fn readField(b: []const u8, big: bool) u64 {
    var v: u64 = 0;
    for (0..b.len) |i| {
        const byte = if (big) b[i] else b[b.len - 1 - i];
        v = v << 8 | byte;
    }
    return v;
}

fn writeField(b: []u8, big: bool, v: u64) void {
    var x = v;
    for (0..b.len) |i| {
        const at = if (big) b.len - 1 - i else i;
        b[at] = @truncate(x);
        x >>= 8;
    }
}

test "length fields read and write both ways" {
    var b = [_]u8{ 0, 0, 0 };
    writeField(&b, true, 0x010203);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, &b);
    try std.testing.expectEqual(@as(u64, 0x010203), readField(&b, true));
    writeField(&b, false, 0x010203);
    try std.testing.expectEqualSlices(u8, &.{ 3, 2, 1 }, &b);
    try std.testing.expectEqual(@as(u64, 0x010203), readField(&b, false));
}
