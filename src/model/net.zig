//! Virtual network (plan §9 M2): TCP-like byte streams between simulated
//! nodes.
//!
//! This file holds only data structures and non-blocking state transitions;
//! `Sim.zig` adds blocking, cancelation and fault injection on top.
//!
//! Model:
//! * Node `n` has address `10.0.0.(n+1)`; `127.0.0.1` is the caller's node.
//! * Every stream socket owns a receive ring. A writer copies into the
//!   peer's ring and appends a *segment* with a delivery time
//!   (`now + one-way latency`, never earlier than the previous segment, so
//!   bytes stay in order). Only delivered bytes are readable.
//! * A link has a latency range and may have a speed (`LinkShape`): a segment
//!   then arrives once the link has carried all sent over it before.
//! * A full receive ring blocks the writer (flow control).
//! * Reachability is a directed bitmask matrix. A segment sent across a cut
//!   link is *held* and delivered after the link heals, as TCP
//!   retransmission would.
//! * Closing a socket with unread received data resets the peer instead of
//!   sending FIN, as Linux and Windows do.
//! * A crashed node's peers see either a reset or, for a black-holed
//!   connection, `ConnectionTimedOut` after a timeout.

const std = @import("std");
const assert = std.debug.assert;
const IpAddress = std.Io.net.IpAddress;
const Allocator = std.mem.Allocator;
const decide = @import("../sim/decide.zig");

pub const NodeId = u8;
/// The most nodes a simulation can have. A node's address is
/// `10.0.0.(node+1)`, and a reachability row is one `Reach`.
pub const nodes_limit = 128;
/// A row of the reachability matrix: one bit per node.
const Reach = u128;

comptime {
    assert(@bitSizeOf(Reach) == nodes_limit);
}

pub const Limits = struct {
    sockets_max: u16 = 64,
    rx_buffer_bytes: u32 = 16 * 1024,
    /// In-flight segments per receive ring (one is reserved for FIN).
    segments_max: u16 = 64,
    backlog_max: u8 = 16,
};

pub const Options = struct {
    /// One-way latency per segment, drawn uniformly per segment.
    latency_min_ns: u64 = 50_000,
    latency_max_ns: u64 = 2_000_000,
    /// `connect` without an explicit timeout gives up after this long when
    /// the destination is unreachable.
    connect_timeout_ns: u64 = 10 * std.time.ns_per_s,
    /// When a node crashes, a peer connection is black-holed (instead of
    /// reset) with this probability; it then fails with
    /// `ConnectionTimedOut` after `blackhole_timeout_ns`.
    blackhole_ppm: decide.Ppm = 300_000,
    blackhole_timeout_ns: u64 = 30 * std.time.ns_per_s,
    /// A connection whose sent data is held by a partition this long fails
    /// with `ConnectionTimedOut` (TCP retransmission gives up).
    retransmit_timeout_ns: u64 = 60 * std.time.ns_per_s,
    /// What each link between two nodes carries in a second, each way; null:
    /// no limit. What is sent waits for what was sent before it over the
    /// same link, by any socket. A node's own loopback has no limit.
    /// Experimental (docs/stability.md).
    bytes_per_s: ?u64 = null,
    /// Links that differ from the above, from the start of each run; of
    /// two that name one link the later holds. Experimental
    /// (docs/stability.md).
    links: []const LinkRule = &.{},
    /// The machines have IPv6 beside IPv4 (revision 214): node `n` is also
    /// `fd00::(n+1)` (`Env.address6`), `::1` is itself, names have an
    /// address of each kind, and a socket of `::` takes connections of both
    /// where the system does so by default. False: an IPv6 address is
    /// refused with `error.AddressFamilyUnsupported`, as on a machine
    /// without it. Experimental (docs/stability.md).
    ipv6: bool = false,
};

/// How one direction of a link differs from `Options`; null: as there.
pub const LinkShape = struct {
    /// One given alone moves the other out of its way.
    latency_min_ns: ?u64 = null,
    latency_max_ns: ?u64 = null,
    bytes_per_s: ?u64 = null,

    fn latency(l: LinkShape, o: Options) struct { u64, u64 } {
        const min = l.latency_min_ns orelse @min(o.latency_min_ns, l.latency_max_ns orelse o.latency_min_ns);
        return .{ min, @max(min, l.latency_max_ns orelse o.latency_max_ns) };
    }
};

/// The links from `from` to `to` (null: every node), one direction.
pub const LinkRule = struct {
    from: ?NodeId = null,
    to: ?NodeId = null,
    shape: LinkShape,
};

pub const ephemeral_port_first: u16 = 49152;
const backlog_cap = 32;

/// `bound`: a stream socket's port reserved by `bind`, before `listen` or
/// `connect` (system-call mode; `std.Io` has no such state).
pub const Kind = enum(u8) { free, listener, stream, dgram, bound };

pub const Fault = enum(u8) { none, reset, timed_out };

pub const Segment = struct {
    len: u32,
    deliver_at: u64,
    held: bool,
    fin: bool,
    /// Sender, for datagrams.
    src_node: NodeId = 0,
    src_port: u16 = 0,
    /// A datagram sent to a loopback address.
    loopback: bool = false,
    /// It came from one: what its receiver reads as its sender.
    from_loopback: bool = false,
    /// A datagram of IPv6.
    wire6: bool = false,
    /// Whether the socket asked for `IP_PKTINFO` when a datagram arrived;
    /// null: as it does now (system-call mode).
    asked_info: ?bool = null,
};

const no_peer: u16 = std.math.maxInt(u16);

/// What a socket is and which packets reach it.
pub const Stack = struct {
    /// An IPv6 socket: it names IPv4 addresses as `::ffff:a.b.c.d`.
    v6: bool = false,
    /// `IPV6_V6ONLY`.
    v6_only: bool = false,
    /// It takes packets of IPv4, of IPv6: both, for a socket bound to `::`
    /// that is not `v6_only`.
    takes4: bool = true,
    takes6: bool = false,
    /// The address of the machine it is bound to: packets to another do
    /// not reach it, and its own leave from there.
    at: At = .any,

    pub const At = enum(u8) { any, loopback, own };

    /// Whether a packet to `to` reaches it.
    pub fn hears(k: Stack, to: Destination) bool {
        return k.takes(to.wire6) and (k.at == .any or (k.at == .loopback) == to.loopback);
    }

    /// Whether what it sends to `to` comes from a loopback address. (To an
    /// address of the other kind, its own does not count.)
    pub fn fromLoopback(k: Stack, to: Destination) bool {
        return if (k.at == .any or !k.takes(to.wire6)) to.loopback else k.at == .loopback;
    }

    /// Whether the two cannot have one port.
    fn clashes(k: Stack, other: Stack) bool {
        if (!(k.takes4 and other.takes4) and !(k.takes6 and other.takes6)) return false;
        return k.at == .any or other.at == .any or k.at == other.at;
    }

    pub fn takes(k: Stack, wire6: bool) bool {
        return if (wire6) k.takes6 else k.takes4;
    }
};

/// Where a packet goes.
pub const Destination = struct {
    node: NodeId,
    port: u16,
    /// It is an IPv6 packet.
    wire6: bool = false,
    /// It is a loopback address of the machine.
    loopback: bool = false,
};

pub const Socket = struct {
    kind: Kind,
    generation: u16,
    node: NodeId,
    local_port: u16,
    stack: Stack = .{},
    /// A stream's packets are IPv6.
    wire6: bool = false,

    // Listener state.
    backlog: [backlog_cap]u16,
    backlog_len: u8,
    backlog_limit: u8,

    // Stream state.
    peer: u16,
    peer_generation: u16,
    peer_node: NodeId,
    peer_port: u16,
    /// True while the socket waits in a listener's backlog (kernel-owned).
    in_backlog: bool,
    /// The other end's address is a loopback one (`stack.at` is its own).
    loopback: bool = false,
    rx: []u8,
    rx_head: u32,
    /// Bytes buffered, delivered or not.
    rx_len: u32,
    /// Bytes delivered (readable).
    rx_ready: u32,
    segs: []Segment,
    seg_head: u16,
    seg_len: u16,
    last_deliver_at: u64,
    eof: bool,
    shut_send: bool,
    shut_recv: bool,
    fault: Fault,
    fault_at: u64,
    /// The fault was reported to a read or a write. Linux reports
    /// `sk_err` once; after it, reads end and writes break.
    fault_reported: bool,
    /// The process whose exit closes it, as `vfs.Handle.proc`.
    proc: u8 = 0,
    /// Non-zero while a sent segment is held by a cut link: the connection
    /// fails with `ConnectionTimedOut` at this time unless the link heals.
    rto_at: u64,
};

pub const RecvResult = union(enum) {
    data: usize,
    eof,
    fault: Fault,
    /// Nothing readable yet; the earliest virtual time at which that may
    /// change without another task acting, if any.
    would_block: ?u64,
};

pub const SendCheck = union(enum) {
    /// Bytes that may be written now.
    ready: u32,
    fault: Fault,
    shut_down,
    /// The peer closed; bytes are discarded and this socket is reset after
    /// a round trip.
    peer_gone,
    /// Reset after the peer's FIN had arrived (Linux: the socket was in
    /// CLOSE_WAIT, so `tcp_reset` records `EPIPE`, not `ECONNRESET`).
    broken_pipe,
    /// The peer's receive ring is full.
    would_block,
};

/// Told when a socket cannot be made because `Limits.sockets_max` sockets
/// are open (`Sim.limitHit`).
pub const LimitHook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, node: NodeId) void,
};

pub const Net = struct {
    gpa: Allocator,
    limits: Limits,
    limit_hook: ?LimitHook = null,
    sockets: []Socket,
    /// Every socket's receive buffer, `limits.rx_buffer_bytes` each. Empty
    /// until a run first opens a socket: a test without a network does not
    /// pay for it (1 MiB with the default limits).
    rx_pool: []u8,
    seg_pool: []Segment,
    node_count: u8,
    /// `Segment.asked_info` of the datagram read last.
    last_asked_info: ?bool = null,
    /// Whether that one was sent to a loopback address.
    last_loopback: bool = false,
    /// `reach[a] & (1 << b) != 0`: packets flow from node a to node b.
    reach: [nodes_limit]Reach,
    /// The same for IPv6 packets alone, which need both.
    reach6: [nodes_limit]Reach,
    ephemeral_next: [nodes_limit]u16,
    /// Every slot from here on is free: one past the highest slot a socket
    /// was opened in since `reset`. Scans of open sockets stop here.
    used: u16 = 0,
    /// `links[from * node_count + to]`; empty until a link is given a shape
    /// of its own or a speed (`shape`, `slow`, `begin`).
    links: []Link = &.{},
    /// `links` differs from what `begin` made of the options.
    shaped: bool = false,

    const Link = struct {
        shape: LinkShape = .{},
        /// `slow`: on top of the latency.
        extra_ns: u64 = 0,
        /// When it has carried all that was sent over it so far.
        busy_until: u64 = 0,
    };

    pub fn init(gpa: Allocator, limits: Limits, node_count: u8) !Net {
        assert(node_count >= 1 and node_count <= nodes_limit);
        assert(limits.sockets_max >= 1 and limits.sockets_max < 0xFFFF);
        assert(limits.segments_max >= 2);
        assert(limits.backlog_max >= 1 and limits.backlog_max <= backlog_cap);
        const n: usize = limits.sockets_max;
        const sockets = try gpa.alloc(Socket, n);
        errdefer gpa.free(sockets);
        const seg_pool = try gpa.alloc(Segment, n * limits.segments_max);
        errdefer gpa.free(seg_pool);
        var net: Net = .{
            .gpa = gpa,
            .limits = limits,
            .sockets = sockets,
            .rx_pool = &.{},
            .seg_pool = seg_pool,
            .node_count = node_count,
            .reach = undefined,
            .reach6 = undefined,
            .ephemeral_next = undefined,
        };
        for (sockets, 0..) |*s, i| {
            s.kind = .free;
            s.generation = 0;
            s.rx = &.{};
            s.segs = seg_pool[i * limits.segments_max ..][0..limits.segments_max];
        }
        net.reset();
        return net;
    }

    pub fn deinit(net: *Net) void {
        net.gpa.free(net.links);
        net.gpa.free(net.seg_pool);
        net.gpa.free(net.rx_pool);
        net.gpa.free(net.sockets);
        net.* = undefined;
    }

    /// Frees every socket and heals every link. Generations restart so
    /// handle values are identical across runs of a seed.
    pub fn reset(net: *Net) void {
        for (net.sockets) |*s| {
            s.kind = .free;
            s.generation = 0;
        }
        net.reach = @splat(std.math.maxInt(Reach));
        net.reach6 = @splat(std.math.maxInt(Reach));
        net.ephemeral_next = @splat(ephemeral_port_first);
        net.used = 0;
        @memset(net.links, .{});
        net.shaped = false;
    }

    /// The links as `o` has them, after `reset`.
    pub fn begin(net: *Net, o: Options) void {
        if (o.bytes_per_s == 0) badSpeed();
        if (o.bytes_per_s != null) net.needLinks();
        for (o.links) |l| net.shape(l);
        net.shaped = false;
    }

    /// The machine went down and is back: `reset`, but the links keep their
    /// shape, as the cables do.
    pub fn reboot(net: *Net) void {
        const links = net.links;
        const shaped = net.shaped;
        net.links = &.{};
        net.reset();
        net.links = links;
        net.shaped = shaped;
        for (links) |*l| l.* = .{ .shape = l.shape };
    }

    fn badSpeed() noreturn {
        @panic("tardis: a link that carries 0 bytes a second: use cutLink");
    }

    fn needLinks(net: *Net) void {
        if (net.links.len != 0) return;
        net.links = net.gpa.alloc(Link, @as(usize, net.node_count) * net.node_count) catch @panic("tardis: out of memory for the links");
        @memset(net.links, .{});
    }

    fn eachLink(net: *Net, from: ?NodeId, to: ?NodeId, comptime f: fn (*Link, anytype) void, x: anytype) void {
        net.needLinks();
        net.shaped = true;
        for (net.links, 0..) |*l, i| {
            if (from) |a| if (i / net.node_count != a) continue;
            if (to) |b| if (i % net.node_count != b) continue;
            f(l, x);
        }
    }

    /// Gives the links of `rule` their shape; what is on its way is not
    /// touched.
    pub fn shape(net: *Net, rule: LinkRule) void {
        if (rule.shape.bytes_per_s == 0) badSpeed();
        net.checkNodes(rule.from, rule.to);
        net.eachLink(rule.from, rule.to, struct {
            fn f(l: *Link, x: anytype) void {
                l.shape = x;
            }
        }.f, rule.shape);
    }

    fn checkNodes(net: *const Net, from: ?NodeId, to: ?NodeId) void {
        if ((from orelse 0) >= net.node_count or (to orelse 0) >= net.node_count) @panic("tardis: a link of a node that does not exist (Options.nodes)");
    }

    /// `extra_ns` on top of the latency of the links; 0 ends it.
    pub fn slow(net: *Net, from: ?NodeId, to: ?NodeId, extra_ns: u64) void {
        net.checkNodes(from, to);
        net.eachLink(from, to, struct {
            fn f(l: *Link, x: anytype) void {
                l.extra_ns = x;
            }
        }.f, extra_ns);
    }

    /// Whether any link is slowed (`slow`).
    pub fn anySlow(net: *const Net) bool {
        for (net.links) |l| if (l.extra_ns != 0) return true;
        return false;
    }

    /// Whether IPv6 packets are lost on some link (`setLink6`).
    pub fn anyCut6(net: *const Net) bool {
        for (net.reach6) |r| if (r != std.math.maxInt(Reach)) return true;
        return false;
    }

    fn linkOf(net: *const Net, from: NodeId, to: NodeId) ?*Link {
        if (net.links.len == 0 or from == to) return null;
        return &net.links[@as(usize, from) * net.node_count + to];
    }

    /// Whether the link may take longer than `o` has every link take.
    pub fn slower(net: *const Net, o: Options, from: NodeId, to: NodeId) bool {
        const l = net.linkOf(from, to) orelse return false;
        return l.extra_ns != 0 or l.shape.latency(o)[1] > @max(o.latency_min_ns, o.latency_max_ns);
    }

    /// The least time from `from` to `to`.
    pub fn leastLatency(net: *const Net, o: Options, from: NodeId, to: NodeId) u64 {
        const l = net.linkOf(from, to) orelse return o.latency_min_ns;
        return l.shape.latency(o)[0] +| l.extra_ns;
    }

    /// The slots that may hold a socket (`used`); the rest are free.
    fn live(net: *const Net) []Socket {
        return net.sockets[0..net.used];
    }

    /// True if the network is as `reset` leaves it: no socket was ever
    /// opened, no link cut, no port handed out.
    pub fn pristine(net: *const Net) bool {
        for (net.sockets) |s| if (s.kind != .free or s.generation != 0) return false;
        for (net.reach) |r| if (r != std.math.maxInt(Reach)) return false;
        for (net.reach6) |r| if (r != std.math.maxInt(Reach)) return false;
        if (net.shaped) return false;
        for (net.ephemeral_next) |p| if (p != ephemeral_port_first) return false;
        return true;
    }

    // ------------------------------------------------------------------
    // Addresses

    pub fn nodeAddress(node: NodeId) [4]u8 {
        return .{ 10, 0, 0, node + 1 };
    }

    /// Resolves an IPv4 destination seen from `from`. Null: no such host.
    pub fn nodeOf(net: *const Net, from: NodeId, bytes: [4]u8) ?NodeId {
        if (bytes[0] == 127) return from;
        if (bytes[0] == 10 and bytes[1] == 0 and bytes[2] == 0 and bytes[3] >= 1 and bytes[3] <= net.node_count) {
            return bytes[3] - 1;
        }
        return null;
    }

    /// True if `bytes` is an address `node` may listen on.
    pub fn isLocal(node: NodeId, bytes: [4]u8) bool {
        if (std.mem.eql(u8, &bytes, &.{ 0, 0, 0, 0 })) return true;
        if (bytes[0] == 127) return true;
        return std.mem.eql(u8, &bytes, &nodeAddress(node));
    }

    pub fn nodeAddress6(node: NodeId) [16]u8 {
        return .{ 0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, node + 1 };
    }

    const loopback4: [4]u8 = .{ 127, 0, 0, 1 };
    const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    const any6: [16]u8 = @splat(0);

    pub fn isLoopback(a: IpAddress) bool {
        return switch (a) {
            .ip4 => |x| x.bytes[0] == 127,
            .ip6 => |x| if (mapped(x.bytes)) |v4| v4[0] == 127 else std.mem.eql(u8, &x.bytes, &loopback6),
        };
    }

    /// The IPv4 address in an IPv4-mapped one.
    pub fn mapped(bytes: [16]u8) ?[4]u8 {
        return if (std.mem.eql(u8, bytes[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff })) bytes[12..16].* else null;
    }

    /// Resolves a destination seen from `from`. Null: no such host.
    pub fn destination(net: *const Net, from: NodeId, address: IpAddress) ?Destination {
        const v4: [4]u8 = switch (address) {
            .ip4 => |a| a.bytes,
            .ip6 => |a| mapped(a.bytes) orelse {
                // Linux takes the unspecified address for loopback.
                if (std.mem.eql(u8, &a.bytes, &loopback6) or std.mem.eql(u8, &a.bytes, &any6))
                    return .{ .node = from, .port = a.port, .wire6 = true, .loopback = true };
                const last = a.bytes[15];
                if (last == 0 or last > net.node_count or !std.mem.eql(u8, &a.bytes, &nodeAddress6(last - 1))) return null;
                return .{ .node = last - 1, .port = a.port, .wire6 = true };
            },
        };
        if (std.mem.eql(u8, &v4, &.{ 0, 0, 0, 0 })) return .{ .node = from, .port = address.getPort(), .loopback = true };
        const node = net.nodeOf(from, v4) orelse return null;
        return .{ .node = node, .port = address.getPort(), .loopback = v4[0] == 127 };
    }

    /// The socket a `bind` to `address` makes on `node`, or null: not an
    /// address of that node.
    pub fn stackOf(node: NodeId, address: IpAddress, v6_only: bool) ?Stack {
        switch (address) {
            .ip4 => |a| return if (isLocal(node, a.bytes)) .{ .at = at4(a.bytes) } else null,
            .ip6 => |a| {
                if (mapped(a.bytes)) |v4| return if (!v6_only and isLocal(node, v4)) .{ .v6 = true, .at = at4(v4) } else null;
                if (std.mem.eql(u8, &a.bytes, &any6)) return .{ .v6 = true, .v6_only = v6_only, .takes4 = !v6_only, .takes6 = true };
                if (!std.mem.eql(u8, &a.bytes, &loopback6) and !std.mem.eql(u8, &a.bytes, &nodeAddress6(node))) return null;
                // Linux makes such a socket an IPv6-only one.
                return .{ .v6 = true, .v6_only = true, .takes4 = false, .takes6 = true, .at = if (std.mem.eql(u8, &a.bytes, &loopback6)) .loopback else .own };
            },
        }
    }

    fn at4(host: [4]u8) Stack.At {
        return if (std.mem.eql(u8, &host, &.{ 0, 0, 0, 0 })) .any else if (host[0] == 127) .loopback else .own;
    }

    /// How a socket of `v6` or not names `node`, met over IPv6 or not.
    pub fn name(v6: bool, wire6: bool, loopback: bool, node: NodeId, port: u16) IpAddress {
        if (wire6) return .{ .ip6 = .{ .bytes = if (loopback) loopback6 else nodeAddress6(node), .port = port } };
        const a: std.Io.net.Ip4Address = .{ .bytes = if (loopback) loopback4 else nodeAddress(node), .port = port };
        return if (v6) .{ .ip6 = .fromIp4(a) } else .{ .ip4 = a };
    }

    // ------------------------------------------------------------------
    // Handles

    pub fn encode(net: *const Net, slot: u16) u32 {
        const g: u32 = net.sockets[slot].generation & 0x3FFF;
        return 0x4000_0000 | (g << 16) | (@as(u32, slot) + 1);
    }

    pub fn isSocketValue(value: u32) bool {
        return value & 0xC000_0000 == 0x4000_0000;
    }

    pub fn decode(net: *const Net, value: u32) error{InvalidHandle}!u16 {
        if (!isSocketValue(value)) return error.InvalidHandle;
        const slot_plus = value & 0xFFFF;
        if (slot_plus == 0 or slot_plus > net.sockets.len) return error.InvalidHandle;
        const slot: u16 = @intCast(slot_plus - 1);
        const s = &net.sockets[slot];
        if (s.kind == .free or s.in_backlog) return error.InvalidHandle;
        if ((s.generation & 0x3FFF) != ((value >> 16) & 0x3FFF)) return error.InvalidHandle;
        return slot;
    }

    // ------------------------------------------------------------------
    // Allocation

    /// Allocates the receive buffers, at the first socket of the first run
    /// that opens one. They are kept from then on. Host memory running out
    /// here is not something to report to the program under test.
    fn rxAttach(net: *Net) void {
        const each: usize = net.limits.rx_buffer_bytes;
        net.rx_pool = net.gpa.alloc(u8, net.sockets.len * each) catch @panic("tardis: out of host memory for the simulated network's receive buffers");
        for (net.sockets, 0..) |*s, i| s.rx = net.rx_pool[i * each ..][0..each];
    }

    fn alloc(net: *Net, kind: Kind, node: NodeId, port: u16, stack: Stack) ?u16 {
        if (net.rx_pool.len == 0) net.rxAttach();
        for (net.sockets, 0..) |*s, i| {
            if (s.kind != .free) continue;
            s.kind = kind;
            s.generation +%= 1;
            s.node = node;
            s.local_port = port;
            s.stack = stack;
            s.wire6 = false;
            s.backlog_len = 0;
            s.backlog_limit = 0;
            s.peer = no_peer;
            s.peer_generation = 0;
            s.peer_node = 0;
            s.peer_port = 0;
            s.in_backlog = false;
            s.loopback = false;
            s.rx_head = 0;
            s.rx_len = 0;
            s.rx_ready = 0;
            s.seg_head = 0;
            s.seg_len = 0;
            s.last_deliver_at = 0;
            s.eof = false;
            s.shut_send = false;
            s.shut_recv = false;
            s.fault = .none;
            s.fault_reported = false;
            s.proc = 0;
            s.fault_at = 0;
            s.rto_at = 0;
            net.used = @max(net.used, @as(u16, @intCast(i + 1)));
            return @intCast(i);
        }
        if (net.limit_hook) |h| h.f(h.ctx, node);
        return null;
    }

    fn release(net: *Net, slot: u16) void {
        net.sockets[slot].kind = .free;
    }

    /// Sockets owned by the application (excludes un-accepted connections).
    pub fn openCount(net: *const Net) u32 {
        var n: u32 = 0;
        for (net.live()) |*s| {
            if (s.kind != .free and !s.in_backlog) n += 1;
        }
        return n;
    }

    pub fn openCountOn(net: *const Net, node: NodeId) u32 {
        var n: u32 = 0;
        for (net.live()) |*s| {
            if (s.kind != .free and !s.in_backlog and s.node == node) n += 1;
        }
        return n;
    }

    /// TCP and UDP have separate port spaces, and so have IPv4 and IPv6,
    /// unless a socket takes both. So have two addresses of the machine,
    /// but a socket on every address has the port on each.
    pub fn portInUse(net: *const Net, node: NodeId, port: u16, dgram: bool, stack: Stack) bool {
        for (net.live()) |*s| {
            if (s.kind == .free or s.node != node or s.local_port != port) continue;
            if (!s.stack.clashes(stack)) continue;
            if ((s.kind == .dgram) == dgram) return true;
        }
        return false;
    }

    pub fn ephemeralPort(net: *Net, node: NodeId, dgram: bool, stack: Stack) ?u16 {
        var tries: u32 = 0;
        while (tries < 0x4000) : (tries += 1) {
            const p = net.ephemeral_next[node];
            net.ephemeral_next[node] = if (p == 0xFFFF) ephemeral_port_first else p + 1;
            if (!net.portInUse(node, p, dgram, stack)) return p;
        }
        return null;
    }

    pub fn listen(net: *Net, node: NodeId, port: u16, backlog: u31, stack: Stack) error{ AddressInUse, SystemResources }!u16 {
        if (net.portInUse(node, port, false, stack)) return error.AddressInUse;
        const slot = net.alloc(.listener, node, port, stack) orelse return error.SystemResources;
        net.sockets[slot].backlog_limit = @intCast(@max(1, @min(backlog, net.limits.backlog_max)));
        return slot;
    }

    /// Reserves a stream port, as a kernel's `bind` does.
    pub fn bindStream(net: *Net, node: NodeId, port: u16, stack: Stack) error{ AddressInUse, SystemResources }!u16 {
        if (net.portInUse(node, port, false, stack)) return error.AddressInUse;
        return net.alloc(.bound, node, port, stack) orelse error.SystemResources;
    }

    /// A bound stream socket starts listening on its port.
    pub fn listenBound(net: *Net, slot: u16, backlog: u31) void {
        const s = &net.sockets[slot];
        assert(s.kind == .bound);
        s.kind = .listener;
        s.backlog_len = 0;
        s.backlog_limit = @intCast(@max(1, @min(backlog, net.limits.backlog_max)));
    }

    /// A listener stops listening and keeps its port (as `bound`): the
    /// connections waiting in its queue are reset.
    pub fn unlisten(net: *Net, slot: u16, now_ns: u64, d: *decide.Decider, o: Options) void {
        const s = &net.sockets[slot];
        assert(s.kind == .listener);
        for (s.backlog[0..s.backlog_len]) |sv| {
            if (net.peerOf(sv)) |c| net.resetFromPeer(c, now_ns +| net.drawLatency(d, o, now_ns, s.node, net.sockets[c].node));
            net.release(sv);
        }
        s.backlog_len = 0;
        s.shut_recv = false;
        s.kind = .bound;
    }

    /// Frees a bound socket's reservation once its connection has the port.
    pub fn releaseBound(net: *Net, slot: u16) void {
        assert(net.sockets[slot].kind == .bound);
        net.release(slot);
    }

    pub fn findListener(net: *const Net, to: Destination) ?u16 {
        for (net.live(), 0..) |*s, i| {
            if (s.kind == .listener and s.node == to.node and s.local_port == to.port and s.stack.hears(to)) return @intCast(i);
        }
        return null;
    }

    pub fn reachable(net: *const Net, a: NodeId, b: NodeId, wire6: bool) bool {
        const bit = @as(Reach, 1) << @intCast(b);
        return net.reach[a] & bit != 0 and (!wire6 or net.reach6[a] & bit != 0);
    }

    pub const EstablishError = error{ ConnectionRefused, SystemResources };

    /// Creates a connected pair: the client socket (returned) and a server
    /// socket queued on `listener`'s backlog. `v6`: the client's socket is
    /// an IPv6 one; `wire6`: so are the packets.
    pub fn establish(net: *Net, client_node: NodeId, client_port: u16, listener: u16, v6: bool, wire6: bool) EstablishError!u16 {
        const l = &net.sockets[listener];
        assert(l.kind == .listener);
        if (l.backlog_len >= l.backlog_limit) return error.ConnectionRefused;
        // A connection has its port in the packets' own family.
        const c = net.alloc(.stream, client_node, client_port, .{ .v6 = v6, .takes4 = !wire6, .takes6 = wire6 }) orelse return error.SystemResources;
        const sv = net.alloc(.stream, l.node, l.local_port, .{ .v6 = l.stack.v6, .takes4 = !wire6, .takes6 = wire6 }) orelse {
            net.release(c);
            return error.SystemResources;
        };
        const cs = &net.sockets[c];
        const ss = &net.sockets[sv];
        cs.wire6 = wire6;
        ss.wire6 = wire6;
        cs.peer = sv;
        cs.peer_generation = ss.generation;
        cs.peer_node = ss.node;
        cs.peer_port = ss.local_port;
        ss.peer = c;
        ss.peer_generation = cs.generation;
        ss.peer_node = cs.node;
        ss.peer_port = cs.local_port;
        ss.in_backlog = true;
        l.backlog[l.backlog_len] = sv;
        l.backlog_len += 1;
        return c;
    }

    pub fn popBacklog(net: *Net, listener: u16) ?u16 {
        const l = &net.sockets[listener];
        if (l.backlog_len == 0) return null;
        const sv = l.backlog[0];
        std.mem.copyForwards(u16, l.backlog[0 .. l.backlog_len - 1], l.backlog[1..l.backlog_len]);
        l.backlog_len -= 1;
        net.sockets[sv].in_backlog = false;
        return sv;
    }

    /// The live peer of stream `slot`, or null if it closed.
    pub fn peerOf(net: *const Net, slot: u16) ?u16 {
        const s = &net.sockets[slot];
        if (s.peer == no_peer) return null;
        const p = &net.sockets[s.peer];
        if (p.kind != .stream or p.generation != s.peer_generation) return null;
        return s.peer;
    }

    // ------------------------------------------------------------------
    // Delivery

    /// Calls `f` with each time at which something already sent arrives or
    /// a connection fails by itself.
    pub fn eachDue(net: *const Net, ctx: anytype, comptime f: fn (@TypeOf(ctx), u64) void) void {
        for (net.live()) |*s| {
            if (s.kind == .free) continue;
            for (0..s.seg_len) |k| {
                const seg = &s.segs[(s.seg_head + k) % s.segs.len];
                if (!seg.held) f(ctx, seg.deliver_at);
            }
            if (s.fault != .none) f(ctx, s.fault_at);
            if (s.rto_at != 0) f(ctx, s.rto_at);
        }
    }

    /// The latency of one packet from `from` to `to`.
    pub fn drawLatency(net: *const Net, d: *decide.Decider, o: Options, now_ns: u64, from: NodeId, to: NodeId) u64 {
        const l = net.linkOf(from, to) orelse
            return d.latency(.net, now_ns, o.latency_min_ns, @max(o.latency_min_ns, o.latency_max_ns));
        const lo, const hi = l.shape.latency(o);
        return d.latency(.net, now_ns, lo, hi) +| l.extra_ns;
    }

    /// How long a link takes over `len` bytes.
    fn carries(len: u64, speed: u64) u64 {
        const ns = std.math.divCeil(u128, @as(u128, len) * std.time.ns_per_s, speed) catch unreachable;
        return std.math.lossyCast(u64, ns);
    }

    /// The bytes sent from `a` to `b` that have not arrived and that no
    /// cut holds.
    fn onTheWay(net: *const Net, a: NodeId, b: NodeId, now_ns: u64) u64 {
        var n: u64 = 0;
        for (net.live()) |*s| {
            if (s.node != b) continue;
            switch (s.kind) {
                .stream => if (s.peer_node == a) for (0..s.seg_len) |k| {
                    const seg = &s.segs[(s.seg_head + k) % s.segs.len];
                    if (!seg.held and seg.deliver_at > now_ns) n += seg.len;
                },
                .dgram => for (s.segs[0..s.seg_len]) |*seg| {
                    if (seg.src_node == a and seg.deliver_at > now_ns) n += seg.len;
                },
                else => {},
            }
        }
        return n;
    }

    /// When the last of `len` bytes sent now is there: once the link has
    /// carried what was sent before, and these, and the latency.
    fn arrival(net: *const Net, d: *decide.Decider, o: Options, now_ns: u64, from: NodeId, to: NodeId, len: usize) u64 {
        const latency = net.drawLatency(d, o, now_ns, from, to);
        const l = net.linkOf(from, to) orelse return now_ns + latency;
        const speed = l.shape.bytes_per_s orelse o.bytes_per_s orelse return now_ns +| latency;
        l.busy_until = @max(now_ns, l.busy_until) +| carries(len, speed);
        return l.busy_until +| latency;
    }

    /// Moves delivered segments of `slot`'s receive ring into the readable
    /// region.
    pub fn settle(net: *Net, slot: u16, now_ns: u64) void {
        const s = &net.sockets[slot];
        while (s.seg_len > 0) {
            const seg = &s.segs[s.seg_head];
            if (seg.held or seg.deliver_at > now_ns) break;
            // A segment due after the socket's reset is never accepted:
            // the socket is closed by then (Linux: TCP_CLOSE).
            if (s.fault != .none and seg.deliver_at > s.fault_at) break;
            if (seg.fin) s.eof = true;
            s.rx_ready += seg.len;
            s.seg_head = @intCast((s.seg_head + 1) % s.segs.len);
            s.seg_len -= 1;
        }
    }

    /// Earliest future time at which `slot` may become readable on its own.
    fn nextEvent(net: *const Net, slot: u16) ?u64 {
        const s = &net.sockets[slot];
        var best: ?u64 = null;
        if (s.seg_len > 0) {
            const seg = s.segs[s.seg_head];
            if (!seg.held) best = seg.deliver_at;
        }
        if (s.fault != .none) best = if (best) |b| @min(b, s.fault_at) else s.fault_at;
        if (s.rto_at != 0) best = if (best) |b| @min(b, s.rto_at) else s.rto_at;
        return best;
    }

    /// A stream has something for a read by now: data, its end, a fault,
    /// or reading shut down.
    pub fn streamReadable(net: *Net, slot: u16, now_ns: u64) bool {
        net.settle(slot, now_ns);
        const s = &net.sockets[slot];
        return s.rx_ready > 0 or s.eof or s.shut_recv or activeFault(s, now_ns) != null;
    }

    /// A write on a stream would not wait (it may fail).
    pub fn streamWritable(net: *Net, slot: u16, now_ns: u64) bool {
        return net.checkSend(slot, now_ns) != .would_block;
    }

    /// The peer's FIN has arrived by now (read or not).
    pub fn finArrived(net: *Net, slot: u16, now_ns: u64) bool {
        net.settle(slot, now_ns);
        return net.sockets[slot].eof;
    }

    /// The stream was reset by now (its peer's RST arrived).
    pub fn isReset(net: *const Net, slot: u16, now_ns: u64) bool {
        return activeFault(&net.sockets[slot], now_ns) == .reset;
    }

    fn activeFault(s: *const Socket, now_ns: u64) ?Fault {
        if (s.fault != .none and s.fault_at <= now_ns) return s.fault;
        if (s.rto_at != 0 and s.rto_at <= now_ns) return .timed_out;
        return null;
    }

    pub fn recv(net: *Net, slot: u16, data: []const []u8, limit: usize, now_ns: u64) RecvResult {
        net.settle(slot, now_ns);
        const s = &net.sockets[slot];
        if (activeFault(s, now_ns)) |f| {
            // After the peer's FIN, what arrived stays readable, then the
            // end, whatever the error: Linux checks `SOCK_DONE` before
            // `sk_err`. Only a write sees the error. Without the FIN, bytes
            // that arrived before the error are read first (Linux copies
            // the receive queue before it looks at `sk_err`), then the
            // error, once (`faultReported`), then the end.
            if (!s.eof and s.rx_ready == 0) {
                if (s.fault_reported) return .eof;
                return .{ .fault = f };
            }
        }
        if (s.shut_recv) return .eof;
        if (s.rx_ready > 0) {
            var want: usize = @min(limit, s.rx_ready);
            var done: usize = 0;
            for (data) |d| {
                if (want == 0) break;
                const n = @min(d.len, want);
                net.ringRead(slot, d[0..n]);
                done += n;
                want -= n;
            }
            return .{ .data = done };
        }
        if (s.eof) return .eof;
        return .{ .would_block = net.nextEvent(slot) };
    }

    /// Copies up to `out.len` of a stream's readable bytes and leaves them
    /// to be read (`MSG_PEEK`): how many, 0 when none has arrived.
    pub fn peekStream(net: *Net, slot: u16, out: []u8, now_ns: u64) usize {
        net.settle(slot, now_ns);
        const s = &net.sockets[slot];
        // Shut down for reading, a read says the end (`recv`): so does a
        // look.
        if (s.shut_recv) return 0;
        const n: usize = @min(out.len, s.rx_ready);
        const cap: u32 = @intCast(s.rx.len);
        var at = s.rx_head;
        for (out[0..n]) |*b| {
            b.* = s.rx[at];
            at = (at + 1) % cap;
        }
        return n;
    }

    fn ringRead(net: *Net, slot: u16, out: []u8) void {
        const s = &net.sockets[slot];
        assert(out.len <= s.rx_ready);
        const cap: u32 = @intCast(s.rx.len);
        for (out) |*b| {
            b.* = s.rx[s.rx_head];
            s.rx_head = (s.rx_head + 1) % cap;
        }
        s.rx_len -= @intCast(out.len);
        s.rx_ready -= @intCast(out.len);
    }

    pub fn checkSend(net: *Net, slot: u16, now_ns: u64) SendCheck {
        net.settle(slot, now_ns);
        const s = &net.sockets[slot];
        if (activeFault(s, now_ns)) |f| {
            // CLOSE_WAIT only: with our own FIN sent too (LAST_ACK) Linux
            // records `ECONNRESET`.
            if (f == .reset and s.eof and !s.shut_send) return .broken_pipe;
            // Reported once already: the socket is closed (`EPIPE`).
            if (s.fault_reported) return .broken_pipe;
            return .{ .fault = f };
        }
        if (s.shut_send) return .shut_down;
        const p = net.peerOf(slot) orelse return .peer_gone;
        const ps = &net.sockets[p];
        // One segment slot stays free for FIN.
        if (ps.seg_len + 1 >= ps.segs.len) return .would_block;
        const free: u32 = @as(u32, @intCast(ps.rx.len)) - ps.rx_len;
        if (free == 0) return .would_block;
        return .{ .ready = free };
    }

    /// Appends `bytes` to the peer's ring. Call `commit` once afterwards.
    pub fn push(net: *Net, slot: u16, bytes: []const u8) void {
        const p = net.peerOf(slot).?;
        const ps = &net.sockets[p];
        const cap: u32 = @intCast(ps.rx.len);
        assert(bytes.len <= cap - ps.rx_len);
        var tail = (ps.rx_head + ps.rx_len) % cap;
        for (bytes) |b| {
            ps.rx[tail] = b;
            tail = (tail + 1) % cap;
        }
        ps.rx_len += @intCast(bytes.len);
    }

    /// Records a segment of `len` pushed bytes (or a FIN) from `slot` to its
    /// peer.
    pub fn commit(net: *Net, slot: u16, len: u32, fin: bool, now_ns: u64, d: *decide.Decider, o: Options) void {
        const s = &net.sockets[slot];
        const p = net.peerOf(slot).?;
        const ps = &net.sockets[p];
        assert(ps.seg_len < ps.segs.len);
        const held = !net.reachable(s.node, ps.node, s.wire6);
        if (held and s.rto_at == 0) s.rto_at = now_ns + o.retransmit_timeout_ns;
        var at: u64 = std.math.maxInt(u64);
        if (!held) {
            at = @max(net.arrival(d, o, now_ns, s.node, ps.node, len), ps.last_deliver_at);
            ps.last_deliver_at = at;
        }
        const idx = (ps.seg_head + ps.seg_len) % ps.segs.len;
        ps.segs[idx] = .{ .len = len, .deliver_at = at, .held = held, .fin = fin };
        ps.seg_len += 1;
        // Data for a peer that shut down both ways (FIN sent, reading shut:
        // Linux's FIN_WAIT with RCV_SHUTDOWN) aborts the connection: the
        // peer resets itself and answers with RST (RFC 1122 4.2.2.13).
        if (len > 0 and !held and ps.shut_recv and ps.shut_send) {
            net.setFault(p, .reset, at);
            net.resetFromPeer(slot, at +| net.drawLatency(d, o, at, ps.node, s.node));
        }
    }

    /// A reset from `slot`'s peer, sent at `at`: it arrives after every
    /// segment the peer sent before it (a FIN among them), as TCP orders
    /// them.
    pub fn resetFromPeer(net: *Net, slot: u16, at: u64) void {
        net.setFault(slot, .reset, @max(at, net.sockets[slot].last_deliver_at));
    }

    /// The caller reported `slot`'s fault to the program.
    pub fn faultReported(net: *Net, slot: u16) void {
        net.sockets[slot].fault_reported = true;
    }

    /// Marks `slot` as failing with `fault` from `at` on.
    pub fn setFault(net: *Net, slot: u16, fault: Fault, at: u64) void {
        const s = &net.sockets[slot];
        if (s.fault != .none and s.fault_at <= at) return;
        s.fault = fault;
        s.fault_at = at;
    }

    /// Resets both ends of the connection (random RST injection).
    pub fn resetConnection(net: *Net, slot: u16, now_ns: u64, d: *decide.Decider, o: Options) void {
        net.setFault(slot, .reset, now_ns);
        if (net.peerOf(slot)) |p| net.resetFromPeer(p, now_ns +| net.drawLatency(d, o, now_ns, net.sockets[slot].node, net.sockets[p].node));
    }

    /// The client gives up while the SYN-ACK is on its way: the server's
    /// end is reset when the answer to it arrives.
    pub fn abandon(net: *Net, slot: u16, now_ns: u64, d: *decide.Decider, o: Options) void {
        if (net.peerOf(slot)) |p| net.resetFromPeer(p, now_ns +| net.drawLatency(d, o, now_ns, net.sockets[slot].node, net.sockets[p].node));
        net.release(slot);
    }

    pub fn shutdownSend(net: *Net, slot: u16, now_ns: u64, d: *decide.Decider, o: Options) void {
        const s = &net.sockets[slot];
        if (s.shut_send) return;
        s.shut_send = true;
        if (net.peerOf(slot) != null) net.commit(slot, 0, true, now_ns, d, o);
    }

    /// Closes `slot`. Returns true if other sockets changed state (waiters
    /// should be woken).
    pub fn close(net: *Net, slot: u16, now_ns: u64, d: *decide.Decider, o: Options) void {
        const s = &net.sockets[slot];
        switch (s.kind) {
            .free => return,
            .dgram, .bound => {},
            .listener => {
                // Un-accepted connections are reset.
                for (s.backlog[0..s.backlog_len]) |sv| {
                    if (net.peerOf(sv)) |c| net.resetFromPeer(c, now_ns +| net.drawLatency(d, o, now_ns, s.node, net.sockets[c].node));
                    net.release(sv);
                }
                s.backlog_len = 0;
            },
            .stream => if (net.peerOf(slot)) |p| {
                net.settle(slot, now_ns);
                const unread = s.rx_len > 0;
                if (unread or activeFault(s, now_ns) != null) {
                    // RST: the peer loses whatever is still in flight.
                    net.resetFromPeer(p, now_ns +| net.drawLatency(d, o, now_ns, s.node, net.sockets[p].node));
                } else if (!s.shut_send) {
                    net.commit(slot, 0, true, now_ns, d, o);
                }
            },
        }
        net.release(slot);
    }

    /// Crashes `node`: frees its sockets; each peer on another node is
    /// reset or black-holed. Returns the number of sockets freed.
    pub fn crashNode(net: *Net, node: NodeId, now_ns: u64, d: *decide.Decider, o: Options) u32 {
        var n: u32 = 0;
        for (net.live(), 0..) |*s, i| {
            if (s.kind == .free or s.node != node) continue;
            const slot: u16 = @intCast(i);
            if (s.kind == .stream) {
                if (net.peerOf(slot)) |p| {
                    if (net.sockets[p].node != node) {
                        if (d.chanceOf(.net, .blackhole, o.blackhole_ppm)) {
                            net.setFault(p, .timed_out, now_ns + o.blackhole_timeout_ns);
                        } else {
                            net.resetFromPeer(p, now_ns +| net.drawLatency(d, o, now_ns, node, net.sockets[p].node));
                        }
                    }
                }
            }
            n += 1;
        }
        for (net.live()) |*s| {
            if (s.kind != .free and s.node == node) s.kind = .free;
        }
        return n;
    }

    /// Sets whether packets flow from `a` to `b`. Cutting a link holds
    /// undelivered segments; healing it schedules them.
    pub fn setLink(net: *Net, a: NodeId, b: NodeId, up: bool, now_ns: u64, d: *decide.Decider, o: Options) void {
        net.setReach(&net.reach, a, b, up, now_ns, d, o);
    }

    /// The same for IPv6 packets alone: they flow when both do.
    pub fn setLink6(net: *Net, a: NodeId, b: NodeId, up: bool, now_ns: u64, d: *decide.Decider, o: Options) void {
        net.setReach(&net.reach6, a, b, up, now_ns, d, o);
    }

    fn setReach(net: *Net, reach: *[nodes_limit]Reach, a: NodeId, b: NodeId, bit_up: bool, now_ns: u64, d: *decide.Decider, o: Options) void {
        const bit = @as(Reach, 1) << @intCast(b);
        if ((reach[a] & bit != 0) == bit_up) return;
        const was: [2]bool = .{ net.reachable(a, b, false), net.reachable(a, b, true) };
        if (bit_up) reach[a] |= bit else reach[a] &= ~bit;
        const is: [2]bool = .{ net.reachable(a, b, false), net.reachable(a, b, true) };
        // What the cut holds is carried once, after it heals: the link's
        // queue is empty again.
        if (was[0] and !is[0]) if (net.linkOf(a, b)) |l| {
            l.busy_until = @min(l.busy_until, now_ns);
        };
        for (net.live(), 0..) |*s, i| {
            // `s` receives from a node-`a` socket. The sender may already be
            // closed: its last segments (often a FIN) must still be released.
            if (s.kind != .stream or s.node != b or s.peer_node != a) continue;
            const up = is[@intFromBool(s.wire6)];
            if (was[@intFromBool(s.wire6)] == up) continue;
            net.settle(@intCast(i), now_ns);
            var k: u16 = 0;
            while (k < s.seg_len) : (k += 1) {
                const seg = &s.segs[(s.seg_head + k) % s.segs.len];
                if (up) {
                    if (!seg.held) continue;
                    seg.held = false;
                    seg.deliver_at = @max(net.arrival(d, o, now_ns, a, b, seg.len), s.last_deliver_at);
                    s.last_deliver_at = seg.deliver_at;
                } else {
                    seg.held = true;
                    seg.deliver_at = std.math.maxInt(u64);
                }
            }
            if (!up) s.last_deliver_at = 0;
            // The sender's retransmissions succeed again, or start failing.
            const p = net.peerOf(@intCast(i)) orelse continue;
            if (up) {
                // A retransmit timeout that already fired closed the
                // connection for good (Linux: `tcp_write_err`).
                const rto = net.sockets[p].rto_at;
                if (rto != 0 and rto <= now_ns) net.setFault(p, .timed_out, rto);
                net.sockets[p].rto_at = 0;
            } else if (s.seg_len > 0 and net.sockets[p].rto_at == 0) {
                net.sockets[p].rto_at = now_ns + o.retransmit_timeout_ns;
            }
        }
        // IPv6's part of the link's queue is held: what is left of it is
        // no more than what is still on the way.
        if (was[0] and is[0] and was[1] and !is[1]) if (net.linkOf(a, b)) |l| {
            const speed = l.shape.bytes_per_s orelse o.bytes_per_s orelse return;
            l.busy_until = @min(l.busy_until, now_ns +| carries(net.onTheWay(a, b, now_ns), speed));
        };
    }

    /// Earliest network event strictly after `now_ns` (a segment or datagram
    /// becoming deliverable, a fault or retransmit timeout firing), if any.
    /// Tasks blocked on the network wake then and re-check.
    pub fn nextEventAfter(net: *const Net, now_ns: u64) ?u64 {
        var best: ?u64 = null;
        for (net.live()) |*s| {
            switch (s.kind) {
                .free, .listener, .bound => continue,
                .stream => {
                    var k: u16 = 0;
                    while (k < s.seg_len) : (k += 1) {
                        const seg = s.segs[(s.seg_head + k) % s.segs.len];
                        if (seg.held) break; // later segments wait behind it
                        if (seg.deliver_at > now_ns) {
                            best = minOpt(best, seg.deliver_at);
                            break;
                        }
                    }
                    if (s.fault != .none and s.fault_at > now_ns) best = minOpt(best, s.fault_at);
                    if (s.rto_at > now_ns) best = minOpt(best, s.rto_at);
                },
                .dgram => for (s.segs[0..s.seg_len]) |seg| {
                    if (seg.deliver_at > now_ns) best = minOpt(best, seg.deliver_at);
                },
            }
        }
        return best;
    }

    fn minOpt(a: ?u64, b: u64) u64 {
        return if (a) |x| @min(x, b) else b;
    }

    // ------------------------------------------------------------------
    // Datagrams (UDP-like)
    //
    // A datagram socket's receive buffer is linear: messages are stored
    // back to back in arrival order, `segs[0..seg_len]` describing them.
    // Each message has its own delivery time, so jitter reorders delivery;
    // `recvDatagram` takes the earliest deliverable message and compacts.

    pub fn bind(net: *Net, node: NodeId, port: u16, stack: Stack) error{ AddressInUse, SystemResources }!u16 {
        if (net.portInUse(node, port, true, stack)) return error.AddressInUse;
        return net.alloc(.dgram, node, port, stack) orelse error.SystemResources;
    }

    pub fn findDgram(net: *const Net, to: Destination) ?u16 {
        // A socket that gave its port up has 0.
        if (to.port == 0) return null;
        for (net.live(), 0..) |*s, i| {
            if (s.kind == .dgram and s.node == to.node and s.local_port == to.port and s.stack.hears(to)) return @intCast(i);
        }
        return null;
    }

    pub const SendOutcome = enum { queued, dropped_unreachable, dropped_no_socket, dropped_full, dropped_loss };

    /// Queues one datagram from socket `src` to `to`.
    /// `lose` and `duplicate` are the fault decisions for this datagram.
    /// `again`: the network's own copy of
    /// one already sent, which costs the link nothing.
    pub fn sendDatagram(net: *Net, src: u16, to: Destination, data: []const u8, lose: bool, duplicate: bool, now_ns: u64, d: *decide.Decider, o: Options, again: bool) SendOutcome {
        const dst_node = to.node;
        const ss = &net.sockets[src];
        if (!net.reachable(ss.node, dst_node, to.wire6)) return .dropped_unreachable;
        if (lose) return .dropped_loss;
        const dst = net.findDgram(to) orelse return .dropped_no_socket;
        const copies: u32 = if (duplicate) 2 else 1;
        var c: u32 = 0;
        while (c < copies) : (c += 1) {
            const ds = &net.sockets[dst];
            if (ds.seg_len == ds.segs.len or ds.rx.len - ds.rx_len < data.len) return if (c == 0) .dropped_full else .queued;
            @memcpy(ds.rx[ds.rx_len..][0..data.len], data);
            ds.rx_len += @intCast(data.len);
            // The network made the second copy: the link carried one.
            const at = net.arrival(d, o, now_ns, ss.node, dst_node, if (c == 0 and !again) data.len else 0);
            ds.segs[ds.seg_len] = .{
                .len = @intCast(data.len),
                .deliver_at = at,
                .held = false,
                .fin = false,
                .src_node = ss.node,
                .src_port = ss.local_port,
                .loopback = to.loopback,
                .from_loopback = ss.stack.fromLoopback(to),
                .wire6 = to.wire6,
            };
            ds.seg_len += 1;
        }
        return .queued;
    }

    pub const Datagram = struct { len: usize, truncated: bool, src_node: NodeId, src_port: u16, from_loopback: bool, wire6: bool };

    /// Takes the earliest deliverable datagram, copying up to `out.len`
    /// bytes. Null if none is deliverable yet.
    pub fn recvDatagram(net: *Net, slot: u16, out: []u8, now_ns: u64) ?Datagram {
        return net.datagram(slot, out, now_ns, true);
    }

    /// The same, leaving the datagram queued (`MSG_PEEK`).
    pub fn peekDatagram(net: *Net, slot: u16, out: []u8, now_ns: u64) ?Datagram {
        return net.datagram(slot, out, now_ns, false);
    }

    fn datagram(net: *Net, slot: u16, out: []u8, now_ns: u64, take: bool) ?Datagram {
        const s = &net.sockets[slot];
        assert(s.kind == .dgram);
        var pick: ?usize = null;
        for (s.segs[0..s.seg_len], 0..) |seg, i| {
            if (seg.deliver_at > now_ns) continue;
            if (pick == null or seg.deliver_at < s.segs[pick.?].deliver_at) pick = i;
        }
        const i = pick orelse return null;
        var offset: u32 = 0;
        for (s.segs[0..i]) |seg| offset += seg.len;
        const seg = s.segs[i];
        net.last_asked_info = seg.asked_info;
        net.last_loopback = seg.loopback;
        const n = @min(out.len, seg.len);
        @memcpy(out[0..n], s.rx[offset..][0..n]);
        if (!take) return .{ .len = n, .truncated = n < seg.len, .src_node = seg.src_node, .src_port = seg.src_port, .from_loopback = seg.from_loopback, .wire6 = seg.wire6 };
        std.mem.copyForwards(u8, s.rx[offset .. s.rx_len - seg.len], s.rx[offset + seg.len .. s.rx_len]);
        s.rx_len -= seg.len;
        std.mem.copyForwards(Segment, s.segs[i .. s.seg_len - 1], s.segs[i + 1 .. s.seg_len]);
        s.seg_len -= 1;
        return .{ .len = n, .truncated = n < seg.len, .src_node = seg.src_node, .src_port = seg.src_port, .from_loopback = seg.from_loopback, .wire6 = seg.wire6 };
    }

    /// Removes the `i`th queued datagram of `slot`, unread.
    pub fn dropDatagram(net: *Net, slot: u16, i: usize) void {
        const s = &net.sockets[slot];
        var offset: u32 = 0;
        for (s.segs[0..i]) |seg| offset += seg.len;
        const len = s.segs[i].len;
        std.mem.copyForwards(u8, s.rx[offset .. s.rx_len - len], s.rx[offset + len .. s.rx_len]);
        s.rx_len -= len;
        std.mem.copyForwards(Segment, s.segs[i .. s.seg_len - 1], s.segs[i + 1 .. s.seg_len]);
        s.seg_len -= 1;
    }

    /// Datagrams that have arrived at `slot` by `now_ns` and are not read.
    pub fn datagramsArrived(net: *const Net, slot: u16, now_ns: u64) u32 {
        var n: u32 = 0;
        for (net.sockets[slot].segs[0..net.sockets[slot].seg_len]) |seg| {
            if (seg.deliver_at <= now_ns) n += 1;
        }
        return n;
    }

    pub fn datagramCapacity(net: *const Net) usize {
        return net.limits.rx_buffer_bytes;
    }
};

// ----------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testNet(nodes: u8) !Net {
    return Net.init(testing.allocator, .{ .sockets_max = 8, .rx_buffer_bytes = 64, .segments_max = 8 }, nodes);
}

test "stream delivery honors latency and order" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(1);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 100 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;

    try testing.expectEqual(SendCheck{ .ready = 64 }, net.checkSend(c, 0));
    net.push(c, "hello");
    net.commit(c, 5, false, 0, &d, o);
    net.push(c, " world");
    net.commit(c, 6, false, 0, &d, o);

    var buf: [32]u8 = undefined;
    var vec = [_][]u8{&buf};
    const r0 = net.recv(sv, &vec, 32, 0);
    try testing.expect(r0 == .would_block);
    const when = r0.would_block.?;
    try testing.expect(when >= 10 and when <= 100);

    const r1 = net.recv(sv, &vec, 32, 1000);
    try testing.expectEqualStrings("hello world", buf[0..r1.data]);

    net.close(c, 1000, &d, o);
    try testing.expect(net.recv(sv, &vec, 32, 1000) == .would_block);
    try testing.expect(net.recv(sv, &vec, 32, 2000) == .eof);
    net.close(sv, 2000, &d, o);
    net.close(l, 2000, &d, o);
    try testing.expectEqual(@as(u32, 0), net.openCount());
}

test "partition holds segments until heal" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(2);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.setLink(0, 1, false, 0, &d, o);
    net.push(c, "x");
    net.commit(c, 1, false, 0, &d, o);
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .would_block = null }, net.recv(sv, &vec, 4, 1_000_000));
    net.setLink(0, 1, true, 1_000_000, &d, o);
    try testing.expectEqual(RecvResult{ .data = 1 }, net.recv(sv, &vec, 4, 1_000_010));
}

test "close with unread data resets the peer" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(3);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.push(c, "req");
    net.commit(c, 3, false, 0, &d, o);
    net.close(sv, 100, &d, o); // never read the request
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .fault = .reset }, net.recv(c, &vec, 4, 200));
    try testing.expectEqual(SendCheck.peer_gone, net.checkSend(c, 50));
}

test "a reset after the peer's FIN: reads end, writes break (Linux CLOSE_WAIT)" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(3);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.push(sv, "bye");
    net.commit(sv, 3, false, 0, &d, o);
    net.close(sv, 0, &d, o); // read everything there was: a FIN, no RST
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    // The client writes into the closed connection; the RST comes back.
    try testing.expectEqual(SendCheck.peer_gone, net.checkSend(c, 100));
    net.setFault(c, .reset, 120);
    try testing.expectEqual(SendCheck.broken_pipe, net.checkSend(c, 200));
    try testing.expectEqual(RecvResult{ .data = 3 }, net.recv(c, &vec, 4, 200));
    try testing.expect(net.recv(c, &vec, 4, 200) == .eof);
    // Our own FIN sent as well (LAST_ACK): a reset is a reset to a write.
    const c3 = try net.establish(0, 50002, l, false, false);
    const sv3 = net.popBacklog(l).?;
    net.close(sv3, 300, &d, o);
    net.shutdownSend(c3, 300, &d, o);
    net.setFault(c3, .reset, 320);
    try testing.expectEqual(SendCheck{ .fault = .reset }, net.checkSend(c3, 400));
    try testing.expect(net.recv(c3, &vec, 4, 400) == .eof);
    // Without the FIN first, a reset is a reset: once.
    const c2 = try net.establish(0, 50001, l, false, false);
    net.setFault(c2, .reset, 10);
    try testing.expectEqual(SendCheck{ .fault = .reset }, net.checkSend(c2, 20));
    try testing.expectEqual(RecvResult{ .fault = .reset }, net.recv(c2, &vec, 4, 20));
    net.faultReported(c2);
    try testing.expect(net.recv(c2, &vec, 4, 20) == .eof);
    try testing.expectEqual(SendCheck.broken_pipe, net.checkSend(c2, 20));
}

test "a reset: nothing that would arrive after it is read" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(3);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.push(sv, "abc");
    net.commit(sv, 3, false, 95, &d, o); // due at 105
    net.resetConnection(c, 100, &d, o);
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .fault = .reset }, net.recv(c, &vec, 4, 101));
    net.faultReported(c);
    try testing.expect(net.recv(c, &vec, 4, 1000) == .eof);
    try testing.expect(net.recv(c, &vec, 4, 1000) == .eof);
}

test "a retransmit timeout that fired stays when the link heals" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(3);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10, .retransmit_timeout_ns = 1000 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    _ = net.popBacklog(l).?;
    net.setLink(0, 1, false, 0, &d, o);
    net.push(c, "x");
    net.commit(c, 1, false, 100, &d, o);
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .fault = .timed_out }, net.recv(c, &vec, 4, 1100));
    net.faultReported(c);
    net.setLink(0, 1, true, 2000, &d, o);
    try testing.expect(net.recv(c, &vec, 4, 3000) == .eof);
    try testing.expectEqual(SendCheck.broken_pipe, net.checkSend(c, 3000));
}

test "a reset: the bytes that came before it are read first" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(3);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.push(c, "req");
    net.commit(c, 3, false, 0, &d, o);
    net.push(sv, "abc");
    net.commit(sv, 3, false, 50, &d, o);
    net.close(sv, 100, &d, o); // the request unread: a reset
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .data = 3 }, net.recv(c, &vec, 4, 1000));
    try testing.expectEqualStrings("abc", buf[0..3]);
    try testing.expectEqual(RecvResult{ .fault = .reset }, net.recv(c, &vec, 4, 1000));
}

test "a reset from the peer arrives after the FIN it sent first" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(1);
    // The FIN may take 2 ms; the reset is sent after 100 us.
    const o: Options = .{ .latency_min_ns = 50_000, .latency_max_ns = 2_000_000 };
    var seed: u64 = 0;
    while (seed < 64) : (seed += 1) {
        d = decide.Decider.init(seed);
        net.reset();
        const l = try net.listen(1, 80, 4, .{});
        const c = try net.establish(0, 50000, l, false, false);
        const sv = net.popBacklog(l).?;
        net.push(sv, "bye");
        net.commit(sv, 3, false, 0, &d, o);
        net.close(sv, 0, &d, o);
        try testing.expectEqual(SendCheck.peer_gone, net.checkSend(c, 0));
        net.resetFromPeer(c, 100_000);
        // Whenever the client looks, it never sees the reset before the
        // data and the FIN.
        var buf: [4]u8 = undefined;
        var vec = [_][]u8{&buf};
        var t: u64 = 0;
        while (t <= 3_000_000) : (t += 50_000) {
            const r = net.recv(c, &vec, 0, t);
            try testing.expect(r != .fault);
        }
        try testing.expectEqual(SendCheck.broken_pipe, net.checkSend(c, 3_000_000));
    }
}

test "datagrams: loss, duplication, reordering, separate port space" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(5);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 1000 };
    const tcp = try net.listen(1, 53, 1, .{});
    const a = try net.bind(0, 5000, .{});
    const b = try net.bind(1, 53, .{}); // same number as the TCP listener: allowed
    try testing.expectError(error.AddressInUse, net.bind(1, 53, .{}));

    try testing.expectEqual(Net.SendOutcome.dropped_loss, net.sendDatagram(a, .{ .node = 1, .port = 53 }, "lost", true, false, 0, &d, o, false));
    try testing.expectEqual(Net.SendOutcome.dropped_no_socket, net.sendDatagram(a, .{ .node = 1, .port = 54 }, "x", false, false, 0, &d, o, false));
    try testing.expectEqual(Net.SendOutcome.queued, net.sendDatagram(a, .{ .node = 1, .port = 53 }, "one", false, true, 0, &d, o, false));
    try testing.expectEqual(Net.SendOutcome.queued, net.sendDatagram(a, .{ .node = 1, .port = 53 }, "two", false, false, 0, &d, o, false));

    var buf: [8]u8 = undefined;
    try testing.expect(net.recvDatagram(b, &buf, 0) == null);
    var got: [3][]const u8 = undefined;
    var storage: [3][8]u8 = undefined;
    for (0..3) |i| {
        const m = net.recvDatagram(b, &storage[i], 10_000).?;
        try testing.expectEqual(@as(NodeId, 0), m.src_node);
        try testing.expectEqual(@as(u16, 5000), m.src_port);
        got[i] = storage[i][0..m.len];
    }
    try testing.expect(net.recvDatagram(b, &buf, 10_000) == null);
    var ones: u32 = 0;
    for (got) |g| {
        if (std.mem.eql(u8, g, "one")) ones += 1 else try testing.expectEqualStrings("two", g);
    }
    try testing.expectEqual(@as(u32, 2), ones);

    net.setLink(0, 1, false, 0, &d, o);
    try testing.expectEqual(Net.SendOutcome.dropped_unreachable, net.sendDatagram(a, .{ .node = 1, .port = 53 }, "cut", false, false, 0, &d, o, false));
    net.close(a, 0, &d, o);
    net.close(b, 0, &d, o);
    net.close(tcp, 0, &d, o);
}

test "a partition outlasting the retransmit timeout fails the sender" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(6);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10, .retransmit_timeout_ns = 1000 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    _ = net.popBacklog(l).?;
    net.setLink(0, 1, false, 0, &d, o);
    net.push(c, "x");
    net.commit(c, 1, false, 100, &d, o);
    try testing.expectEqual(@as(?u64, 1100), net.nextEventAfter(100));
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expect(net.recv(c, &vec, 4, 1099) == .would_block);
    try testing.expectEqual(RecvResult{ .fault = .timed_out }, net.recv(c, &vec, 4, 1100));
}

test "healing before the retransmit timeout keeps the connection" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(7);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10, .retransmit_timeout_ns = 1000 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.setLink(0, 1, false, 0, &d, o);
    net.push(c, "x");
    net.commit(c, 1, false, 0, &d, o);
    net.setLink(0, 1, true, 500, &d, o);
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expect(net.recv(c, &vec, 4, 5000) == .would_block);
    try testing.expectEqual(RecvResult{ .data = 1 }, net.recv(sv, &vec, 4, 5000));
}

test "handles are generation-checked" {
    var net = try testNet(1);
    defer net.deinit();
    var d = decide.Decider.init(4);
    const l = try net.listen(0, 80, 1, .{});
    const v = net.encode(l);
    try testing.expectEqual(l, try net.decode(v));
    net.close(l, 0, &d, .{});
    try testing.expectError(error.InvalidHandle, net.decode(v));
    const l2 = try net.listen(0, 81, 1, .{});
    try testing.expectEqual(l, l2);
    try testing.expectError(error.InvalidHandle, net.decode(v));
}

test "segments from a sender that closed during a partition are released on heal" {
    var net = try testNet(2);
    defer net.deinit();
    var d = decide.Decider.init(8);
    const o: Options = .{ .latency_min_ns = 10, .latency_max_ns = 10 };
    const l = try net.listen(1, 80, 4, .{});
    const c = try net.establish(0, 50000, l, false, false);
    const sv = net.popBacklog(l).?;
    net.setLink(0, 1, false, 0, &d, o);
    net.push(c, "req");
    net.commit(c, 3, false, 0, &d, o);
    net.close(c, 0, &d, o); // FIN, also held
    var buf: [4]u8 = undefined;
    var vec = [_][]u8{&buf};
    try testing.expectEqual(RecvResult{ .would_block = null }, net.recv(sv, &vec, 4, 100));
    net.setLink(0, 1, true, 100, &d, o);
    try testing.expectEqual(RecvResult{ .data = 3 }, net.recv(sv, &vec, 4, 1000));
    try testing.expect(net.recv(sv, &vec, 4, 1000) == .eof);
}
