//! Sockets in system-call mode (plan §9.2, `plan3.md` D9): the socket
//! calls of the code under test, answered from the simulated network.
//!
//! As with files (`sysemu.zig`), each call is translated into the
//! simulator's own `std.Io` network operation, so a connection made by
//! system call meets the same latency, partitions, resets and crashes as
//! one made through `env.io`, and leaves the same trace events.
//!
//! A socket descriptor is `fd_base` plus a slot: above every real
//! descriptor, and below the simulated files' (bit 30). The `std.Io`
//! interface creates a socket only with its address (`listen`,
//! `connect`, `bind`), so `socket` only takes a slot; the simulated
//! socket appears at the call that names the address. A node's crash
//! frees its slots (`dropNode`), as a process's death closes its
//! descriptors.
//!
//! `dup`, and `fcntl` with `F_DUPFD` or `F_DUPFD_CLOEXEC`, give a second
//! number for a slot (`aliases`): one socket, with one set of flags, that
//! is closed when its last number is. `dup2` and `dup3` are `sysemu.zig`'s, which numbers every descriptor (revision 156). As
//! for a pipe (`sysfd.zig`), a number leaves the epoll sets it is in
//! when it is closed, and a `poll` on it sees `POLLNVAL`, where Linux
//! keeps both while a duplicate lives. A run has `aliases_max`
//! duplicates over all its nodes.
//!
//! Emulated: `socket` (IPv4 or IPv6, stream or datagram), `bind`,
//! `listen`, `accept`, `accept4`, `connect`, `read`, `write`, `readv`,
//! `writev`, `recvfrom`, `sendto`, `recvmsg`, `sendmsg`, `shutdown`,
//! `close`, `getsockname`,
//! `getpeername`, `setsockopt` (`SO_RCVTIMEO` and `SO_SNDTIMEO`; any
//! other is accepted and changes nothing), `getsockopt` (those two,
//! `SO_ERROR` and `SO_TYPE`; any other reads as 0), and `fcntl` for the
//! descriptor flags.
//!
//! A timeout set with `SO_RCVTIMEO` or `SO_SNDTIMEO` expires in virtual
//! time, by the node's own clock under drift, as Linux's: a blocking read, `recvfrom`, `recvmsg` or `accept`
//! that waits that long fails with `EAGAIN`, and a blocking stream write
//! returns what it sent, or `EAGAIN` if nothing. A `writev` or `sendmsg`
//! on a stream waits up to the timeout for each of its buffers, where
//! Linux's waits once for all of them. A blocking `connect` that is not
//! answered gives up when `SO_SNDTIMEO` runs out with `EINPROGRESS`, as
//! Linux's does (revision 153), but its attempt ends there: `ETIMEDOUT`
//! is left for `SO_ERROR`, `poll` and the next call at once, where
//! Linux's goes on trying and may connect (and a second `connect` says
//! `EALREADY`), and `getsockname` shows port 0, where Linux's shows the
//! port it chose for the attempt. An `SO_SNDTIMEO` set below zero (none
//! at all) makes `connect` non-blocking, as on Linux. A call that
//! found its socket ready, and lost what made it so to another task
//! sharing the socket before it took it (a scheduling point lies
//! between), then waits with no limit; a non-blocking call does the same.
//! An accepted socket has its listener's timeouts, as on Linux. An IPv6 socket fails with `EAFNOSUPPORT`, which
//! code that tries IPv6 first takes as the cue to use IPv4.
//!
//! As Linux: a blocking stream `send`, `writev` or `sendmsg` sends everything; a
//! write after this end's `shutdown(SHUT_WR)`, or after a reset was
//! reported once, fails with `EPIPE` and raises `SIGPIPE` unless told
//! `MSG_NOSIGNAL`; `shutdown` of a listening socket wakes its
//! `accept`; a connected datagram socket receives only from its peer.
//!
//! Non-blocking sockets (`SOCK_NONBLOCK`, `accept4`'s flag, `O_NONBLOCK`
//! set by `fcntl`, `MSG_DONTWAIT`) fail a call that would wait with
//! `EAGAIN`. A non-blocking `connect` whose way is open completes before
//! it returns (in virtual time, as long as the handshake takes) and says
//! `EINPROGRESS`. One whose way is cut (revision 161) says `EINPROGRESS`
//! at once, and the attempt goes on in a task of its own on the node
//! (`connector`), which waits for the way to open, up to the model's
//! connect timeout, and then completes the socket or leaves its failure
//! for `SO_ERROR` and `poll`. Meanwhile, as Linux's `SYN_SENT`: `poll`
//! gives nothing, a non-blocking `connect`, `send` or `recv` is
//! `EALREADY` or `EAGAIN` (a blocking one waits, up to its `SO_SNDTIMEO`
//! or `SO_RCVTIMEO`), `bind` and `listen` are `EINVAL`, `shutdown` ends
//! the attempt, and `close` ends it before anything reaches the server.
//! Divergence: `getsockname` shows no port, where Linux shows the one it
//! chose for the attempt.
//! `poll` and `ppoll` are in `sysemu.zig`, with `pollMask` here. Many
//! details follow Linux as a differential test found them
//! (`src/tests/sysnet_diff_test.zig`).
//!
//! `sendmsg` and `recvmsg` (revision 120) are `sendto` and `recvfrom`
//! over several buffers, with the address in the message header (but a
//! stream's `recvmsg` names no sender: `msg_namelen` is 0). A
//! datagram goes out as one, whatever the number of buffers, and comes in
//! spread over them, with `MSG_TRUNC` in `msg_flags` when it did not
//! fit; `readv` and `writev` on a datagram socket do the same. A stream
//! `recvmsg` or `readv` fills the first buffer with room and no more,
//! a short read the caller must expect anyway. Ancillary data is
//! `IP_PKTINFO`'s only (revision 167, below): any other a `sendmsg`
//! carries is stray or refused as Linux refuses it, and a `recvmsg` is
//! told there was none (`msg_controllen` 0) unless it asked for that.
//!
//! `MSG_PEEK` (revision 144) to `recvfrom`, `recv` and `recvmsg`: a look
//! at what has arrived, left to be read. On a stream it gives the bytes
//! there now, and waits for some when there are none (an end or a fault
//! is the read's to say, and takes nothing); on a datagram socket, the
//! first datagram, with its sender, cut to the buffer. A connected
//! datagram socket passes over one from elsewhere, as a read does. The
//! security layer sees the bytes when they are read, not when looked at:
//! bytes a program acts on after a look and before the read are not yet
//! marked as come from the network, and its race detector has no order
//! from their sender until the read.
//!
//! `MSG_WAITALL` (revision 149) to a stream's `recv`, `recvfrom` and
//! `recvmsg`: the read waits until the buffer, or every buffer of a
//! `recvmsg`, is full, and is short only at the end of the stream, an
//! error, a signal or the socket's `SO_RCVTIMEO`, which runs once for the
//! whole call; what it read by then is what it returns, and the error is
//! the next call's. A datagram socket ignores it, as Linux's does; with
//! `MSG_PEEK` it is not emulated. `sendmmsg` and `recvmmsg` are
//! `sysemu.zig`'s, made of `sendmsg` and `recvmsg`.
//!
//! `MSG_MORE` on a stream (revision 155) sends at once. Linux holds a
//! short send back (`TCP_NAGLE_CORK`) until a send without the flag, or
//! until a full segment is queued: the reader reads the same bytes, but a
//! program that sends with `MSG_MORE` and then waits for an answer, never
//! sending without it, stalls on Linux and not here.
//!
//! `IP_PKTINFO` (revision 167) on a datagram socket: `recvmsg` adds a
//! `struct in_pktinfo` saying where each datagram was sent, the loopback
//! interface (1) and 127.0.0.1 for one sent to 127.x, the node's (2) and
//! its address for one sent to that, by this node too (the model
//! keeps no other destination: 127.0.0.5 is reported as 127.0.0.1), cut
//! to the room with `MSG_CTRUNC` as Linux's `put_cmsg` cuts it; `sendmsg`
//! takes one that names the source the model would use anyway (the
//! wildcard, or the address and interface toward the destination), passes
//! over other levels and refuses `SOL_SOCKET`'s other types (`EINVAL`), as
//! Linux's `ip_cmsg_send`. Another source address, and IP options and
//! `SOL_SOCKET`'s send options, are stray.
//!
//! `connect` to `AF_UNSPEC` disconnects a datagram socket, as Linux's
//! `__udp_disconnect`: the address and the port the kernel chose go, those
//! `bind` named stay. On a stream socket it is answered before anything
//! else was asked of the socket; later (of a connection, a listener or an
//! attempt) it is stray.
//!
//! `epoll` is in `sysfd.zig`. Not emulated (stray): `select` and
//! `pselect6` naming a descriptor (`sysemu.zig`); `MSG_OOB` (urgent data
//! is a byte outside the stream, which the network model does not carry);
//! `MSG_MORE` on a datagram socket (it joins sends into one datagram);
//! every other flag but
//! `MSG_DONTWAIT`, `MSG_NOSIGNAL`, `MSG_PEEK` and `MSG_WAITALL` (and
//! `MSG_CMSG_CLOEXEC` to `recvmsg`); a datagram sent from several buffers that is longer than
//! `gather_max` bytes; a datagram read into several buffers with more
//! than 64 KiB of room when `limits.rx_buffer_bytes` is above that;
//! families other than IPv4, IPv6, Unix-domain and netlink (netlink, and
//! IPv6 without `NetOptions.ipv6`, are refused with `EAFNOSUPPORT`: the
//! machine has neither; a
//! Unix-domain stream socket is `sysfd.zig`'s). A stream `bind` reserves its port, as
//! the kernel's does, and `listen` or `connect` after it use that port.

const std = @import("std");
const Io = std.Io;
const ionet = Io.net;
const linux = std.os.linux;
const Sim = @import("Sim.zig");
const net_mod = @import("../model/net.zig");
const sysfd = @import("sysfd.zig");
const syssignal = @import("syssignal.zig");
const sysemu = @import("sysemu.zig");

const E = linux.E;

/// The first socket descriptor.
pub const fd_base: i32 = 0x2000_0000;
pub const slots_max = 256;

const Kind = enum {
    free,
    /// From `socket`: no simulated socket yet.
    fresh,
    /// A stream socket `bind` gave an address and a reserved port
    /// (`Sim.bindStream`), not yet listening or connected.
    bound,
    listening,
    /// A connected stream.
    stream,
    /// A datagram socket with a simulated socket (bound).
    dgram,
};

const Mode = enum { stream, dgram };

/// Whether a socket's reads or writes end by themselves after a time.
pub fn hasTimeout(fd: i32, direction: sysfd.Direction) bool {
    const slot = slotOf(fd) orelse return false;
    return (if (direction == .recv) slot.recv_timeout else slot.send_timeout) != null;
}

const Slot = struct {
    kind: Kind = .free,
    mode: Mode = .stream,
    /// The node of the task that made it: its crash frees the slot.
    node: u16 = 0,
    /// `SOCK_NONBLOCK` or `O_NONBLOCK`: a call that would wait fails
    /// with `EAGAIN` instead (`MSG_DONTWAIT` does so for one call).
    nonblock: bool = false,
    /// A non-blocking `connect` failed and has not been asked again:
    /// Linux's next `connect` then fails with `ECONNABORTED` if
    /// `SO_ERROR` already took the error.
    connect_failed: bool = false,
    /// `shutdown` after that failed attempt: Linux's socket is then
    /// "disconnecting", and every later `connect` fails with `EINVAL`.
    disconnecting: bool = false,
    /// A non-blocking `connect` whose way was cut is going on in a task of
    /// its own (`connector`, revision 161): Linux's `SYN_SENT`.
    connecting: bool = false,
    /// `IP_PKTINFO` (revision 167): a datagram's `recvmsg` says where it
    /// was sent.
    pktinfo: bool = false,
    /// `AF_INET6`, with `NetOptions.ipv6`: its addresses are IPv6 ones, an
    /// IPv4 address as `::ffff:a.b.c.d`.
    v6: bool = false,
    /// `IPV6_V6ONLY`; Linux sets it for a socket bound to an IPv6 address
    /// other than `::`.
    v6_only: bool = false,
    /// `IPV6_RECVPKTINFO`, `pktinfo` for an IPv6 socket.
    pktinfo6: bool = false,
    /// Which attempt that is: a `shutdown` ends it, and its task, finding
    /// another number, leaves the socket alone.
    attempt: u32 = 0,
    /// Changes whenever the slot is taken: an operation that waited
    /// checks it to see whether its descriptor was closed meanwhile.
    gen: u32 = 0,
    /// The simulated socket, once there is one.
    handle: ionet.Socket.Handle = undefined,
    local: ionet.IpAddress = unspecified,
    /// A stream's peer; a datagram socket's default destination.
    peer: ?ionet.IpAddress = null,
    /// The peer (port 0) of an IPv6 datagram socket that was disconnected.
    /// Linux forgets it but for one thing: IPv6 datagrams are still taken
    /// only from that address (`sk_v6_daddr`).
    former: ?ionet.IpAddress = null,
    /// `shutdown(SHUT_WR)` was made: a write fails with `EPIPE`.
    shut_send: bool = false,
    /// Bound to port 0 (the kernel chose it): a stream's failed `connect`
    /// gives the port up, as Linux does, though `getsockname` still shows
    /// it; `stale_port` then marks it given up. A datagram socket's goes
    /// when it is disconnected.
    chose_port: bool = false,
    stale_port: bool = false,
    /// Once bound to a specific address (Linux's `SOCK_BINDADDR_LOCK`,
    /// never cleared): a failed `connect` keeps the source address it
    /// chose, where another socket goes back to the wildcard.
    addr_locked: bool = false,
    /// `shutdown(SHUT_RD)` of a connected datagram socket: a read with
    /// nothing queued returns 0 instead of waiting.
    shut_recv: bool = false,
    /// A reset was reported once: later writes fail with `EPIPE`.
    reset_reported: bool = false,
    /// A connected datagram socket's datagram to its peer found no socket
    /// there: the kernel's ICMP port unreachable, reported once by the
    /// next `recv`, `send` or `SO_ERROR`.
    pending: ?E = null,
    /// Datagrams that arrived before a datagram socket's `connect`: Linux
    /// keeps them whatever their source, and filters only later ones.
    unfiltered: u32 = 0,
    /// Its own number was closed, and a duplicate keeps the socket.
    primary_closed: bool = false,
    /// `SO_RCVTIMEO` and `SO_SNDTIMEO` (`sysfd.readTimeout`): a read or
    /// `accept`, or a write, that waits this long in virtual time fails
    /// with `EAGAIN` (a write returns what it sent, if any).
    recv_timeout: ?u64 = null,
    send_timeout: ?u64 = null,
};

const unspecified: ionet.IpAddress = .{ .ip4 = .unspecified(0) };
const unspecified6: ionet.IpAddress = .{ .ip6 = .unspecified(0) };

/// The wildcard address of either family, or IPv4's as an IPv6 socket has
/// it.
fn isAny(a: ionet.IpAddress) bool {
    return switch (a) {
        .ip4 => |x| std.mem.allEqual(u8, &x.bytes, 0),
        .ip6 => |x| std.mem.allEqual(u8, if (net_mod.Net.mapped(x.bytes) != null) x.bytes[12..] else &x.bytes, 0),
    };
}

/// Gives the socket's own address the host of `from`; its port stays.
fn setHost(slot: *Slot, from: ionet.IpAddress) void {
    const port = slot.local.getPort();
    slot.local = from;
    slot.local.setPort(port);
}

fn wildcard(slot: *const Slot) ionet.IpAddress {
    return if (slot.v6) unspecified6 else unspecified;
}

/// The sockets of the run on this thread.
threadlocal var slots: [slots_max]Slot = @splat(.{});
threadlocal var next_gen: u32 = 0;

/// The descriptors `dup` made, after the slots' own numbers: the slot
/// each is a second number for.
pub const aliases_max = 64;
threadlocal var aliases: [aliases_max]?u16 = @splat(null);

/// A run begins: no socket is open.
pub fn reset() void {
    slots = @splat(.{});
    aliases = @splat(null);
}

/// A node crashed (null: every node): its descriptors are gone. The
/// simulator has already removed its sockets.
pub fn dropNode(node: ?u16) void {
    for (&slots) |*slot| {
        if (slot.kind == .free) continue;
        if (node) |n| if (slot.node != n) continue;
        slot.* = .{};
    }
    for (&aliases) |*alias| {
        if (alias.*) |index| if (slots[index].kind == .free) {
            alias.* = null;
        };
    }
}

/// The sockets of `node` that have no simulated socket yet (from
/// `socket`, or taken by an `accept` that waits): descriptors the
/// simulated network does not count.
pub fn freshOn(node: u16) u32 {
    var n: u32 = 0;
    for (&slots) |*slot| {
        if (slot.kind == .fresh and slot.node == node) n += 1;
    }
    return n;
}

/// The numbers past the first that name one of `node`'s sockets
/// (`sysemu.extraNumbersOn`): `dup`, and one received in a message.
pub fn extraNumbersOn(node: u16) i64 {
    var n: i64 = 0;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind == .free or slot.node != node or !aliased(i)) continue;
        var numbers: u32 = @intFromBool(!slot.primary_closed and sysemu.hasNumber(node, @intCast(fdOf(i))));
        var in_flight = false;
        for (aliases, 0..) |alias, j| {
            if (alias == null or alias.? != i) continue;
            const fd: i32 = @intCast(fdOf(slots_max + j));
            numbers += @intFromBool(sysemu.hasNumber(node, fd));
            in_flight = in_flight or sysfd.inFlight(fd);
        }
        n += sysemu.extraOf(numbers, in_flight);
    }
    return n;
}

pub fn isSocketFd(fd: i32) bool {
    return fd >= fd_base and fd < fd_base + slots_max + aliases_max;
}

/// The slot a descriptor is a number for, if it is open.
fn indexOf(fd: i32) ?usize {
    if (!isSocketFd(fd)) return null;
    const n: usize = @intCast(fd - fd_base);
    if (n >= slots_max) return if (aliases[n - slots_max]) |index| index else null;
    return if (slots[n].kind == .free or slots[n].primary_closed) null else n;
}

fn aliased(index: usize) bool {
    for (aliases) |alias| if (alias != null and alias.? == index) return true;
    return false;
}

/// `dup`: another number for the slot.
fn duplicate(s: *Sim, index: usize) u64 {
    for (&aliases, 0..) |*alias, i| {
        if (alias.* != null) continue;
        alias.* = @intCast(index);
        return fdOf(slots_max + i);
    }
    s.limitHit(.sys_duplicates, s.currentNode());
    return fail(.MFILE);
}

fn fail(e: E) u64 {
    return @bitCast(-@as(i64, @backingInt(e)));
}

pub fn nonblocking(fd: i32) bool {
    return if (slotOf(fd)) |slot| slot.nonblock else false;
}

fn slotOf(fd: i32) ?*Slot {
    return &slots[indexOf(fd) orelse return null];
}

/// Takes a free slot for the current node.
fn take(s: *Sim, kind: Kind, mode: Mode) ?usize {
    // The test's limit of open files (`ResourceLimits.open_files`): a
    // socket is a descriptor from here, as Linux's is from `socket`.
    s.vfs.openFilesFree(1) catch return null;
    for (&slots, 0..) |*slot, i| {
        if (slot.kind != .free) continue;
        next_gen +%= 1;
        slot.* = .{ .kind = kind, .mode = mode, .node = s.currentNode(), .gen = next_gen };
        return i;
    }
    s.limitHit(.sys_sockets, s.currentNode());
    return null;
}

fn fdOf(index: usize) u64 {
    return @intCast(fd_base + @as(i32, @intCast(index)));
}

/// The errno for an error of a simulated network operation.
fn errnoOf(err: anyerror) E {
    return switch (err) {
        error.ConnectionRefused => .CONNREFUSED,
        error.ConnectionResetByPeer => .CONNRESET,
        error.ConnectionAborted => .CONNABORTED,
        error.AddressInUse => .ADDRINUSE,
        error.AddressUnavailable => .ADDRNOTAVAIL,
        error.AddressFamilyUnsupported => .AFNOSUPPORT,
        error.NetworkUnreachable => .NETUNREACH,
        error.HostUnreachable => .HOSTUNREACH,
        error.NetworkDown => .NETDOWN,
        error.Timeout, error.ConnectionTimedOut => .TIMEDOUT,
        error.SocketUnconnected, error.SocketNotConnected => .NOTCONN,
        error.SocketNotListening => .INVAL,
        error.BrokenPipe => .PIPE,
        error.MessageOversize => .MSGSIZE,
        error.WouldBlock => .AGAIN,
        error.AccessDenied => .ACCES,
        error.SystemResources => .NOBUFS,
        error.ProcessFdQuotaExceeded => .MFILE,
        error.SystemFdQuotaExceeded => .NFILE,
        error.Canceled => .INTR,
        error.SocketModeUnsupported, error.ProtocolUnsupportedByAddressFamily => .PROTONOSUPPORT,
        else => .IO,
    };
}

// --- addresses -------------------------------------------------------------------

const af_unix = 1;
const af_inet = 2;
const af_inet6 = 10;
const af_netlink = 16;
const sockaddr_in_len = 16;
const sockaddr_in6_len = 28;
/// Without the scope, which older programs leave out.
const sockaddr_in6_least = 24;

const AddressUse = enum { bind, connect, send };
const Address = union(enum) { ok: ionet.IpAddress, err: E };

/// The `sockaddr_in` or `sockaddr_in6` the caller gives for `slot`, with
/// the errors, and their order, of Linux's `inet6_bind`, `tcp_v6_connect`,
/// `__ip6_datagram_connect` and `udpv6_sendmsg`.
fn readAddressFor(slot: *const Slot, ptr: u64, len: u64, use: AddressUse) Address {
    var a = readName(slot, ptr, len, use);
    if (use == .bind or a != .ok) return a;
    // To 0.0.0.0 is to the socket's own address, or loopback
    // (`ip_route_output_key_hash_rcu`).
    const to = switch (a.ok) {
        .ip4 => |*x| &x.bytes,
        .ip6 => |*x| if (net_mod.Net.mapped(x.bytes) != null) x.bytes[12..] else return a,
    };
    if (std.mem.allEqual(u8, to, 0)) to.* = if (isAny(slot.local)) .{ 127, 0, 0, 1 } else switch (slot.local) {
        .ip4 => |x| x.bytes,
        .ip6 => |x| net_mod.Net.mapped(x.bytes) orelse .{ 127, 0, 0, 1 },
    };
    return a;
}

fn readName(slot: *const Slot, ptr: u64, len: u64, use: AddressUse) Address {
    if (!slot.v6) return switch (readAddress(ptr, len, use == .send)) {
        .ok => |a| .{ .ok = a },
        .err => |e| .{ .err = e },
    };
    if (ptr == 0) return .{ .err = .FAULT };
    if (len < 2) return .{ .err = .INVAL };
    const b: [*]const u8 = @ptrFromInt(ptr);
    const family = std.mem.readInt(u16, b[0..2], .little);
    // A datagram socket may name an IPv4 address as one.
    if (family == af_inet and slot.mode == .dgram and use != .bind) {
        if (slot.v6_only) return .{ .err = if (use == .send) .NETUNREACH else .AFNOSUPPORT };
        return switch (readAddress(ptr, len, false)) {
            .ok => |a| .{ .ok = .{ .ip6 = .fromIp4(a.ip4) } },
            .err => |e| .{ .err = e },
        };
    }
    if (use == .send and family != af_inet6) return .{ .err = .INVAL };
    if (len < sockaddr_in6_least) return .{ .err = .INVAL };
    if (family != af_inet6) return .{ .err = .AFNOSUPPORT };
    var a: ionet.Ip6Address = .{ .port = std.mem.readInt(u16, b[2..4], .big), .bytes = b[8..24].* };
    // To the wildcard is to loopback, of the family the socket is bound to.
    if (use != .bind and std.mem.allEqual(u8, &a.bytes, 0))
        a = if (net_mod.Net.mapped(slot.local.ip6.bytes) != null) .fromIp4(.loopback(a.port)) else .loopback(a.port);
    return .{ .ok = .{ .ip6 = a } };
}

/// A `sockaddr_in`, read from the caller. `loose`: `AF_UNSPEC` is taken
/// for `AF_INET` (`udp_sendmsg`).
fn readAddress(ptr: u64, len: u64, loose: bool) union(enum) { ok: ionet.IpAddress, err: E } {
    if (ptr == 0) return .{ .err = .FAULT };
    if (len < 2) return .{ .err = .INVAL };
    const b: [*]const u8 = @ptrFromInt(ptr);
    const family = std.mem.readInt(u16, b[0..2], .little);
    if (len < sockaddr_in_len) return .{ .err = .INVAL };
    if (family != af_inet and !(loose and family == 0)) return .{ .err = .AFNOSUPPORT };
    return .{ .ok = .{ .ip4 = .{
        .port = std.mem.readInt(u16, b[2..4], .big),
        .bytes = b[4..8].*,
    } } };
}

/// Writes `address` as a `sockaddr_in` or `sockaddr_in6` where the caller asked for it:
/// as much as fits in `*len_ptr`, which is set to the full length.
fn writeAddress(ptr: u64, len_ptr: u64, address: ionet.IpAddress) ?E {
    if (ptr == 0) return null;
    if (len_ptr == 0) return .FAULT;
    const len: *align(1) u32 = @ptrFromInt(len_ptr);
    var raw: [sockaddr_in6_len]u8 = @splat(0);
    std.mem.writeInt(u16, raw[0..2], if (address == .ip6) af_inet6 else af_inet, .little);
    std.mem.writeInt(u16, raw[2..4], address.getPort(), .big);
    switch (address) {
        .ip4 => |a| raw[4..8].* = a.bytes,
        .ip6 => |a| raw[8..24].* = a.bytes,
    }
    const full: u32 = if (address == .ip6) sockaddr_in6_len else sockaddr_in_len;
    const out: [*]u8 = @ptrFromInt(ptr);
    const n = @min(len.*, full);
    @memcpy(out[0..n], raw[0..n]);
    len.* = full;
    return null;
}

// --- the calls ------------------------------------------------------------------

const sock_stream = 1;
const sock_dgram = 2;
const sock_nonblock = 0o4000;
const sock_cloexec = 0o2000000;
const msg_nosignal = 0x4000;
const msg_dontwait = 0x40;
const msg_peek = 0x2;
pub const msg_waitall = 0x100;
pub const msg_more = 0x8000;
const o_nonblock = 0o4000;

/// Entry point from `sysemu.emulate`: the value for `rax`, or null for a
/// call that is not emulated (stray).
pub fn emulate(s: *Sim, number: u64, a: *const [6]u64) ?u64 {
    const fd: i32 = @bitCast(@as(u32, @truncate(a[0])));
    if (number == 41) return socket(s, @truncate(a[0]), @truncate(a[1]), @truncate(a[2]));
    const slot = slotOf(fd) orelse return if (isSocketFd(fd)) fail(.BADF) else null;
    // Whatever simulated socket this call makes is for a descriptor that
    // is counted already.
    s.fdHold(true);
    defer s.fdHold(false);
    return switch (number) {
        49 => bind(s, slot, a[1], a[2]),
        50 => listen(s, slot, a[1]),
        43 => accept(s, slot, a[1], a[2], 0),
        288 => accept(s, slot, a[1], a[2], @truncate(a[3])),
        42 => if (namesNone(a[1], a[2])) disconnect(s, slot) else connect(s, slot, a[1], a[2]),
        0 => receive(s, slot, a[1], a[2], 0, 0, 0, null),
        45 => receive(s, slot, a[1], a[2], @truncate(a[3]), a[4], a[5], null),
        46 => sendMessage(s, slot, a[1], @truncate(a[2])),
        47 => receiveMessage(s, slot, a[1], @truncate(a[2])),
        1 => send(s, slot, a[1], a[2], 0, 0, 0),
        44 => send(s, slot, a[1], a[2], @truncate(a[3]), a[4], a[5]),
        19 => readVectors(s, slot, a[1], a[2]),
        20 => writeVectors(s, slot, a[1], a[2]),
        48 => shutdown(s, slot, a[1]),
        3 => close(s, fd),
        51 => if (writeAddress(a[1], a[2], slot.local)) |e| fail(e) else 0, // getsockname
        // getpeername; Linux reports no peer while its port is 0 (a
        // datagram socket connected to port 0 sends there all the same).
        // A stream whose reset was reported is closed: no peer either.
        52 => if ((slot.kind == .stream or slot.kind == .dgram) and slot.peer != null and slot.peer.?.getPort() != 0 and !resetOf(s, slot))
            (if (writeAddress(a[1], a[2], slot.peer.?)) |e| fail(e) else 0)
        else
            fail(.NOTCONN),
        54 => setsockopt(s, slot, a[1], a[2], a[3], a[4]),
        55 => getsockopt(s, slot, a[1], a[2], a[3], a[4]),
        32 => duplicate(s, indexOf(fd).?),
        72 => switch (@as(u32, @truncate(a[1]))) {
            0, 1030 => duplicate(s, indexOf(fd).?), // F_DUPFD, F_DUPFD_CLOEXEC
            else => |cmd| fcntl(slot, cmd, a[2]),
        },
        // ioctl: FIONBIO, as `fcntl`'s O_NONBLOCK (Rust's `set_nonblocking`).
        16 => if (@as(u32, @truncate(a[1])) != 0x5421) null else if (a[2] == 0) fail(.FAULT) else blk: {
            slot.nonblock = @as(*align(1) const i32, @ptrFromInt(a[2])).* != 0;
            break :blk 0;
        },
        else => null,
    };
}

fn socket(s: *Sim, domain: u32, type_and_flags: u32, protocol: u32) ?u64 {
    // The simulated machine has IPv4 and Unix-domain sockets, and IPv6 if
    // the test asks for it. A C library asks for the other two in passing, when it looks a host name up
    // (IPv6, the interfaces over netlink), and goes on without them when
    // told they are not there.
    const v6 = domain == af_inet6 and s.config.net.ipv6;
    if ((domain == af_inet6 and !v6) or domain == af_netlink) return fail(.AFNOSUPPORT);
    // A Unix-domain stream socket is `sysfd.zig`'s; one looking for a
    // name-service cache finds no file at its path, and goes on.
    if (domain == af_unix) return sysfd.unixSocket(s, type_and_flags, protocol);
    if (domain != af_inet and !v6) return null;
    const mode: Mode = switch (type_and_flags & ~@as(u32, sock_nonblock | sock_cloexec)) {
        sock_stream => if (protocol == 0 or protocol == 6) .stream else return fail(.PROTONOSUPPORT),
        sock_dgram => if (protocol == 0 or protocol == 17) .dgram else return fail(.PROTONOSUPPORT),
        else => return null,
    };
    const i = take(s, .fresh, mode) orelse return fail(.MFILE);
    slots[i].nonblock = type_and_flags & sock_nonblock != 0;
    slots[i].v6 = v6;
    if (v6) slots[i].local = unspecified6;
    return fdOf(i);
}

fn bind(s: *Sim, slot: *Slot, addr_ptr: u64, len: u64) u64 {
    const address = switch (readAddressFor(slot, addr_ptr, len, .bind)) {
        .ok => |x| x,
        .err => |e| return fail(e),
    };
    if (slot.connecting) return fail(.INVAL); // bound by its attempt
    // A datagram socket that was disconnected may have no port.
    const portless = slot.kind == .dgram and slot.local.getPort() == 0;
    if (slot.kind != .fresh and !portless) return fail(.INVAL);
    const as4 = address == .ip6 and net_mod.Net.mapped(address.ip6.bytes) != null;
    if (as4 and slot.v6_only) return fail(.INVAL);
    const v6_only = slot.v6_only or (address == .ip6 and !as4 and !isAny(address));
    switch (slot.mode) {
        .stream => {
            const sock = s.bindStream(address, v6_only) catch |err| return fail(errnoOf(err));
            slot.handle = sock.handle;
            slot.local = sock.address;
            slot.kind = .bound;
            slot.chose_port = address.getPort() == 0;
            slot.stale_port = false;
            if (locksAddress(address)) slot.addr_locked = true;
        },
        .dgram => {
            const io = s.io();
            // Linux: one connected over IPv6 that was not IPv6-only keeps
            // its port from IPv4's wildcard, though from no other address
            // (its IPv4 address is a placeholder no bind names).
            if (address.getPort() != 0 and address == .ip4 and isAny(address)) for (&slots) |*other| {
                if (other.kind == .dgram and other.node == slot.node and other.v6 and !other.v6_only and
                    other.local.getPort() == address.getPort() and !s.datagramTakes(other.handle, false)) return fail(.ADDRINUSE);
            };
            if (portless) {
                slot.local = s.rebindDatagram(slot.handle, address, v6_only) catch |err| return fail(errnoOf(err));
            } else {
                const sock = io.vtable.netBindIp(io.userdata, &address, .{ .mode = .dgram, .ip6_only = v6_only }) catch |err| return fail(errnoOf(err));
                slot.handle = sock.handle;
                slot.local = sock.address;
                slot.kind = .dgram;
            }
            slot.chose_port = address.getPort() == 0;
            slot.addr_locked = locksAddress(address);
        },
    }
    slot.v6_only = v6_only;
    return 0;
}

fn listen(s: *Sim, slot: *Slot, backlog: u64) u64 {
    if (slot.mode != .stream) return fail(.OPNOTSUPP);
    // Still "connecting" after a failed non-blocking attempt (Linux), or
    // an attempt going on.
    if (slot.connect_failed or slot.connecting) return fail(.INVAL);
    switch (slot.kind) {
        .listening => return 0,
        .fresh, .bound => {},
        else => return fail(.INVAL),
    }
    const queue: u31 = @intCast(std.math.clamp(@as(i64, @bitCast(backlog)), 1, std.math.maxInt(u31)));
    if (slot.kind == .bound) {
        // On the port `bind` reserved.
        s.listenBound(slot.handle, queue) catch |err| return fail(errnoOf(err));
        slot.kind = .listening;
        return 0;
    }
    var here = slot.local;
    if (slot.stale_port) here.setPort(0);
    const sock = s.listenStream(&here, .{
        .kernel_backlog = queue,
        .reuse_address = true,
        .mode = .stream,
        .protocol = .tcp,
    }, slot.v6_only) catch |err| return fail(errnoOf(err));
    slot.handle = sock.handle;
    slot.local = sock.address;
    slot.kind = .listening;
    // Listening unbound, the kernel chose the port.
    slot.chose_port = true;
    return 0;
}

fn accept(s: *Sim, slot: *Slot, addr_ptr: u64, len_ptr: u64, flags: u32) ?u64 {
    if (slot.mode == .dgram) return fail(.OPNOTSUPP);
    if (slot.kind != .listening) return fail(.INVAL);
    // Linux takes the new descriptor's number before it looks for a
    // connection: at the limit of open files `EMFILE` comes at once.
    s.vfs.openFilesFree(1) catch return fail(.MFILE);
    if ((slot.nonblock or s.neverWaits()) and !s.listenerReady(slot.handle)) return fail(.AGAIN);
    if (sysfd.deadlineOf(s, slot.recv_timeout)) |d| if (waitReady(s, slot, d, listenerReady)) |e| return fail(e);
    // Taken before the wait for a connection (after one for
    // `SO_RCVTIMEO`): another task's `socket` must not take it.
    const fresh = take(s, .fresh, .stream) orelse return fail(.MFILE);
    const fresh_gen = slots[fresh].gen;
    const local = slot.local;
    const io = s.io();
    const result = io.vtable.netAccept(io.userdata, slot.handle, {});
    // A crash of this node while it waited freed the slot.
    if (slots[fresh].gen != fresh_gen) {
        if (result) |sock| io.vtable.netClose(io.userdata, &.{sock}) else |_| {}
        return fail(.BADF);
    }
    const sock = result catch |err| {
        slots[fresh] = .{};
        return fail(errnoOf(err));
    };
    // The simulator's `accept` gives the peer's address; the local one is
    // the listener's, made concrete if it was the wildcard.
    slots[fresh].v6 = slot.v6;
    slots[fresh].v6_only = slot.v6_only;
    slots[fresh].local = local;
    if (isAny(local)) if (s.streamLocal(sock.handle)) |here| setHost(&slots[fresh], here);
    if (writeAddress(addr_ptr, len_ptr, sock.address)) |e| {
        // No descriptor to give back: the connection is closed, not leaked.
        io.vtable.netClose(io.userdata, &.{sock});
        slots[fresh] = .{};
        return fail(e);
    }
    slots[fresh].kind = .stream;
    slots[fresh].nonblock = flags & sock_nonblock != 0;
    slots[fresh].handle = sock.handle;
    slots[fresh].peer = sock.address;
    // Linux's accepted socket is a copy of the listener: its timeouts too.
    slots[fresh].recv_timeout = slot.recv_timeout;
    slots[fresh].send_timeout = slot.send_timeout;
    return fdOf(fresh);
}

fn connect(s: *Sim, slot: *Slot, addr_ptr: u64, len: u64) u64 {
    if (addr_ptr == 0) return fail(.FAULT);
    if (len < 2) return fail(.INVAL);
    // What is wrong with the address is found after what is wrong with the
    // socket (`inet_stream_connect`).
    const io = s.io();
    switch (slot.mode) {
        .stream => {
            switch (slot.kind) {
                .fresh, .bound => {},
                // Linux: a listening socket is not "closed", so connected.
                .stream, .listening => return fail(.ISCONN),
                else => return fail(.INVAL),
            }
            // An attempt going on: `EALREADY`, or a blocking call waits
            // for its end, as Linux's `inet_stream_connect`.
            if (slot.connecting) {
                if (slot.nonblock or s.neverWaits() or slot.send_timeout == 0) return fail(.ALREADY);
                // `SO_SNDTIMEO` out: still `EALREADY`.
                if (waitConnecting(s, slot, sysfd.deadlineOf(s, slot.send_timeout))) |e| return fail(if (e == .AGAIN) .ALREADY else e);
                if (slot.kind == .stream) return 0;
            }
            // A non-blocking attempt that failed: its error, or, taken
            // by `SO_ERROR` already, `ECONNABORTED` (Linux).
            if (slot.disconnecting) return fail(.INVAL);
            if (slot.connect_failed) {
                // This call disconnects it (`tcp_disconnect`).
                slot.connect_failed = false;
                slot.shut_send = false;
                slot.shut_recv = false;
                if (!slot.addr_locked) setHost(slot, wildcard(slot));
                const e = slot.pending orelse .CONNABORTED;
                slot.pending = null;
                return fail(e);
            }
            const address = switch (readAddressFor(slot, addr_ptr, len, .connect)) {
                .ok => |x| x,
                .err => |e| return fail(e),
            };
            if (refusedWay(s, slot, address)) |e| return fail(e);
            const gen = slot.gen;
            // An `SO_SNDTIMEO` of none at all (set with seconds below zero)
            // is a non-blocking attempt, as Linux's `sock_sndtimeo` makes it.
            const nonblock = slot.nonblock or s.neverWaits() or slot.send_timeout == 0;
            // `SO_SNDTIMEO` bounds a blocking attempt, where it would end
            // before the model's own connect timeout; a longer one leaves
            // that in charge.
            const sndtimeo_at: ?u64 = blk: {
                if (nonblock) break :blk null;
                const t = slot.send_timeout orelse break :blk null;
                const at = sysfd.after(s, t);
                break :blk if (at >= s.now_ns +| s.config.net.connect_timeout_ns) null else at;
            };
            const timeout: Io.Timeout = if (sndtimeo_at == null) .none else .{ .duration = .{ .raw = .{ .nanoseconds = slot.send_timeout.? }, .clock = .awake } };
            // Non-blocking, with the way cut: Linux's `EINPROGRESS` at once,
            // the attempt going on in a task of its own on this node (its
            // retransmits), which completes the socket or leaves its error
            // for `SO_ERROR`, `poll` and the next call. An event loop on
            // this thread goes on meanwhile. (With the way open the
            // attempt completes in the call, as before.)
            // So has one over a link slower than the options have it: the
            // call would take that long.
            if (nonblock and (!wayOpen(s, address) or slowWay(s, address))) {
                if (inBackground(s, slot, address, s.now_ns, false, null)) return fail(.INPROGRESS);
            }
            // Non-blocking with the way open: the attempt is given no time
            // to wait for a way cut meanwhile (the call yields as it
            // begins); one that finds it cut goes to the background too.
            const attempt_timeout: Io.Timeout = if (nonblock) .{ .duration = .{ .raw = .{ .nanoseconds = 0 }, .clock = .awake } } else timeout;
            const started = s.now_ns;
            // A bound socket connects from the port it reserved.
            const result = if (slot.kind == .bound)
                s.connectFrom(slot.handle, address, attempt_timeout, nonblock)
            else if (nonblock)
                s.connectNow(&address, .{ .mode = .stream, .timeout = attempt_timeout })
            else
                io.vtable.netConnectIp(io.userdata, &address, .{ .mode = .stream, .timeout = attempt_timeout });
            if (nonblock and slot.gen == gen and s.now_ns == started) if (result) |_| {} else |err| {
                if (err == error.Timeout and !wayOpen(s, address) and inBackground(s, slot, address, s.now_ns, false, null)) return fail(.INPROGRESS);
            };
            // Closed (by another task, or a crash) while it connected: the
            // connection belongs to no descriptor.
            if (slot.gen != gen) {
                if (result) |sock| io.vtable.netClose(io.userdata, &.{sock}) else |_| {}
                return fail(.BADF);
            }
            // A signal ends the call, not the attempt: made again, the
            // call waits for its end.
            if (result) |_| {} else |err| if (err == error.Canceled and s.lastCancelWasSignal() and !nonblock) {
                s.fdSettled();
                const made = s.takeHalfMade();
                if (inBackground(s, slot, address, started, true, made)) return fail(.INTR);
                if (made) |m| io.vtable.netClose(io.userdata, &.{m.socket});
            }
            return settle(s, slot, address, result, nonblock, sndtimeo_at);
        },
        .dgram => {
            if (ensureBound(s, slot)) |e| return fail(e);
            const address = switch (readAddressFor(slot, addr_ptr, len, .connect)) {
                .ok => |x| x,
                .err => |e| return fail(e),
            };
            if (refusedWay(s, slot, address)) |e| return fail(e);
            // Kept: what arrived and the old filter (if any) let through;
            // what it refused is gone, as on Linux, where it never queued.
            if (slot.unfiltered == 0) dropOthers(s, slot);
            slot.unfiltered = readable(s, slot);
            slot.peer = address;
            slot.former = null;
            // Connected, the socket's address is the route's source, and it
            // no longer holds its port in the other family.
            if (isAny(slot.local)) {
                setHost(slot, sourceFor(s, slot.v6, address));
                s.narrowDatagram(slot.handle, slot.v6 and net_mod.Net.mapped(address.ip6.bytes) == null, net_mod.Net.isLoopback(slot.local));
            }
        },
    }
    return 0;
}

/// Whether an address given to `connect` or a send is `AF_UNSPEC`'s.
fn namesNone(ptr: u64, len: u64) bool {
    return ptr != 0 and len >= 2 and std.mem.readInt(u16, @as([*]const u8, @ptrFromInt(ptr))[0..2], .little) == 0;
}

/// Whether a datagram socket's filter, if it has one, lets a datagram from
/// `from` through.
fn takesFrom(slot: *const Slot, from: ionet.IpAddress) bool {
    if (slot.peer) |p| return icmpMatches(p, from);
    const p = slot.former orelse return true;
    return net_mod.Net.mapped(from.ip6.bytes) != null or icmpMatches(p, from);
}

/// Drops what has arrived and the filter does not let through, as Linux
/// does on arrival.
fn dropOthers(s: *Sim, slot: *const Slot) void {
    if (slot.peer orelse slot.former) |p| s.dropDatagramsNotFrom(slot.handle, p, slot.peer == null);
}

/// Whether `bind` to it fixes a socket's address (`SOCK_BINDADDR_LOCK`):
/// `::ffff:0.0.0.0` does too.
fn locksAddress(a: ionet.IpAddress) bool {
    return !isAny(a) or (a == .ip6 and net_mod.Net.mapped(a.ip6.bytes) != null);
}

/// `connect` to `AF_UNSPEC`.
fn disconnect(s: *Sim, slot: *Slot) ?u64 {
    if (slot.mode == .stream) {
        if ((slot.kind != .fresh and slot.kind != .bound) or slot.connecting or slot.connect_failed or slot.disconnecting) return null;
        slot.shut_send = false;
        slot.shut_recv = false;
        return 0;
    }
    if (slot.kind != .dgram) return 0;
    if (slot.unfiltered == 0) dropOthers(s, slot);
    slot.unfiltered = readable(s, slot);
    if (slot.peer) |old| if (slot.v6) {
        slot.former = old;
        slot.former.?.setPort(0);
    };
    slot.peer = null;
    if (slot.local.getPort() == 0) return 0;
    if (!slot.addr_locked) setHost(slot, wildcard(slot));
    if (slot.chose_port) slot.local.setPort(0);
    s.loosenDatagram(slot.handle, slot.local, slot.v6_only and net_mod.Net.mapped(slot.local.ip6.bytes) == null);
    return 0;
}

/// Why a socket has no way to `address`, whatever the network does: an
/// IPv6-only socket and an IPv4 address, a socket bound to an IPv4 address
/// and an IPv6 one, or no such machine.
fn refusedWay(s: *Sim, slot: *const Slot, address: ionet.IpAddress) ?E {
    // The route is looked for first, then compared with the source.
    const here = s.currentNode();
    const to = s.net.destination(here, address) orelse return .NETUNREACH;
    // Nothing leaves the machine from a loopback address
    // (`__mkroute_output`; for IPv6, whose packets the other machine
    // drops, taken to be the same).
    if (to.node != here and net_mod.Net.isLoopback(sourceOf(s, slot, address))) return .INVAL;
    if (slot.v6) {
        const to4 = net_mod.Net.mapped(address.ip6.bytes) != null;
        if (to4 and slot.v6_only) return .NETUNREACH;
        if (!to4 and net_mod.Net.mapped(slot.local.ip6.bytes) != null) return .AFNOSUPPORT;
    }
    return null;
}

/// Whether a stream's SYN and SYN-ACK can pass now, both ways.
fn wayOpen(s: *Sim, address: ionet.IpAddress) bool {
    const src = s.currentNode();
    const to = s.net.destination(src, address) orelse return true;
    return s.net.reachable(src, to.node, to.wire6) and s.net.reachable(to.node, src, to.wire6);
}

/// Whether a link of the way is slower than the options have every link.
fn slowWay(s: *Sim, address: ionet.IpAddress) bool {
    const src = s.currentNode();
    const to = s.net.destination(src, address) orelse return false;
    return s.net.slower(s.config.net, src, to.node) or s.net.slower(s.config.net, to.node, src);
}

/// A non-blocking `connect` going on in a task of its own.
const Connector = struct { index: u16, gen: u32, attempt: u32, address: ionet.IpAddress, deadline: u64, again: bool = false, made: ?Sim.HalfMade = null };

threadlocal var attempts: u32 = 0;

/// Starts the attempt in a task of its own on this node: false if no task
/// can be had (the call then makes it, as before).
/// `call`: the attempt is one a call has begun and a signal ended, perhaps
/// with the connection half made.
fn inBackground(s: *Sim, slot: *Slot, address: ionet.IpAddress, begun: u64, call: bool, made: ?Sim.HalfMade) bool {
    attempts +%= 1;
    const ctx: Connector = .{
        .index = @intCast((@intFromPtr(slot) - @intFromPtr(&slots)) / @sizeOf(Slot)),
        .gen = slot.gen,
        .attempt = attempts,
        .address = address,
        .deadline = begun +| s.config.net.connect_timeout_ns,
        .again = call,
        .made = made,
    };
    slot.connecting = true;
    slot.attempt = attempts;
    const id = s.spawnDaemon(s.currentNode(), connector, std.mem.asBytes(&ctx), .of(Connector)) catch {
        slot.connecting = false;
        return false;
    };
    // The kernel's, and no thread a signal could be for.
    syssignal.allMasked(id);
    return true;
}

/// Its socket, as it was when the attempt began: not closed, not shut
/// down meanwhile.
fn ownSlot(c: *const Connector) ?*Slot {
    const slot = &slots[c.index];
    if (slot.gen != c.gen or !slot.connecting or slot.attempt != c.attempt) return null;
    return slot;
}

/// The task of a non-blocking `connect` whose way was cut. It waits for
/// the way to open (Linux's retransmitted SYNs), looking at its socket at
/// each wake: one closed or shut down meanwhile ends the attempt, and
/// nothing reaches the server. The way open, it makes the attempt as the
/// call would have, and completes the socket or leaves its failure as the
/// call would have (`settle`); a failure of any kind is left for
/// `SO_ERROR` and `poll`. Past the model's connect timeout, the attempt
/// times out (`ETIMEDOUT`).
fn connector(context: *const anyopaque) void {
    const c: *const Connector = @ptrCast(@alignCast(context));
    const s = Sim.activeOrNull() orelse return;
    s.fdHold(true);
    defer s.fdHold(false);
    if (c.made) |made| {
        const by = @min(made.at, c.deadline);
        while (s.now_ns < by and ownSlot(c) != null) s.waitNetwork(by) catch break;
        const in_time = made.at <= c.deadline;
        if (in_time) s.madeWhole(made.socket.handle);
        return complete(s, c, if (in_time) made.socket else blk: {
            s.io().vtable.netClose(s.io().userdata, &.{made.socket});
            break :blk error.Timeout;
        });
    }
    // The rules have seen the call.
    if (c.again) s.rulesQuiet().* += 1;
    while (true) {
        _ = ownSlot(c) orelse return;
        if (wayOpen(s, c.address)) break;
        if (s.now_ns >= c.deadline) {
            finish(s, c, error.Timeout);
            return;
        }
        s.waitNetwork(c.deadline) catch return;
    }
    const slot = ownSlot(c).?;
    const io = s.io();
    const result = if (slot.kind == .bound)
        s.connectFrom(slot.handle, c.address, timeLeft(s, c), false)
    else
        io.vtable.netConnectIp(io.userdata, &c.address, .{ .mode = .stream, .timeout = timeLeft(s, c) });
    complete(s, c, result);
}

/// The attempt is over.
fn complete(s: *Sim, c: *const Connector, result: ionet.IpAddress.ConnectError!ionet.Socket) void {
    const io = s.io();
    if (ownSlot(c) == null) {
        if (result) |sock| {
            io.vtable.netClose(io.userdata, &.{sock});
            // Shut down meanwhile, a bound socket whose port went to the
            // connection: unbound now.
            const left = &slots[c.index];
            if (left.gen == c.gen and left.kind == .bound) {
                left.kind = .fresh;
                left.stale_port = true;
            }
        } else |_| {}
        return;
    }
    finish(s, c, result);
}

/// What is left of the attempt's time.
fn timeLeft(s: *Sim, c: *const Connector) Io.Timeout {
    return .{ .duration = .{ .raw = .fromNanoseconds(c.deadline -| s.now_ns), .clock = .awake } };
}

fn finish(s: *Sim, c: *const Connector, result: ionet.IpAddress.ConnectError!ionet.Socket) void {
    const slot = ownSlot(c) orelse return;
    slot.connecting = false;
    const rc = settle(s, slot, c.address, result, true, null);
    // An error `settle` gives back rather than keeps (one the plan
    // injects, say): kept, as Linux keeps it in `sk_err`.
    if (@as(i64, @bitCast(rc)) < 0 and rc != fail(.INPROGRESS)) {
        slot.pending = @fromBackingInt(@intCast(-@as(i64, @bitCast(rc))));
        slot.connect_failed = true;
    }
    sysfd.networkChanged();
    s.wakeNetwork();
}

/// A blocking call on a socket whose attempt is going on waits for its
/// end, or until `deadline` (its `SO_SNDTIMEO` or `SO_RCVTIMEO`): null,
/// `EAGAIN` at the deadline, `EBADF` if it was closed meanwhile, `EINTR`.
fn waitConnecting(s: *Sim, slot: *Slot, deadline: ?u64) ?E {
    const gen = slot.gen;
    while (slot.connecting) {
        if (deadline) |d| if (s.now_ns >= d) return .AGAIN;
        s.waitNetwork(deadline) catch return .INTR;
        if (slot.gen != gen) return .BADF;
    }
    return null;
}

/// The end of a stream `connect`: the socket completed with the
/// connection, or the attempt's failure recorded as Linux leaves it.
fn settle(s: *Sim, slot: *Slot, address: ionet.IpAddress, result: ionet.IpAddress.ConnectError!ionet.Socket, nonblock: bool, sndtimeo_at: ?u64) u64 {
    const io = s.io();
    s.fdSettled();
    const sock = result catch |err| {
        const after_port = err == error.ConnectionRefused or err == error.Timeout or err == error.ConnectionTimedOut;
        // Out of `SO_SNDTIMEO`: Linux returns `EINPROGRESS` and goes
        // on trying in the background. Here the attempt ends there,
        // as a non-blocking one that failed: `ETIMEDOUT` is left
        // for `SO_ERROR`, `poll` and the next call at once, as if
        // every SYN had gone unanswered (where Linux would connect
        // if the way opened before its own timeout).
        // (A fault the plan injects as a timeout is not this one:
        // no time has passed.)
        const timed_out = err == error.Timeout and if (sndtimeo_at) |at| s.now_ns >= at else false;
        // A blocking attempt that fails disconnects the socket
        // (`tcp_disconnect`), which clears a recorded `shutdown`.
        if (!nonblock and !timed_out) {
            slot.shut_send = false;
            slot.shut_recv = false;
        }
        if (after_port) setHost(slot, if (slot.addr_locked) sourceOf(s, slot, address) else wildcard(slot));
        if (slot.kind == .fresh and after_port) {
            // Linux chose a port for the attempt, and gives it up;
            // `getsockname` still shows it, with any address
            // `bind` named. The model chooses one only once the
            // way is open: an attempt that timed out before then
            // had none, and shows port 0.
            slot.local.setPort(if (err == error.Timeout) 0 else s.last_connect_port);
            slot.stale_port = true;
        }
        if (slot.kind == .bound and slot.chose_port) {
            // Linux gives up a port it chose when the connection
            // fails; the socket may be bound again.
            io.vtable.netClose(io.userdata, &.{.{ .handle = slot.handle, .address = slot.local }});
            slot.kind = .fresh;
            slot.stale_port = true;
        }
        // Non-blocking, the attempt completed before the call
        // returns (POSIX allows it), but the call still says it is
        // in progress, as Linux does on loopback: the error is left
        // for `SO_ERROR`, `poll` and the next call.
        if ((nonblock or timed_out) and after_port) {
            // Not disconnected yet: the source address stays until
            // the next call does that (`tcp_disconnect`).
            setHost(slot, sourceOf(s, slot, address));
            slot.pending = errnoOf(err);
            slot.connect_failed = true;
            return fail(.INPROGRESS);
        }
        return fail(errnoOf(err));
    };
    slot.handle = sock.handle;
    // The simulator's `connect` gives the local address; a bound
    // socket keeps its port, and its address unless the wildcard.
    if (slot.kind != .bound) {
        slot.local = sock.address;
    } else if (isAny(slot.local)) setHost(slot, sourceFor(s, slot.v6, address));
    slot.peer = address;
    slot.kind = .stream;
    // A `shutdown` recorded before stays: `SHUT_WR` refuses sends
    // (no FIN goes), `SHUT_RD` ends reads.
    if (slot.shut_recv) io.vtable.netShutdown(io.userdata, slot.handle, .recv) catch {};
    if (nonblock) return fail(.INPROGRESS);
    return 0;
}

/// The source address a host uses toward `to`: loopback for loopback,
/// else the node's own. `v6`: as an IPv6 socket names it.
fn sourceFor(s: *Sim, v6: bool, to: ionet.IpAddress) ionet.IpAddress {
    const here = s.currentNode();
    const d = s.net.destination(here, to) orelse net_mod.Destination{
        .node = here,
        .port = 0,
        .wire6 = to == .ip6 and net_mod.Net.mapped(to.ip6.bytes) == null,
    };
    return net_mod.Net.name(v6, d.wire6, d.loopback, here, 0);
}

/// The address `slot` sends from toward `to`: its own, if it has one of
/// that kind.
fn sourceOf(s: *Sim, slot: *const Slot, to: ionet.IpAddress) ionet.IpAddress {
    const other_kind = slot.v6 and (net_mod.Net.mapped(slot.local.ip6.bytes) == null) != (net_mod.Net.mapped(to.ip6.bytes) == null);
    return if (isAny(slot.local) or other_kind) sourceFor(s, slot.v6, to) else slot.local;
}

/// A datagram socket sends from an address: the first send binds it to
/// an ephemeral port, as the kernel does.
fn ensureBound(s: *Sim, slot: *Slot) ?E {
    if (slot.kind == .dgram) {
        if (slot.local.getPort() != 0) return null;
        slot.local = s.rebindDatagram(slot.handle, slot.local, slot.v6_only and net_mod.Net.mapped(slot.local.ip6.bytes) == null) catch |err| return errnoOf(err);
        slot.chose_port = true;
        return null;
    }
    const gen = slot.gen;
    const io = s.io();
    const result = io.vtable.netBindIp(io.userdata, &wildcard(slot), .{ .mode = .dgram, .ip6_only = slot.v6_only });
    if (slot.gen != gen) {
        if (result) |sock| io.vtable.netClose(io.userdata, &.{sock}) else |_| {}
        return .BADF;
    }
    const sock = result catch |err| return errnoOf(err);
    slot.handle = sock.handle;
    slot.local = sock.address;
    slot.kind = .dgram;
    slot.chose_port = true;
    return null;
}

fn userBytes(ptr: u64, len: u64) ?[]u8 {
    if (len == 0) return &.{};
    if (ptr == 0) return null;
    return @as([*]u8, @ptrFromInt(ptr))[0..@min(len, 0x7fff_f000)];
}

/// `truncated`, when asked for, is set for a datagram longer than the
/// buffer.
fn receive(s: *Sim, slot: *Slot, buf_ptr: u64, len: u64, flags: u32, from_ptr: u64, from_len_ptr: u64, truncated: ?*bool) ?u64 {
    return receiveUntil(s, slot, buf_ptr, len, flags, from_ptr, from_len_ptr, truncated, sysfd.deadlineOf(s, slot.recv_timeout));
}

/// `receive`, by the `deadline` of a timeout that began earlier: one
/// `SO_RCVTIMEO` for every buffer of a `recvmsg` with `MSG_WAITALL`.
fn receiveUntil(s: *Sim, slot: *Slot, buf_ptr: u64, len: u64, flags: u32, from_ptr: u64, from_len_ptr: u64, truncated: ?*bool, deadline: ?u64) ?u64 {
    if (flags & ~@as(u32, msg_nosignal | msg_dontwait | msg_peek | msg_waitall) != 0) return null; // out-of-band
    const buf = userBytes(buf_ptr, len) orelse return fail(.FAULT);
    const nonblock = slot.nonblock or s.neverWaits() or flags & msg_dontwait != 0;
    const peek = flags & msg_peek != 0;
    // Wait for all: on a stream that may wait (Linux's datagrams ignore it).
    const all = flags & msg_waitall != 0 and !nonblock and slot.mode == .stream;
    if (all and peek) return null; // a look that waits for all
    // An attempt going on: `EAGAIN`, or a blocking read waits for its end.
    if (slot.connecting) {
        if (nonblock) return fail(.AGAIN);
        if (waitConnecting(s, slot, deadline orelse sysfd.deadlineOf(s, slot.recv_timeout))) |e| return fail(e);
        return receiveUntil(s, slot, buf_ptr, len, flags, from_ptr, from_len_ptr, truncated, deadline);
    }
    const io = s.io();
    switch (slot.kind) {
        .stream => {
            // Linux returns at once for an empty buffer on a stream. After
            // a reported reset the model gives what arrived before it, then
            // the end.
            if (buf.len == 0) return 0;
            // An error a wait for all met after some bytes, kept for this
            // call (`keepError`).
            if (slot.pending) |e| {
                slot.pending = null;
                if (e == .CONNRESET) slot.reset_reported = true;
                return fail(e);
            }
            if (nonblock and !s.streamReadable(slot.handle)) return fail(.AGAIN);
            if (!nonblock) if (deadline) |d| if (waitReady(s, slot, d, streamReadable)) |e| return fail(e);
            // A look: what has arrived, left to be read. With nothing, it
            // waits for something; an end or a fault is the read's to say
            // (it takes no bytes).
            if (peek) while (true) {
                if (s.streamPeek(slot.handle, buf)) |n| {
                    if (from_ptr != 0) if (writeAddress(from_ptr, from_len_ptr, slot.peer.?)) |e| return fail(e);
                    return n;
                }
                if (s.streamReadable(slot.handle)) break;
                const gen = slot.gen;
                s.waitNetwork(sysfd.earliest(s.net.nextEventAfter(s.now_ns), deadline)) catch return fail(.INTR);
                if (slot.gen != gen or slot.kind != .stream) return fail(.BADF);
                if (deadline) |d| if (s.now_ns >= d and !s.streamReadable(slot.handle)) return fail(.AGAIN);
            };
            // With `MSG_WAITALL`, read after read until the buffer is
            // full. Stopped short by the end, an error, a signal or the
            // timeout, it returns what it has; an error met after some
            // bytes is the next call's (Linux leaves it in `sk_err`).
            const gen = slot.gen;
            var total: usize = 0;
            // Rules match the call once (revision 179).
            const quiet = s.rulesQuiet();
            var quieted = false;
            defer if (quieted) {
                quiet.* -= 1;
            };
            while (true) {
                if (total > 0 and !quieted) {
                    quiet.* += 1;
                    quieted = true;
                }
                var data = [_][]u8{buf[total..]};
                const r = io.operate(.{ .net_read = .{ .socket_handle = slot.handle, .data = &data } }) catch {
                    if (total == 0) return fail(.INTR);
                    break;
                };
                const got = r.net_read catch |err| {
                    if (total == 0) {
                        if (err == error.ConnectionResetByPeer) slot.reset_reported = true;
                        return fail(errnoOf(err));
                    }
                    keepError(slot, errnoOf(err));
                    break;
                };
                total += got.data_len;
                if (!all or got.data_len == 0 or total == buf.len) break;
                if (deadline) |d| if (waitReady(s, slot, d, streamReadable)) |_| break;
                // Closed, or no longer the stream, by another task: what
                // was read, and no sender to name.
                if (slot.gen != gen or slot.kind != .stream) return total;
            }
            if (slot.gen != gen or slot.kind != .stream) return total;
            if (from_ptr != 0) if (writeAddress(from_ptr, from_len_ptr, slot.peer.?)) |e| return fail(e);
            return total;
        },
        .dgram => while (true) {
            if (slot.pending) |e| {
                slot.pending = null;
                return fail(e);
            }
            // Linux looks at `SHUT_RD` only when the read would wait: a
            // non-blocking one says `EAGAIN` all the same.
            // It waits here rather than in the simulator, so a `shutdown`,
            // a close or an ICMP error (sysnet's own state) ends the wait.
            while (readable(s, slot) == 0) {
                if (nonblock) return fail(.AGAIN);
                if (slot.shut_recv) return 0;
                if (deadline) |d| if (s.now_ns >= d) return fail(.AGAIN);
                const gen = slot.gen;
                s.waitNetwork(sysfd.earliest(s.net.nextEventAfter(s.now_ns), deadline)) catch return fail(.INTR);
                if (slot.gen != gen or slot.kind != .dgram) return fail(.BADF);
                if (slot.pending) |e| {
                    slot.pending = null;
                    return fail(e);
                }
            }
            var message = [_]ionet.IncomingMessage{.init};
            // Counted against expectations only if the program gets it
            // (revision 182).
            const held = s.expectHold();
            const r = io.operate(.{ .net_receive = .{
                .socket_handle = slot.handle,
                .message_buffer = &message,
                .data_buffer = buf,
                .flags = .{ .peek = peek },
            } }) catch {
                s.expectRelease(held, false);
                return fail(.INTR);
            };
            const err, const count = r.net_receive;
            // A connected datagram socket receives only from its peer,
            // once the datagrams that arrived before `connect` are read.
            // A look leaves the datagram, so one from elsewhere is dropped
            // here as a read would have skipped it.
            const dropped = err == null and count != 0 and slot.unfiltered == 0 and
                !takesFrom(slot, message[0].from);
            s.expectRelease(held, !dropped);
            if (err) |e| return fail(errnoOf(e));
            if (count == 0) return fail(.AGAIN);
            if (slot.unfiltered > 0) {
                if (!peek) slot.unfiltered -= 1;
            } else if (!takesFrom(slot, message[0].from)) {
                if (peek) dropOthers(s, slot);
                continue;
            }
            if (writeAddress(from_ptr, from_len_ptr, message[0].from)) |e| return fail(e);
            if (truncated) |t| t.* = message[0].flags.trunc;
            return message[0].data.len;
        },
        // Shut down for reading (see `shutdown`): 0 at once. Otherwise a
        // stream is not connected, and an unbound datagram socket would
        // wait forever.
        .fresh, .bound => {
            // A failed non-blocking `connect`'s error comes first (Linux).
            if (slot.mode == .stream) if (slot.pending) |e| {
                slot.pending = null;
                return fail(e);
            };
            if (slot.mode == .stream) {
                if (slot.shut_recv or slot.connect_failed) return 0;
                return fail(.NOTCONN);
            }
            if (nonblock) return fail(.AGAIN);
            if (slot.shut_recv) return 0;
            // An unbound datagram socket receives nothing: with a timeout,
            // the read waits it out.
            const d = deadline orelse return null;
            const gen = slot.gen;
            while (s.now_ns < d) {
                s.waitNetwork(d) catch return fail(.INTR);
                if (slot.gen != gen) return fail(.BADF);
                // Shut down meanwhile: the end. Bound or connected by
                // another task: a read of that, its timeout started anew.
                if (slot.shut_recv) return 0;
                if (slot.kind != .fresh) return receive(s, slot, buf_ptr, len, flags, from_ptr, from_len_ptr, truncated);
            }
            return fail(.AGAIN);
        },
        .listening => return fail(.NOTCONN),
        .free => unreachable,
    }
}

fn send(s: *Sim, slot: *Slot, buf_ptr: u64, len: u64, flags: u32, to_ptr: u64, to_len: u64) ?u64 {
    // `MSG_MORE`: a stream sends at once (the file comment says why).
    const more: u32 = if (slot.mode == .stream) msg_more else 0;
    if (flags & ~@as(u32, msg_nosignal | msg_dontwait | more) != 0) return null;
    const buf = userBytes(buf_ptr, len) orelse return fail(.FAULT);
    const nonblock = slot.nonblock or s.neverWaits() or flags & msg_dontwait != 0;
    const io = s.io();
    switch (slot.mode) {
        .stream => {
            // An attempt going on: `EAGAIN`, or a blocking send waits for
            // its end (Linux's `sk_stream_wait_connect`).
            if (slot.connecting) {
                if (nonblock) return fail(.AGAIN);
                if (waitConnecting(s, slot, sysfd.deadlineOf(s, slot.send_timeout))) |e| return fail(e);
                return send(s, slot, buf_ptr, len, flags, to_ptr, to_len);
            }
            // Linux: a stream that is not connected (fresh, bound or
            // listening) fails a send with `EPIPE`, not `ENOTCONN`.
            if (slot.kind != .stream) {
                if (slot.pending) |e| {
                    slot.pending = null;
                    return fail(e);
                }
                return fail(.PIPE);
            }
            // A reset not yet reported comes first (`sk_err`), once.
            if (!slot.reset_reported and s.streamReset(slot.handle)) {
                slot.reset_reported = true;
                s.streamFaultReported(slot.handle);
                return fail(resetErrno(s, slot));
            }
            if (slot.shut_send or slot.reset_reported) return fail(.PIPE);
            // A blocking send on a stream returns when all of it is sent
            // (Linux: short only on a signal): the simulator's writes may
            // be short, so continue until done or failed.
            var sent: usize = 0;
            const deadline = sysfd.deadlineOf(s, slot.send_timeout);
            // Rules match the call once: its later operations are quiet
            // (revision 179).
            const quiet = s.rulesQuiet();
            var quieted = false;
            defer if (quieted) {
                quiet.* -= 1;
            };
            while (sent < buf.len) {
                if (sent > 0 and !quieted) {
                    quiet.* += 1;
                    quieted = true;
                }
                // Non-blocking: as much as fits now, or `EAGAIN`.
                if (nonblock and !s.streamWritable(slot.handle)) return if (sent > 0) sent else fail(.AGAIN);
                // `SO_SNDTIMEO`: what was sent before it expired, or `EAGAIN`.
                if (!nonblock) if (deadline) |d| if (waitReady(s, slot, d, streamWritable)) |e| return if (sent > 0) sent else fail(e);
                const data = [_][]const u8{buf[sent..]};
                const r = io.operate(.{ .net_write = .{ .socket_handle = slot.handle, .data = &data } }) catch
                    return if (sent > 0) sent else fail(.INTR);
                const n = r.net_write catch |err| {
                    // On a connected stream, an unconnected socket is the
                    // model's broken pipe: a reset after the peer's FIN, or
                    // a reset or timeout already reported. `EPIPE`.
                    if (err == error.SocketUnconnected) {
                        slot.reset_reported = true;
                        return if (sent > 0) sent else fail(.PIPE);
                    }
                    if (err == error.ConnectionResetByPeer) {
                        slot.reset_reported = true;
                        return if (sent > 0) sent else fail(resetErrno(s, slot));
                    }
                    return if (sent > 0) sent else fail(errnoOf(err));
                };
                if (n == 0) break;
                sent += n;
            }
            return sent;
        },
        .dgram => {
            // Linux binds the socket first, whatever the destination turns
            // out to be: a send that fails still leaves it bound.
            // An IPv6 socket's send to `AF_UNSPEC` is one to its peer; for
            // an IPv4 one the kernel then looks for an IPv6 way.
            if (slot.v6 and namesNone(to_ptr, to_len)) {
                if (slot.peer) |p| if (net_mod.Net.mapped(p.ip6.bytes) != null) return fail(.NETUNREACH);
                return send(s, slot, buf_ptr, len, flags, 0, 0);
            }
            if (ensureBound(s, slot)) |e| return fail(e);
            const to: ionet.IpAddress = if (to_ptr != 0) switch (readAddressFor(slot, to_ptr, to_len, .send)) {
                .ok => |x| x,
                .err => |e| return fail(e),
            } else slot.peer orelse return fail(.DESTADDRREQ);
            // An IPv6-only socket has no way to an IPv4 address, whatever
            // the port.
            if (slot.v6_only and net_mod.Net.mapped(to.ip6.bytes) != null) return fail(.NETUNREACH);
            // Port 0 named in the call is refused (a connected socket's
            // port 0 is sent to), and so is an IPv6 socket's connected to
            // an IPv4 address, which the kernel names in a second call.
            if (to.getPort() == 0 and (to_ptr != 0 or (slot.v6 and net_mod.Net.mapped(to.ip6.bytes) != null))) return fail(.INVAL);
            // The route comes before what waits for the socket.
            if (refusedWay(s, slot, to)) |e| return fail(e);
            // A pending error, then `SHUT_WR`, refuse it only now, when
            // the buffer is allocated (`sock_alloc_send_pskb`).
            if (slot.pending) |e| {
                slot.pending = null;
                return fail(e);
            }
            if (slot.shut_send) return fail(.PIPE);
            var message = [_]ionet.OutgoingMessage{.{ .address = &to, .data_ptr = buf.ptr, .data_len = buf.len }};
            const r = io.operate(.{ .net_send = .{ .socket_handle = slot.handle, .messages = &message, .flags = .{} } }) catch return fail(.INTR);
            const err, const count = r.net_send;
            if (err) |e| return fail(errnoOf(e));
            if (count == 0) return fail(.AGAIN);
            // The ICMP answer reaches a connected socket whose peer it
            // matches: Linux matches a peer port of 0 to any port.
            if (slot.peer) |p| if (icmpMatches(p, to) and noDatagramSocket(s, slot, to)) {
                slot.pending = .CONNREFUSED;
            };
            return message[0].data_len;
        },
    }
}

fn icmpMatches(peer: ionet.IpAddress, to: ionet.IpAddress) bool {
    var p = peer;
    if (p.getPort() == 0) p.setPort(to.getPort());
    return p.eql(&to);
}

/// True when `to` names a host that is up and reachable and has no
/// datagram socket at that port that takes a datagram from `slot`
/// (one connected to another peer does not): the host answers with ICMP
/// port unreachable, which a connected socket reports.
fn noDatagramSocket(s: *Sim, slot: *const Slot, to: ionet.IpAddress) bool {
    const here = s.currentNode();
    const d = s.net.destination(here, to) orelse return false;
    if (!s.net.reachable(here, d.node, d.wire6)) return false;
    // A socket with an address of the other kind (connected to one before)
    // is not found by the refusal.
    if (!s.datagramTakes(slot.handle, d.wire6)) return false;
    const found = s.net.findDgram(d) orelse return true;
    for (&slots) |*other| {
        if (other.kind != .dgram or other.handle != @as(i32, @bitCast(s.net.encode(found)))) continue;
        return !takesFrom(other, net_mod.Net.name(other.v6, d.wire6, net_mod.Net.isLoopback(sourceOf(s, slot, to)), here, slot.local.getPort()));
    }
    return false;
}

const Iovec = extern struct { base: u64, len: u64 };

/// More than 1024 vectors: `EINVAL` from `readv` and `writev`, `EMSGSIZE`
/// from `recvmsg` and `sendmsg`.
fn iovecs(iov_ptr: u64, count: u64, too_many: E) union(enum) { ok: []align(1) const Iovec, err: E } {
    if (count > 1024) return .{ .err = too_many };
    if (count == 0) return .{ .ok = &.{} };
    if (iov_ptr == 0) return .{ .err = .FAULT };
    return .{ .ok = @as([*]align(1) const Iovec, @ptrFromInt(iov_ptr))[0..count] };
}

/// `struct msghdr`, as the caller laid it out.
pub const Msghdr = extern struct {
    name: u64,
    namelen: u32,
    iov: u64,
    iovlen: u64,
    control: u64,
    controllen: u64,
    flags: u32,
};

pub const msg_trunc = 0x20;
/// Asked of `recvmsg` for the descriptors it might be passed: there are
/// none, so it changes nothing.
pub const msg_cmsg_cloexec = 0x4000_0000;

/// The longest datagram that is sent from more than one vector: it is
/// put together on the task's stack.
const gather_max = 4096;

/// Where a datagram read into more than one vector arrives. One for the
/// thread is enough: it is filled by the simulator's receive and emptied
/// into the caller's vectors with no scheduling point between.
threadlocal var whole: [65536]u8 = undefined;

/// `readv`. With no room at all it reads nothing (Linux).
fn readVectors(s: *Sim, slot: *Slot, iov_ptr: u64, count: u64) ?u64 {
    const iov = switch (iovecs(iov_ptr, count, .INVAL)) {
        .ok => |v| v,
        .err => |e| return fail(e),
    };
    for (iov) |v| {
        if (v.len != 0) return receiveVectors(s, slot, iov, 0, 0, 0, null);
    }
    return 0;
}

/// Into the vectors of a `readv` or a `recvmsg`. A stream read fills the
/// first vector with room and no more: it may return fewer bytes than
/// asked, and the caller loops. A datagram is spread over all of them.
fn receiveVectors(s: *Sim, slot: *Slot, iov: []align(1) const Iovec, flags: u32, from_ptr: u64, from_len_ptr: u64, truncated: ?*bool) ?u64 {
    var first: ?Iovec = null;
    var pieces: usize = 0;
    var room: u64 = 0;
    for (iov) |v| {
        if (v.len == 0) continue;
        if (first == null) first = v;
        pieces += 1;
        room +|= v.len;
    }
    const one = first orelse return receive(s, slot, 0, 0, flags, from_ptr, from_len_ptr, truncated);
    // A stream's wait for all fills every vector, each in turn, under one
    // timeout; short only where `receive` would be.
    if (slot.mode == .stream and pieces > 1 and flags & msg_waitall != 0 and !slot.nonblock and !s.neverWaits() and flags & msg_dontwait == 0) {
        if (flags & msg_peek != 0) return null;
        const deadline = sysfd.deadlineOf(s, slot.recv_timeout);
        const gen = slot.gen;
        var total: u64 = 0;
        for (iov) |v| {
            if (v.len == 0) continue;
            const rc = receiveUntil(s, slot, v.base, v.len, flags, from_ptr, from_len_ptr, truncated, deadline) orelse return null;
            if (@as(i64, @bitCast(rc)) < 0) {
                if (total == 0) return rc;
                // A later vector's error, after bytes: the next call's.
                if (slot.gen == gen) keepError(slot, @fromBackingInt(@intCast(-@as(i64, @bitCast(rc)))));
                break;
            }
            total += rc;
            if (rc < v.len or slot.gen != gen) break;
        }
        return total;
    }
    if (slot.mode == .stream or pieces == 1) return receive(s, slot, one.base, one.len, flags, from_ptr, from_len_ptr, truncated);
    // No datagram is longer than a socket's receive buffer.
    const most = @min(room, s.net.datagramCapacity());
    if (most > whole.len) return null;
    const rc = receive(s, slot, @intFromPtr(&whole), most, flags, from_ptr, from_len_ptr, truncated) orelse return null;
    if (@as(i64, @bitCast(rc)) < 0) return rc;
    var at: usize = 0;
    for (iov) |v| {
        if (at == rc) break;
        const n: usize = @intCast(@min(v.len, rc - at));
        if (n == 0) continue;
        // The datagram is taken (unless looked at) and lost, as on Linux.
        if (v.base == 0) return fail(.FAULT);
        @memcpy(@as([*]u8, @ptrFromInt(v.base))[0..n], whole[at..][0..n]);
        at += n;
    }
    return rc;
}

/// `writev`. With nothing to write it sends nothing, not even an empty
/// datagram (Linux).
fn writeVectors(s: *Sim, slot: *Slot, iov_ptr: u64, count: u64) ?u64 {
    const iov = switch (iovecs(iov_ptr, count, .INVAL)) {
        .ok => |v| v,
        .err => |e| return fail(e),
    };
    for (iov) |v| {
        if (v.len != 0) return sendVectors(s, slot, iov, 0, 0, 0);
    }
    return 0;
}

/// From the vectors of a `writev` or a `sendmsg`. On a stream, every
/// vector in turn, all of it (a blocking stream write is not short). A
/// datagram is one message: put together first when it is in several
/// vectors, which is emulated up to `gather_max` bytes.
fn sendVectors(s: *Sim, slot: *Slot, iov: []align(1) const Iovec, flags: u32, to_ptr: u64, to_len: u64) ?u64 {
    if (slot.mode == .dgram) {
        var only: Iovec = .{ .base = 0, .len = 0 };
        var pieces: usize = 0;
        var all: u64 = 0;
        for (iov) |v| {
            if (v.len == 0) continue;
            only = v;
            pieces += 1;
            all +|= v.len;
        }
        if (pieces <= 1) return send(s, slot, only.base, only.len, flags, to_ptr, to_len);
        if (all > gather_max) return null;
        var joined: [gather_max]u8 = undefined;
        var at: usize = 0;
        for (iov) |v| {
            const part = userBytes(v.base, v.len) orelse return fail(.FAULT);
            @memcpy(joined[at..][0..part.len], part);
            at += part.len;
        }
        return send(s, slot, @intFromPtr(&joined), at, flags, to_ptr, to_len);
    }
    var total: u64 = 0;
    var any = false;
    for (iov) |v| any = any or v.len != 0;
    // A message of no bytes still hears that the stream is not open.
    if (!any) return send(s, slot, 0, 0, flags, 0, 0);
    for (iov) |v| {
        if (v.len == 0) continue;
        const r = send(s, slot, v.base, v.len, flags, 0, 0) orelse return null;
        if (@as(i64, @bitCast(r)) < 0) return if (total > 0) total else r;
        total += r;
        if (r < v.len) break;
    }
    return total;
}

/// `sendmsg`. A message with ancillary data (a descriptor to pass, a
/// packet's options) is stray. A stream ignores the address, as Linux's
/// TCP does.
fn sendMessage(s: *Sim, slot: *Slot, msg_ptr: u64, flags: u32) ?u64 {
    if (msg_ptr == 0) return fail(.FAULT);
    const msg: *align(1) const Msghdr = @ptrFromInt(msg_ptr);
    if (msg.name != 0 and @as(i32, @bitCast(msg.namelen)) < 0) return fail(.INVAL);
    if (msg.controllen != 0 and msg.control == 0) return fail(.FAULT);
    const iov = switch (iovecs(msg.iov, msg.iovlen, .MSGSIZE)) {
        .ok => |v| v,
        .err => |e| return fail(e),
    };
    // A null name, or a length of 0, is no address (Linux).
    const to_ptr: u64 = if (msg.namelen == 0 or (slot.v6 and slot.mode == .dgram and namesNone(msg.name, msg.namelen))) 0 else msg.name;
    // As `udp_sendmsg`: the destination first (no address, a bad one:
    // the send says so), then the ancillary data.
    if (msg.controllen != 0 and (to_ptr != 0 or slot.peer != null) and
        (to_ptr == 0 or readAddressFor(slot, to_ptr, msg.namelen, .send) == .ok))
        if (sourceRefused(s, slot, msg, to_ptr)) |answer| return answer;
    return sendVectors(s, slot, iov, flags, to_ptr, if (to_ptr == 0) 0 else msg.namelen);
}

/// A `sendmsg`'s ancillary data on an IPv4 socket: only `IP_PKTINFO` on
/// a datagram socket, naming the source the model would use anyway (the
/// wildcard, or the address and interface toward the destination), is
/// answered: null to go on. Any other is stray (another source address,
/// another option). A malformed message is `EINVAL`, as Linux's
/// `ip_cmsg_send`.
fn sourceRefused(s: *Sim, slot: *Slot, msg: *align(1) const Msghdr, to_ptr: u64) ??u64 {
    if (slot.mode != .dgram) return @as(?u64, null);
    const to: ?ionet.IpAddress = if (to_ptr != 0) switch (readAddressFor(slot, to_ptr, msg.namelen, .send)) {
        .ok => |x| x,
        .err => null,
    } else slot.peer;
    const wanted_at = if (to) |t| sourceOf(s, slot, t) else slot.local;
    const over_lo = if (to) |t| (if (s.net.destination(s.currentNode(), t)) |d| d.loopback else false) else net_mod.Net.isLoopback(wanted_at);
    // How it goes: `ip_cmsg_send` for IPv4 packets, `ip6_datagram_send_ctl`
    // for IPv6's.
    const wanted4: ?[4]u8 = switch (wanted_at) {
        .ip4 => |x| x.bytes,
        .ip6 => |x| net_mod.Net.mapped(x.bytes),
    };
    var off: u64 = 0;
    while (off + cmsghdr_bytes <= msg.controllen) {
        const at = msg.control + off;
        const len = @as(*align(1) const u64, @ptrFromInt(at)).*;
        const level = @as(*align(1) const i32, @ptrFromInt(at + 8)).*;
        const kind = @as(*align(1) const i32, @ptrFromInt(at + 12)).*;
        if (len < cmsghdr_bytes or len > msg.controllen - off) return fail(.INVAL);
        off += (len + 7) & ~@as(u64, 7);
        // As Linux's `ip_cmsg_send`: another level is passed over;
        // `SOL_SOCKET` takes only its few send options (not modelled:
        // stray), and is `EINVAL` for any other, `SCM_RIGHTS` among them.
        if (level == 1) switch (kind) {
            12, 36, 37, 61 => return @as(?u64, null), // SO_PRIORITY, SO_MARK, SO_TIMESTAMPING_OLD, SCM_TXTIME
            else => return fail(.INVAL),
        };
        if (level == ipproto_ipv6 and slot.v6) {
            if (kind != ipv6_pktinfo) return @as(?u64, null);
            if (len < cmsghdr_bytes + 20) return fail(.INVAL);
            const spec = @as(*align(1) const [16]u8, @ptrFromInt(at + 16)).*;
            const ifindex = @as(*align(1) const i32, @ptrFromInt(at + 32)).*;
            if (wanted4 != null and net_mod.Net.mapped(spec) == null) return fail(.INVAL);
            const any_spec = isAny(.{ .ip6 = .{ .bytes = spec, .port = 0 } });
            if (!any_spec and !std.mem.eql(u8, &spec, &wanted_at.ip6.bytes)) return @as(?u64, null);
            if (ifindex != 0 and ifindex != @as(i32, if (over_lo) 1 else 2)) return @as(?u64, null);
            continue;
        }
        if (level != ipproto_ip or wanted4 == null) continue;
        if (kind != ip_pktinfo) return @as(?u64, null);
        if (len != cmsghdr_bytes + 12) return fail(.INVAL);
        const ifindex = @as(*align(1) const i32, @ptrFromInt(at + 16)).*;
        const spec = @as(*align(1) const [4]u8, @ptrFromInt(at + 20)).*;
        const wanted = if (to != null) wanted4.? else spec;
        const loopback = if (to != null) over_lo else wanted[0] == 127;
        const spec_ok = std.mem.eql(u8, &spec, &.{ 0, 0, 0, 0 }) or std.mem.eql(u8, &spec, &wanted);
        const if_ok = ifindex == 0 or ifindex == @as(i32, if (loopback) 1 else 2);
        if (!spec_ok or !if_ok) return @as(?u64, null);
    }
    return null;
}

/// `recvmsg`. The sender of a datagram goes where `msg_name` says and
/// its length into `msg_namelen`; a stream names no one (length 0).
/// `msg_flags` is `MSG_TRUNC` for a datagram that did not fit, with
/// `MSG_CMSG_CLOEXEC` if the call asked for it (as Linux reports it).
/// Ancillary data: `IP_PKTINFO`'s, on a datagram socket that asked for it
/// (`putPktinfo`); else `msg_controllen` is 0.
fn receiveMessage(s: *Sim, slot: *Slot, msg_ptr: u64, flags: u32) ?u64 {
    if (msg_ptr == 0) return fail(.FAULT);
    const msg: *align(1) Msghdr = @ptrFromInt(msg_ptr);
    if (msg.name != 0 and @as(i32, @bitCast(msg.namelen)) < 0) return fail(.INVAL);
    if (flags & ~@as(u32, msg_nosignal | msg_dontwait | msg_peek | msg_waitall | msg_cmsg_cloexec) != 0) return null;
    const iov = switch (iovecs(msg.iov, msg.iovlen, .MSGSIZE)) {
        .ok => |v| v,
        .err => |e| return fail(e),
    };
    const mode = slot.mode;
    var truncated = false;
    // With `IP_PKTINFO` the sender is wanted whether or not the call asks
    // for it: taken here, and given to the call as Linux's
    // `move_addr_to_user` would (as much as its buffer holds; the length
    // the address has).
    const wants_info = mode == .dgram and (slot.pktinfo or slot.pktinfo6);
    var sender: [sockaddr_in6_len]u8 = @splat(0);
    var sender_len: u32 = sockaddr_in6_len;
    const from_ptr: u64 = if (wants_info) @intFromPtr(&sender) else if (mode == .dgram) msg.name else 0;
    const from_len_ptr: u64 = if (wants_info) @intFromPtr(&sender_len) else msg_ptr + @offsetOf(Msghdr, "namelen");
    const rc = receiveVectors(s, slot, iov, flags & ~@as(u32, msg_cmsg_cloexec), from_ptr, from_len_ptr, &truncated) orelse return null;
    if (@as(i64, @bitCast(rc)) < 0) return rc;
    if (mode == .stream and msg.name != 0) msg.namelen = 0;
    // Linux reports `MSG_CMSG_CLOEXEC` back if it was asked for.
    msg.flags = (flags & msg_cmsg_cloexec) | @as(u32, if (truncated) msg_trunc else 0);
    const room = msg.controllen;
    msg.controllen = 0;
    if (wants_info) {
        if (msg.name != 0 and msg.namelen > 0) {
            const n = @min(msg.namelen, sender_len);
            @memcpy(@as([*]u8, @ptrFromInt(msg.name))[0..n], sender[0..n]);
        }
        if (msg.name != 0) msg.namelen = sender_len;
        putPktinfo(s, slot, msg, room, sender);
    }
    return rc;
}

const cmsghdr_bytes = 16;

/// `struct in_pktinfo` as a control message: where the datagram was sent.
/// The model keeps whether that was a loopback address: the loopback
/// interface (1) and 127.0.0.1, else the node's (2) and its address, also
/// for one this node sent (Linux names the interface that has the
/// address; not modelled: one sent to 0.0.0.0 from a socket with the
/// machine's address comes to that address over the loopback interface). `ipi_spec_dst`, the address a reply would come from, is the
/// same. As Linux's `put_cmsg`: with no room for a header it is left out;
/// with room for less than all of it, it is cut to the room (`cmsg_len`
/// says so); either way `MSG_CTRUNC` is set. An IPv6 socket has a
/// `struct in6_pktinfo` for a datagram of either kind, and, asked, IPv4's
/// too for one of IPv4 (`udpv6_recvmsg`).
fn putPktinfo(s: *Sim, slot: *const Slot, msg: *align(1) Msghdr, room: u64, sender: [sockaddr_in6_len]u8) void {
    const from: ionet.IpAddress = if (slot.v6) .{ .ip6 = .{ .bytes = sender[8..24].*, .port = 0 } } else .{ .ip4 = .{ .bytes = sender[4..8].*, .port = 0 } };
    const wire6 = slot.v6 and net_mod.Net.mapped(from.ip6.bytes) == null;
    const loopback = s.net.last_loopback;
    const here = s.currentNode();
    const dst = net_mod.Net.name(slot.v6, wire6, loopback, here, 0);
    // Linux notes how an IPv4 datagram came when it arrives, and only if
    // the socket asks then (`ipv4_pktinfo_prepare`).
    const noted = wire6 or (s.net.last_asked_info orelse true);
    const interface: i32 = if (!noted) 0 else if (loopback) 1 else 2;
    if (slot.pktinfo6) {
        var info: [20]u8 = undefined;
        info[0..16].* = dst.ip6.bytes; // ipi6_addr
        std.mem.writeInt(i32, info[16..20], interface, .little);
        putCmsg(msg, room, ipproto_ipv6, ipv6_pktinfo, &info);
    }
    if (slot.pktinfo and !wire6) {
        const bytes = if (slot.v6) net_mod.Net.mapped(dst.ip6.bytes).? else dst.ip4.bytes;
        var info: [12]u8 = undefined;
        std.mem.writeInt(i32, info[0..4], interface, .little); // ipi_ifindex
        info[4..8].* = if (noted) bytes else @splat(0); // ipi_spec_dst
        info[8..12].* = bytes; // ipi_addr
        putCmsg(msg, room, ipproto_ip, ip_pktinfo, &info);
    }
}

/// Linux's `put_cmsg`, after what `msg.controllen` counts already.
fn putCmsg(msg: *align(1) Msghdr, all_room: u64, level: i32, kind: i32, data: []const u8) void {
    const room = all_room - msg.controllen;
    const full: u64 = cmsghdr_bytes + data.len;
    if (msg.control == 0 or room < cmsghdr_bytes) {
        msg.flags |= msg_ctrunc;
        return;
    }
    var raw: [cmsghdr_bytes + 20]u8 = undefined;
    const len: u64 = @min(full, room);
    if (len < full) msg.flags |= msg_ctrunc;
    std.mem.writeInt(u64, raw[0..8], len, .little);
    std.mem.writeInt(i32, raw[8..12], level, .little);
    std.mem.writeInt(i32, raw[12..16], kind, .little);
    @memcpy(raw[cmsghdr_bytes..][0..data.len], data);
    @memcpy(@as([*]u8, @ptrFromInt(msg.control + msg.controllen))[0..len], raw[0..len]);
    msg.controllen += @min((len + 7) & ~@as(u64, 7), room);
}

const msg_ctrunc = 0x8;

/// An error met after a call had done something, which returned what it
/// had done: kept for the socket's next read (and `SO_ERROR`, and `poll`),
/// as Linux keeps it in `sk_err`. Waiting out a timeout is no error. A
/// reported reset is marked reported when the kept error is taken.
fn keepError(slot: *Slot, e: E) void {
    if (e == .AGAIN or e == .BADF) return;
    if (e == .CONNRESET) slot.reset_reported = false;
    slot.pending = e;
}

/// `keepError` for `recvmmsg`, by descriptor (a socket of this file only).
pub fn keepErrorOf(fd: i32, rc: u64) void {
    const slot = slotOf(fd) orelse return;
    const v: i64 = @bitCast(rc);
    if (v < 0 and v > -4096) keepError(slot, @fromBackingInt(@intCast(-v)));
}

fn shutdown(s: *Sim, slot: *Slot, how: u64) ?u64 {
    const h: ionet.ShutdownHow = switch (how) {
        0 => .recv,
        1 => .send,
        2 => .both,
        else => return fail(.INVAL),
    };
    // An attempt going on: Linux's `inet_shutdown` disconnects it
    // (`tcp_disconnect`), and the socket may connect again. Its task
    // finds the attempt not its own any more, and stops.
    if (slot.connecting) {
        slot.connecting = false;
        s.wakeNetwork();
        return 0;
    }
    const io = s.io();
    switch (slot.kind) {
        .stream => {
            // Reset, the socket is closed: as for an unconnected one.
            if (resetOf(s, slot)) {
                if (h != .recv) slot.shut_send = true;
                if (h != .send) slot.shut_recv = true;
                return fail(.NOTCONN);
            }
            io.vtable.netShutdown(io.userdata, slot.handle, h) catch |err| return fail(errnoOf(err));
            if (h != .recv) slot.shut_send = true;
            if (h != .send) slot.shut_recv = true;
        },
        // Linux disconnects a listener shut down for reading
        // (`tcp_disconnect`): its queue is reset, a waiting `accept` fails
        // (servers stop their loops this way), and the socket is closed
        // again, keeping its port only if `bind` named one.
        .listening => if (h != .send) {
            s.unlisten(slot.handle);
            slot.kind = .bound;
            slot.shut_send = false;
            slot.shut_recv = false;
            if (slot.chose_port) {
                io.vtable.netClose(io.userdata, &.{.{ .handle = slot.handle, .address = slot.local }});
                slot.kind = .fresh;
                slot.stale_port = true;
            }
        },
        // Linux records the shutdown on any other socket, and fails it
        // with `ENOTCONN` when the socket is not connected; a read then
        // returns 0 at once (`inet_shutdown` does so to wake pollers).
        .dgram, .fresh, .bound => {
            defer s.wakeNetwork();
            if (slot.connect_failed) slot.disconnecting = true;
            if (h != .recv) slot.shut_send = true;
            if (h != .send) slot.shut_recv = true;
            if (slot.peer == null) return fail(.NOTCONN);
        },
        .free => unreachable,
    }
    return 0;
}

fn close(s: *Sim, fd: i32) u64 {
    const index = indexOf(fd).?;
    const slot = &slots[index];
    const n: usize = @intCast(fd - fd_base);
    if (n >= slots_max) aliases[n - slots_max] = null else slot.primary_closed = true;
    if (!slot.primary_closed or aliased(index)) {
        // Another number keeps the socket. This one leaves the epoll sets.
        sysfd.forget(fd);
        s.wakeNetwork();
        return 0;
    }
    switch (slot.kind) {
        .bound, .listening, .stream, .dgram => {
            const io = s.io();
            const sock = [_]ionet.Socket{.{ .handle = slot.handle, .address = slot.local }};
            io.vtable.netClose(io.userdata, &sock);
        },
        else => {},
    }
    slot.* = .{};
    // It leaves every epoll set, and a waiter there looks again.
    sysfd.forget(fd);
    s.wakeNetwork();
    return 0;
}

/// Datagrams a read would take now: those that arrived before `connect`,
/// then only the peer's.
fn readable(s: *Sim, slot: *const Slot) u32 {
    const all = s.datagramsArrived(slot.handle);
    const peer = slot.peer orelse slot.former orelse return all;
    if (slot.unfiltered > 0 and all > 0) return all;
    return s.datagramsArrivedFrom(slot.handle, peer, slot.peer == null);
}

/// What a reset reads as: `EPIPE` after the peer's FIN, else `ECONNRESET`.
fn resetErrno(s: *Sim, slot: *const Slot) E {
    return if (s.streamResetIsPipe(slot.handle)) .PIPE else .CONNRESET;
}

/// A stream reset by its peer, reported or not: Linux counts it closed.
fn resetOf(s: *Sim, slot: *const Slot) bool {
    return slot.kind == .stream and (slot.reset_reported or s.streamReset(slot.handle));
}

/// The timeouts; any other option is accepted and changes nothing.
const ipproto_ip = 0;
const ip_pktinfo = 8;
const ipproto_ipv6 = 41;
const ipv6_v6only = 26;
const ipv6_recvpktinfo = 49;
const ipv6_pktinfo = 50;

fn setsockopt(s: *Sim, slot: *Slot, level: u64, name: u64, value_ptr: u64, len: u64) u64 {
    if (level == ipproto_ip and name == ip_pktinfo) {
        // As Linux's `do_ip_setsockopt`: the length is an `int`; an `int`
        // is read, or a byte, or (a length of 0) nothing, which is 0.
        const n: i32 = @bitCast(@as(u32, @truncate(len)));
        if (n < 0) return fail(.INVAL);
        if (n > 0 and value_ptr == 0) return fail(.FAULT);
        const before = slot.pktinfo or slot.pktinfo6;
        slot.pktinfo = if (n >= 4) @as(*align(1) const i32, @ptrFromInt(value_ptr)).* != 0 else if (n >= 1) @as(*const u8, @ptrFromInt(value_ptr)).* != 0 else false;
        if (slot.kind == .dgram and before != (slot.pktinfo or slot.pktinfo6)) s.infoChanges(slot.handle, before);
        return 0;
    }
    if (slot.v6 and level == ipproto_ipv6 and (name == ipv6_v6only or name == ipv6_recvpktinfo)) {
        // `do_ipv6_setsockopt`: the value (0 for a null one) before the
        // option's own look at the length.
        const n: i32 = @bitCast(@as(u32, @truncate(len)));
        const on = value_ptr != 0 and n >= 4 and @as(*align(1) const i32, @ptrFromInt(value_ptr)).* != 0;
        if (name == ipv6_recvpktinfo) {
            if (n < 4) return fail(.INVAL);
            const before = slot.pktinfo or slot.pktinfo6;
            slot.pktinfo6 = on;
            if (slot.kind == .dgram and before != (slot.pktinfo or slot.pktinfo6)) s.infoChanges(slot.handle, before);
            return 0;
        }
        // Not once it has a port.
        const portless = slot.kind == .dgram and slot.local.getPort() == 0;
        const has_port = (slot.kind != .fresh and !portless) or slot.connecting or (slot.connect_failed and !slot.stale_port);
        if (n < 4 or has_port) return fail(.INVAL);
        slot.v6_only = on;
        return 0;
    }
    const which = sysfd.timeoutOption(level, name) orelse return 0;
    const timeout = switch (sysfd.readTimeout(value_ptr, len)) {
        .set => |t| t,
        .err => |e| return fail(e),
    };
    switch (which) {
        .recv => slot.recv_timeout = timeout,
        .send => slot.send_timeout = timeout,
    }
    return 0;
}

/// Waits until `ready`, for a call on a socket with a timeout: null once
/// ready, or once the socket changed under the wait (a listener's
/// `shutdown`), for the call to find out what that means; `EAGAIN` if
/// `deadline` came first, Linux's answer to a timeout; or the error that
/// ended the wait.
fn waitReady(s: *Sim, slot: *Slot, deadline: u64, comptime ready: fn (*Sim, *Slot) bool) ?E {
    const kind = slot.kind;
    while (!ready(s, slot)) {
        if (s.now_ns >= deadline) return .AGAIN;
        const gen = slot.gen;
        s.waitNetwork(sysfd.earliest(s.net.nextEventAfter(s.now_ns), deadline)) catch return .INTR;
        if (slot.gen != gen) return .BADF;
        if (slot.kind != kind) return null;
    }
    return null;
}

fn streamReadable(s: *Sim, slot: *Slot) bool {
    return s.streamReadable(slot.handle);
}

fn streamWritable(s: *Sim, slot: *Slot) bool {
    return s.streamWritable(slot.handle);
}

fn listenerReady(s: *Sim, slot: *Slot) bool {
    return s.listenerReady(slot.handle);
}

fn getsockopt(s: *Sim, slot: *Slot, level: u64, name: u64, value_ptr: u64, len_ptr: u64) u64 {
    if (sysfd.timeoutOption(level, name)) |which| return sysfd.writeTimeout(switch (which) {
        .recv => slot.recv_timeout,
        .send => slot.send_timeout,
    }, value_ptr, len_ptr);
    if (value_ptr == 0 or len_ptr == 0) return fail(.FAULT);
    const len: *align(1) u32 = @ptrFromInt(len_ptr);
    // An IP option's small value in a buffer shorter than an `int`: one
    // byte (`do_ip_getsockopt`).
    if (level == ipproto_ip and name == ip_pktinfo and len.* > 0 and len.* < 4) {
        @as(*u8, @ptrFromInt(value_ptr)).* = @intFromBool(slot.pktinfo);
        len.* = 1;
        return 0;
    }
    if (len.* < 4) return fail(.INVAL);
    const sol_socket = 1;
    const value: u32 = if (level == sol_socket and name == 3) // SO_TYPE
        (if (slot.mode == .stream) sock_stream else sock_dgram)
    else if (level == ipproto_ip and name == ip_pktinfo)
        @intFromBool(slot.pktinfo)
    else if (slot.v6 and level == ipproto_ipv6 and name == ipv6_v6only)
        @intFromBool(slot.v6_only)
    else if (slot.v6 and level == ipproto_ipv6 and name == ipv6_recvpktinfo)
        @intFromBool(slot.pktinfo6)
    else if (level == sol_socket and name == 38) // SO_PROTOCOL
        (if (slot.mode == .stream) 6 else 17)
    else if (level == sol_socket and name == 39) // SO_DOMAIN
        (if (slot.v6) af_inet6 else af_inet)
    else if (level == sol_socket and name == 4) blk: { // SO_ERROR, cleared
        // A reset not yet reported is reported here, once.
        if (slot.kind == .stream and !slot.reset_reported and s.streamReset(slot.handle)) {
            slot.reset_reported = true;
            s.streamFaultReported(slot.handle);
            break :blk @backingInt(resetErrno(s, slot));
        }
        const e = slot.pending orelse break :blk 0;
        slot.pending = null;
        break :blk @backingInt(e);
    } else 0; // every other option
    @as(*align(1) u32, @ptrFromInt(value_ptr)).* = value;
    len.* = 4;
    return 0;
}

fn fcntl(slot: *Slot, cmd: u32, arg: u64) ?u64 {
    return switch (cmd) {
        1 => 0, // F_GETFD
        2 => 0, // F_SETFD
        3 => if (slot.nonblock) 2 | o_nonblock else 2, // F_GETFL: O_RDWR
        4 => blk: { // F_SETFL: only O_NONBLOCK changes anything
            slot.nonblock = arg & o_nonblock != 0;
            break :blk 0;
        },
        else => null,
    };
}

// --- poll ---------------------------------------------------------------------

pub const pollin = 0x1;
pub const pollout = 0x4;
pub const pollerr = 0x8;
pub const pollhup = 0x10;
pub const pollnval = 0x20;
const pollrdnorm = 0x40;
const pollwrnorm = 0x100;
const pollwrband = 0x200;
const pollrdhup = 0x2000;

/// The events a socket descriptor has, as Linux's `tcp_poll` and
/// `datagram_poll` compute them (before the caller's mask).
pub fn pollMask(s: *Sim, fd: i32) u16 {
    const slot = slotOf(fd) orelse return pollnval;
    const in: u16 = pollin | pollrdnorm;
    const out: u16 = pollout | pollwrnorm;
    var m: u16 = 0;
    switch (slot.kind) {
        .free => unreachable,
        .listening => if (s.listenerReady(slot.handle)) {
            m |= in;
        },
        .fresh, .bound => if (slot.mode == .stream) {
            // An attempt going on (`SYN_SENT`): nothing yet.
            if (slot.connecting) return 0;
            // A closed TCP socket: hung up, and writable.
            m |= pollhup | out;
            // A failed non-blocking attempt left it shut down both ways.
            if (slot.shut_recv or slot.connect_failed) m |= in | pollrdhup;
            if (slot.pending != null) m |= pollerr;
        } else {
            m |= out | pollwrband;
            if (slot.shut_recv) m |= in | pollrdhup;
            if (slot.shut_recv and slot.shut_send) m |= pollhup;
        },
        .stream => if (resetOf(s, slot)) {
            // Reset: closed, shut down both ways; the error until taken.
            m |= pollhup | in | pollrdhup | out;
            if (!slot.reset_reported) m |= pollerr;
        } else {
            if (slot.pending != null) m |= pollerr | in; // kept by `keepError`
            const rcv_shut = slot.shut_recv or s.streamResetIsPipe(slot.handle);
            if (rcv_shut) m |= in | pollrdhup;
            if (rcv_shut and slot.shut_send) m |= pollhup;
            if (s.streamReadable(slot.handle)) m |= in;
            if (slot.shut_send or s.streamWritable(slot.handle)) m |= out;
        },
        .dgram => {
            m |= out | pollwrband;
            if (readable(s, slot) > 0) m |= in;
            if (slot.pending != null) m |= pollerr;
            if (slot.shut_recv) m |= in | pollrdhup;
            if (slot.shut_recv and slot.shut_send) m |= pollhup;
        },
    }
    return m;
}
