//! Fault plans (plan §5.2): targeted one-shot faults, probabilistic faults,
//! swarm masks, and conversion of an injected error into an operation's
//! error set.

const std = @import("std");
const decide = @import("decide.zig");
const Ppm = decide.Ppm;

pub const OpKind = enum(u8) { open, read, write, sync, metadata, any, connect, accept, net_read, net_write };

pub const FaultClass = enum(u8) {
    io_error,
    short_io,
    latency,
    spurious_wakeup,
    oom,
    torn_write,
    metadata_loss,
    net_reset,
    clock_drift,
    datagram_loss,
    /// `no_space_ppm` and `fd_quota_ppm` (revision 189). Drawn only in a
    /// check that sets one of them, so that others' runs stay what they
    /// were.
    resource,
    /// `disk_lost_ppm`, `disk_misplaced_ppm`, `disk_flip_ppm` and
    /// `read_flip_ppm` (revision 205). Drawn as `resource` is.
    disk_damage,
};

pub const class_count = @typeInfo(FaultClass).@"enum".field_names.len;

pub const FaultOptions = struct {
    /// Probability that an eligible file operation fails with an I/O error.
    io_error_ppm: Ppm = 0,
    /// Probability that a read or write transfers fewer bytes than asked.
    short_io_ppm: Ppm = 200_000,
    /// Probability that `env.allocator` returns `error.OutOfMemory`.
    oom_ppm: Ppm = 0,
    /// Probability that a futex wait returns without a wake.
    spurious_wakeup_ppm: Ppm = 50_000,
    /// Modeled latency per file operation; both zero disables latency.
    io_latency_min_ns: u64 = 1_000,
    io_latency_max_ns: u64 = 100_000,
    /// On power loss, allow unsynced sectors to tear (otherwise all-or-nothing per file).
    torn_writes: bool = true,
    /// On power loss, allow uncommitted metadata operations to be lost.
    metadata_loss: bool = true,
    /// Probability that a stream read or write finds its connection reset.
    net_reset_ppm: Ppm = 0,
    /// Per-node monotonic clock drift is drawn from `[-max, +max]` ppm.
    clock_drift_ppm_max: u32 = 0,
    /// Probability that a datagram is lost, and that it is delivered twice.
    datagram_loss_ppm: Ppm = 20_000,
    datagram_duplicate_ppm: Ppm = 5_000,
    /// Probability that a datagram not lost is sent with its bytes changed
    /// (swarm class `datagram_loss`, as loss and duplication): one bit
    /// flipped, one byte replaced, or a run of up to eight bytes replaced,
    /// at a drawn place. A UDP checksum (16 bits, and optional over IPv4)
    /// misses some of what a real link does, and an attacker on the path
    /// recomputes it. Off by default: code that trusts the checksum, as
    /// most may, would fail. Turn it on for a protocol that must check or
    /// authenticate its packets (QUIC, DTLS, a consensus protocol's
    /// messages). Datagrams only; a stream's bytes are the transport's to
    /// keep whole.
    datagram_corrupt_ppm: Ppm = 0,
    /// Probability that a write to a file, a clone into one, or making a
    /// name that is not there (a file, a directory, a symbolic or hard
    /// link; an atomic create always; a rename of something that is
    /// there to a name that is not) fails with
    /// `NoSpaceLeft` (`ENOSPC`), nothing written, made or moved, as on a
    /// disk that is full (swarm class `resource`; revision 189, names
    /// since 190, renames since 191; an atomic create put in place under
    /// a new name is a rename, and draws again there). Not a delete. For a disk that fills as the code
    /// writes, and has room again when it deletes, see
    /// `Env.setResourceLimits`.
    no_space_ppm: Ppm = 0,
    /// Probability that opening or creating a file, opening a directory
    /// (`openDir`, and `createDirPathOpen` once its directories are
    /// made), accepting a connection or connecting fails with
    /// `ProcessFdQuotaExceeded` (`EMFILE`), as in a process at its limit
    /// of open files (swarm class `resource`).
    fd_quota_ppm: Ppm = 0,
    /// What a disk does without saying so (swarm class `disk_damage`;
    /// revision 205, experimental: docs/stability.md). No operation fails;
    /// the bytes read back are not those written. Off by default: only
    /// code that checks what it reads (checksums, page numbers, replicas)
    /// can pass with them on.
    ///
    /// The first three are chances for each `sync` of a file with changed
    /// pages (4 KiB each) that one of those pages does not reach its place
    /// though the `sync` succeeds. The page cache forgets the page as it
    /// is written, so that reads see at once what is on the disk; a real
    /// one may keep it for a while. A file never synced is not touched.
    ///
    /// Lost: the page keeps what it held at the file's last `sync`.
    disk_lost_ppm: Ppm = 0,
    /// Misplaced: the page is written over another page of the file, and
    /// its own place keeps what it held. In a file of one page it lands
    /// outside the file: lost.
    disk_misplaced_ppm: Ppm = 0,
    /// Flipped: the page is written with one bit changed.
    disk_flip_ppm: Ppm = 0,
    /// Probability that a read of a file returns its bytes with one bit
    /// changed. The file is unharmed: reading again may give them right.
    read_flip_ppm: Ppm = 0,

    pub fn damagesDisk(o: *const FaultOptions) bool {
        return o.disk_lost_ppm != 0 or o.disk_misplaced_ppm != 0 or o.disk_flip_ppm != 0 or o.read_flip_ppm != 0;
    }
};

pub const Targeted = struct {
    op: OpKind,
    remaining_successes: u32,
    err: anyerror,
};

pub const targeted_max = 16;

pub const Plan = struct {
    options: FaultOptions,
    /// Classes enabled for this iteration (swarm testing).
    enabled: [class_count]bool,
    targeted: [targeted_max]?Targeted,

    pub fn init(options: FaultOptions) Plan {
        return .{
            .options = options,
            .enabled = @splat(true),
            .targeted = @splat(null),
        };
    }

    /// Draws a swarm mask: each class is disabled independently with p = 1/2.
    pub fn drawSwarm(p: *Plan, d: *decide.Decider) void {
        for (&p.enabled, 0..) |*e, i| {
            // No draw for a class with nothing to turn off: a check that
            // sets neither rate runs as it did before the class was.
            if (i == @backingInt(FaultClass.resource) and p.options.no_space_ppm == 0 and p.options.fd_quota_ppm == 0) continue;
            if (i == @backingInt(FaultClass.disk_damage) and !p.options.damagesDisk()) continue;
            d.detail = @intCast(i);
            e.* = d.boolean(.swarm);
        }
        d.detail = 0;
    }

    pub fn isEnabled(p: *const Plan, class: FaultClass) bool {
        return p.enabled[@backingInt(class)];
    }

    pub fn addTargeted(p: *Plan, t: Targeted) void {
        for (&p.targeted) |*slot| {
            if (slot.* == null) {
                slot.* = t;
                return;
            }
        }
        @panic("tardis: too many pending targeted faults (max 16)");
    }

    pub fn hasTargeted(p: *const Plan) bool {
        for (p.targeted) |slot| if (slot != null) return true;
        return false;
    }

    pub fn clearTargeted(p: *Plan) void {
        p.targeted = @splat(null);
    }

    /// Called once per eligible operation. Returns an error to inject, if any.
    pub fn takeTargeted(p: *Plan, op: OpKind) ?anyerror {
        for (&p.targeted) |*slot| {
            const t = &(slot.* orelse continue);
            if (t.op != op and t.op != .any) continue;
            if (t.remaining_successes == 0) {
                const err = t.err;
                slot.* = null;
                return err;
            }
            t.remaining_successes -= 1;
        }
        return null;
    }
};

/// Converts `err` into a member of error set `E`. Falls back to `InputOutput`,
/// then `Unexpected`, then the first member of `E`.
pub fn castError(comptime E: type, err: anyerror) E {
    const names = comptime @typeInfo(E).error_set.error_names orelse @compileError("castError needs a concrete error set");
    inline for (names) |name| {
        if (err == @field(anyerror, name)) return @field(E, name);
    }
    if (comptime hasError(E, "InputOutput")) return @field(E, "InputOutput");
    if (comptime hasError(E, "Unexpected")) return @field(E, "Unexpected");
    return @field(E, names[0]);
}

pub fn hasError(comptime E: type, comptime name: []const u8) bool {
    const names = @typeInfo(E).error_set.error_names orelse return false;
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

test "targeted fault fires after N successes" {
    var p = Plan.init(.{});
    p.addTargeted(.{ .op = .write, .remaining_successes = 2, .err = error.NoSpaceLeft });
    try std.testing.expect(p.takeTargeted(.read) == null);
    try std.testing.expect(p.takeTargeted(.write) == null);
    try std.testing.expect(p.takeTargeted(.write) == null);
    try std.testing.expect(p.takeTargeted(.write).? == error.NoSpaceLeft);
    try std.testing.expect(p.takeTargeted(.write) == null);
}

test "the resource class is drawn only when one of its rates is set" {
    // With neither set, the swarm draws what it drew before the class
    // was there: the next draw of the stream is still to come.
    var a = decide.Decider.init(99);
    var b = decide.Decider.init(99);
    var off = Plan.init(.{});
    var on = Plan.init(.{ .no_space_ppm = 1 });
    off.drawSwarm(&a);
    on.drawSwarm(&b);
    const resource = @backingInt(FaultClass.resource);
    try std.testing.expectEqualSlices(bool, off.enabled[0..resource], on.enabled[0..resource]);
    try std.testing.expect(off.enabled[resource]);
    try std.testing.expectEqual(a.boolean(.swarm), on.enabled[resource]);
}

test "the disk_damage class is drawn only when one of its rates is set" {
    var a = decide.Decider.init(99);
    var b = decide.Decider.init(99);
    var off = Plan.init(.{});
    var on = Plan.init(.{ .read_flip_ppm = 1 });
    off.drawSwarm(&a);
    on.drawSwarm(&b);
    const class = @backingInt(FaultClass.disk_damage);
    try std.testing.expect(off.enabled[class]);
    try std.testing.expectEqual(a.boolean(.swarm), on.enabled[class]);
}

test "castError" {
    const E = error{ NoSpaceLeft, InputOutput };
    try std.testing.expectEqual(E.NoSpaceLeft, castError(E, error.NoSpaceLeft));
    try std.testing.expectEqual(E.InputOutput, castError(E, error.AccessDenied));
    const F = error{ Foo, Unexpected };
    try std.testing.expectEqual(F.Unexpected, castError(F, error.AccessDenied));
}
