//! Rules on the operations the code under test makes (plan4.md R0, R1;
//! revision 177). Experimental (docs/stability.md).
//!
//! A rule names an operation kind (`Kind`), optionally a path pattern and
//! a node, and an action: fail the operation with an error, delay it, or
//! (a read or a write) make it short. Each action has its point in the
//! operation: a delay before the operation looks its file up (so the wait
//! never holds a handle another task or a crash may drop), a failure where
//! the simulator's own faults are drawn, a short transfer where the bytes
//! are moved (counted for a transfer of more than one byte asked for,
//! whatever it then moves). At its point, every rule of that action that matches the
//! operation counts it, and the first one that is due acts (`skip` matches
//! first, then at most `times`, 0 for no limit); an operation that ends
//! before a point (a failure, a crash) is not counted there. A due rule
//! with a chance (`Count.chance_ppm`) that draws not to act leaves the turn
//! to the next due rule.
//!
//! Paths are the operation's, from the node's root, and are matched with
//! the persona's case rule (ASCII case folding where the persona ignores
//! case). They are compared as written: Unicode normalization, the names a
//! Windows persona strips (a trailing dot or space), 8.3 short names and
//! symbolic links on the way are not resolved, and a path longer than 512
//! bytes matches no path pattern. A rename, and a hard link from a path,
//! match by either path (a link from an open file by its new path). The emulator's own operations inside one system call (the
//! open behind `truncate(path)`, the truncation of `O_TRUNC`, the sync of
//! `O_SYNC`, a Unix-domain socket's file) match no rule. For reads, writes, syncs
//! and set-length, which name a handle and no path, the path is the one
//! the file was opened by: rules are matched against it when it is
//! opened, so a rule registered after a file was opened does not reach
//! that file's handle by path (a rule with no path does). A rename of an
//! open file keeps what its handle matched.
//!
//! Network operations (revision 179) are matched by the peer's node and a
//! port (`Match`), and a host name lookup by the name; a field the kind
//! never has is refused at registration. A send or receive is matched
//! once, when it begins: a delay comes before it first tries, a failure
//! where the simulator's own faults are drawn, a short transfer (streams
//! only) at its first try with more than one byte to move and data (not an
//! end or a reset) or room for it, counted then. A send or receive in a batch of several
//! (`Io.Batch`) is not made short. In system-call mode a program's call is
//! matched once too, however many operations it takes (a blocking send
//! until all is sent, `MSG_WAITALL`), so a blocking send made short still
//! sends everything, as Linux's does. A delay inside a non-blocking call
//! waits there: what was ready when the call began may be taken by another
//! task meanwhile. Unix-domain sockets and pipes are not network
//! operations here.
//!
//! Expectations (revision 182) share the table: an entry that never acts,
//! and counts the operations it matches that succeed (`Expect`). They are
//! matched as rules are, at the same points and with the same paths, and
//! counted when the operation returns without an error.
//!
//! Tasks of the harness (chaos's nemesis) are never matched. A rule draws
//! only for its chance, on a stream of its own (`decide.Stream.rule`),
//! keyed by the rule, the task and how many times that rule drew in that
//! task, so a run with rules replays and shrinks as any other, and adding
//! or removing a rule of another action, or one that never acts before
//! it, does not change its draws (a rule of the same action that acts
//! first takes operations it would have drawn for). Rules are cleared at
//! the end of every run, and those marked `until_reboot` at a crash.

const std = @import("std");
const decide = @import("decide.zig");

/// The kinds of operation a rule can name. Finer than `fault.OpKind`:
/// each is set where the operation is made.
pub const Kind = enum(u8) {
    /// Opening an existing file (`Dir.openFile`; `open` without `O_CREAT`).
    open,
    /// Creating, or opening for creation, a file (`createFile`,
    /// `createFileAtomic`).
    create,
    open_dir,
    /// `statFile` and `access`.
    stat,
    read,
    write,
    set_length,
    sync,
    mkdir,
    /// Deleting a file or a directory.
    delete,
    rename,
    /// Hard and symbolic links.
    link,
    /// Setting permissions on a path.
    chmod,
    /// Network operations (revision 179): opening a stream connection,
    connect,
    /// taking one from a listener,
    accept,
    /// sending on a stream or a datagram socket,
    send,
    /// receiving on one,
    recv,
    /// and looking a host name up.
    lookup,
    /// Hard links only (revision 187): a `.link` rule also reaches
    /// symbolic links, so it cannot fail with an error only a hard link
    /// has (`CrossDevice`, `OperationUnsupported`). A hard link is matched
    /// by its `.link` rules first, then by these.
    hard_link,
    /// Cloning a file's contents into another (`tardis.cloneFile`;
    /// `ioctl(FICLONE)`), matched by the path the destination was opened
    /// by.
    clone,
    /// Starting a child process (`std.process.spawn` and `run`; revision
    /// 187), matched by the command, `argv[0]`, as a path from the root:
    /// "git" matches a spawn of `git`, "**/git" one of `/usr/bin/git` too.
    spawn,

    /// Kinds that name a handle, and are matched by the path it was opened by.
    pub fn onHandle(k: Kind) bool {
        return switch (k) {
            .read, .write, .set_length, .sync, .clone => true,
            else => false,
        };
    }

    /// Kinds of file operation (the others are network operations).
    pub fn onFile(k: Kind) bool {
        return @backingInt(k) < @backingInt(Kind.connect) or k == .hard_link or k == .clone or k == .spawn;
    }
};

pub const Match = struct {
    /// A pattern for the path from the node's root: `*` and `?` within one
    /// component, `**` for any number of components. A pattern without a
    /// leading `/` is taken from the root too. Null: any path. File kinds.
    path: ?[]const u8 = null,
    /// Only on this node (the one making the operation). Null: any node.
    node: ?u8 = null,
    /// Network kinds (revision 179): only with a peer on this node (the
    /// node a connection goes to or comes from, or a datagram is sent to;
    /// on loopback, this node). A datagram receive knows no peer before it
    /// completes and is not matched by one; an accept may not name one.
    peer_node: ?u8 = null,
    /// Network kinds: only on this port: the peer's for a connect, and a
    /// stream's send and receive; the destination's for a datagram send;
    /// this end's for an accept (the listener's) and a datagram receive.
    port: ?u16 = null,
    /// `.lookup`: a pattern for the host name looked up (`*` and `?`, case
    /// ignored).
    host: ?[]const u8 = null,
};

pub const Count = struct {
    /// Matches to let through first.
    skip: u32 = 0,
    /// Times to act after them; 0: every time.
    times: u32 = 0,
    /// Forgotten at the next crash (`crashAndReboot`, or any node's crash).
    until_reboot: bool = false,
    /// When due, act only with this chance, in parts per million, drawn
    /// from the run's seed (revision 178): a draw of the rule's own, keyed
    /// by the rule, the task, and the rule's draws in that task, so it
    /// replays and shrinks and `exhaustive` enumerates it, and another
    /// rule does not change it unless it is of the same action and acts
    /// first. Null: always.
    chance_ppm: ?u32 = null,
};

/// What a disk does to a page without saying so (`Calls.damage`;
/// `FaultOptions.disk_lost_ppm` and the two after it). Experimental
/// (docs/stability.md).
pub const Damage = enum(u8) {
    /// The page keeps what it held at the file's last `sync`.
    lost,
    /// The page is written over another page of the file.
    misplaced,
    /// The page is written with one bit changed.
    flipped,
};

pub const Action = union(enum) {
    fail: anyerror,
    delay_ns: u64,
    /// A read or write moves half the bytes asked for, at least one
    /// (revision 178).
    short,
    /// A file's `sync` puts a page wrong on the disk (`Calls.damage`), or
    /// a read returns a changed bit (`Calls.flip`); revision 205.
    damage: Damage,
    /// Never acts: counts (revision 182).
    expect: Expect,
};

/// An expectation on the operations an entry matches (revision 182): of
/// those that succeed, how many there may be, and what must come before
/// each.
pub const Expect = struct {
    at_least: u32 = 0,
    at_most: u32 = std.math.maxInt(u32),
    /// The entry whose operations must have succeeded before each of
    /// these (`none`: no order).
    after: u8 = none,
    /// One of them since the previous one of these, not one at all.
    each: bool = false,
    /// Counts start again at a crash; the order too.
    per_boot: bool = false,
    /// Only counts, for another entry's `after`.
    witness: bool = false,

    pub const none: u8 = 0xff;
};

pub const rules_max = 32;
pub const path_max = 255;

pub const Rule = struct {
    kind: Kind,
    node: ?u8,
    peer_node: ?u8 = null,
    port: ?u16 = null,
    path_buf: [path_max]u8 = undefined,
    path_len: u8 = 0,
    has_path: bool,
    action: Action,
    count: Count,
    /// Operations it matched, and times it acted (an expectation:
    /// operations it counted).
    matched: u32 = 0,
    acted: u32 = 0,
    /// An expectation with an order: its `after` entry's count when it
    /// last counted.
    seen: u32 = 0,
    /// Forgotten at a crash (`until_reboot`). Kept in its place: an open
    /// handle's bits name rules by their index.
    dead: bool = false,
    /// What the rule's draws are keyed by: everything that defines it, and
    /// how many rules defined alike came before it; not its place in the
    /// table.
    id: u64 = 0,
    alike: u64 = 0,

    pub fn path(r: *const Rule) []const u8 {
        return r.path_buf[0..r.path_len];
    }

    fn due(r: *const Rule) bool {
        return r.matched > r.count.skip and (r.count.times == 0 or r.acted < r.count.times);
    }
};

pub const Table = struct {
    rules: [rules_max]Rule = undefined,
    len: u8 = 0,
    /// Bit k: some rule names kind k.
    kinds: u32 = 0,
    /// Entries that are expectations (revision 182).
    expects: u8 = 0,
    /// Some rule damages (`Action.damage`).
    damages: bool = false,

    pub fn add(t: *Table, kind: Kind, m: Match, action: Action, count: Count) u8 {
        if (t.len == rules_max) @panic("tardis: more than 32 rules and expectations in one run (env.calls(); an expectation with .after takes two; rules forgotten at a crash count)");
        var r: Rule = .{ .kind = kind, .node = m.node, .peer_node = m.peer_node, .port = m.port, .has_path = (m.path orelse m.host) != null, .action = action, .count = count };
        if (m.path orelse m.host) |p| {
            if (p.len > path_max) @panic("tardis: a rule's path pattern is longer than 255 bytes");
            @memcpy(r.path_buf[0..p.len], p);
            r.path_len = @intCast(p.len);
        }
        var h = std.hash.Wyhash.init(0x5275_6c65);
        h.update(&.{ @backingInt(kind), if (m.node) |n| n +% 1 else 0, @backingInt(std.meta.activeTag(action)), @intFromBool(r.has_path), @intFromBool(count.until_reboot) });
        h.update(std.mem.asBytes(&[_]u64{ count.skip, count.times, if (count.chance_ppm) |p| @as(u64, p) + 1 else 0 }));
        // Only when given, so that a file rule's id is revision 178's.
        if (m.peer_node != null or m.port != null)
            h.update(std.mem.asBytes(&[_]u64{ if (m.peer_node) |n| @as(u64, n) + 1 else 0, if (m.port) |p| @as(u64, p) + 1 else 0 }));
        switch (action) {
            .fail => |e| {
                const name = @errorName(e);
                h.update(std.mem.asBytes(&name.len));
                h.update(name);
            },
            .delay_ns => |ns| h.update(std.mem.asBytes(&ns)),
            .short => {},
            .damage => |d| h.update(&.{@backingInt(d)}),
            .expect => |e| h.update(std.mem.asBytes(&[_]u64{ e.at_least, e.at_most, e.after, @intFromBool(e.each), @intFromBool(e.per_boot), @intFromBool(e.witness) })),
        }
        h.update(r.path());
        const alike = h.final();
        // Rules defined alike are told apart by their order among
        // themselves, which adding a rule defined otherwise does not change.
        var before: u64 = 0;
        for (t.rules[0..t.len]) |*o| {
            if (o.alike == alike) before += 1;
        }
        r.alike = alike;
        r.id = decide.mix(alike, before);
        const index = t.len;
        t.rules[index] = r;
        t.len += 1;
        t.kinds |= @as(u32, 1) << @intCast(@backingInt(kind));
        if (action == .expect) t.expects += 1;
        if (action == .damage) t.damages = true;
        return index;
    }

    pub fn clear(t: *Table) void {
        t.len = 0;
        t.kinds = 0;
        t.expects = 0;
        t.damages = false;
    }

    /// Forgets the rules marked `until_reboot`. Every rule keeps its index,
    /// which handles still open on another node name it by. Per-boot
    /// expectations start again: those on `node` (null: every node
    /// crashed), and those on no node; each with its `after`, whatever
    /// node that names.
    pub fn reboot(t: *Table, node: ?u8) void {
        t.kinds = 0;
        for (t.rules[0..t.len]) |*r| {
            if (r.count.until_reboot) r.dead = true;
            if (!r.dead) t.kinds |= @as(u32, 1) << @intCast(@backingInt(r.kind));
            if (r.action != .expect) continue;
            const e = r.action.expect;
            if (!e.per_boot or e.witness) continue;
            const crashed = if (node) |n| (r.node == null or r.node.? == n) else true;
            if (!crashed) continue;
            r.acted = 0;
            r.seen = 0;
            if (e.after != Expect.none) t.rules[e.after].acted = 0;
        }
    }

    /// Some rule of a handle kind names a path: opens must be matched.
    pub fn anyHandlePath(t: *const Table) bool {
        for (t.rules[0..t.len]) |*r| {
            if (!r.dead and r.kind.onHandle() and r.has_path) return true;
        }
        return false;
    }

    pub fn names(t: *const Table, kind: Kind) bool {
        return t.kinds & (@as(u32, 1) << @intCast(@backingInt(kind))) != 0;
    }

    /// The rules of a handle kind whose path matches `p`, as bits, for the
    /// handle opened by that path.
    pub fn handleBits(t: *const Table, p: []const u8, fold: bool) u32 {
        var bits: u32 = 0;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.dead or !r.kind.onHandle() or !r.has_path) continue;
            if (globMatch(r.path(), p, fold)) bits |= @as(u32, 1) << @intCast(i);
        }
        return bits;
    }

    pub const Op = struct {
        kind: Kind,
        node: u8,
        /// The operation's path, for path kinds (null when it could not be
        /// made, or none is needed).
        path: ?[]const u8 = null,
        /// A second path the operation names (a rename's destination).
        path2: ?[]const u8 = null,
        /// For handle kinds: the bits `handleBits` gave at open.
        handle_bits: u32 = 0,
        /// For network kinds, when known (see `Match`).
        peer_node: ?u8 = null,
        port: ?u16 = null,
        fold: bool = false,
        /// For handle kinds, while operations are recorded: `Handle.rec`.
        rec: u16 = Recorder.none,
    };

    /// Where a rule's chance is drawn: the decider, and the running task's
    /// count of draws per rule (`Sim.Task.rule_draws`).
    pub const Draw = struct { d: *decide.Decider, per_rule: *[rules_max]u32 };

    /// Counts `op` against every rule of its kind and phase that matches,
    /// and returns the action of the first that is due (and, with a
    /// chance, drew to act).
    fn matches(r: *const Rule, i: usize, op: Op) bool {
        if (r.dead or r.kind != op.kind) return false;
        if (r.node) |n| if (n != op.node) return false;
        if (r.peer_node) |n| if (op.peer_node == null or op.peer_node.? != n) return false;
        if (r.port) |p| if (op.port == null or op.port.? != p) return false;
        if (!r.has_path) return true;
        return if (op.kind.onHandle())
            op.handle_bits & (@as(u32, 1) << @intCast(i)) != 0
        else
            (if (op.path) |p| globMatch(r.path(), p, op.fold) else false) or
                (if (op.path2) |p| globMatch(r.path(), p, op.fold) else false);
    }

    pub fn take(t: *Table, op: Op, comptime phase: std.meta.Tag(Action), draw: ?Draw) ?Action {
        var acted: ?Action = null;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (std.meta.activeTag(r.action) != phase or !matches(r, i, op)) continue;
            r.matched +|= 1;
            if (acted == null and r.due()) {
                if (r.count.chance_ppm) |p| {
                    const dr = draw orelse continue;
                    const n = dr.per_rule[i];
                    dr.per_rule[i] = n +% 1;
                    if (!dr.d.chanceAt(.rule, decide.mix(r.id, n), @min(p, decide.ppm_one))) continue;
                }
                r.acted +|= 1;
                acted = r.action;
            }
        }
        return acted;
    }

    /// The expectations `op` matches, as bits, to count if it succeeds.
    pub fn expectBits(t: *const Table, op: Op) u32 {
        var bits: u32 = 0;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.action == .expect and matches(r, i, op)) bits |= @as(u32, 1) << @intCast(i);
        }
        return bits;
    }

    pub const Broken = struct {
        index: u8,
        why: enum { order, too_many, too_few },
        /// The count that broke it.
        count: u32,
    };

    /// An operation that succeeded, matched by the expectations `bits`:
    /// checks their order against what succeeded before it (an operation
    /// that matches an expectation and its `after` does not come before
    /// itself), then counts it. The first expectation it breaks.
    pub fn commit(t: *Table, bits: u32) ?Broken {
        var broken: ?Broken = null;
        var it = bits;
        while (it != 0) : (it &= it - 1) {
            const i = @ctz(it);
            const r = &t.rules[i];
            const e = r.action.expect;
            if (e.after == Expect.none) continue;
            const w = &t.rules[e.after];
            const ok = if (e.each) w.acted > r.seen else w.acted > 0;
            r.seen = w.acted;
            if (!ok and broken == null) broken = .{ .index = @intCast(i), .why = .order, .count = r.acted + 1 };
        }
        it = bits;
        while (it != 0) : (it &= it - 1) {
            const i = @ctz(it);
            const r = &t.rules[i];
            r.acted +|= 1;
            const e = r.action.expect;
            if (!e.witness and r.acted > e.at_most and broken == null) broken = .{ .index = @intCast(i), .why = .too_many, .count = r.acted };
        }
        return broken;
    }

    /// The run's end: the first expectation counted fewer times than it
    /// asks (per boot: in the last boot).
    pub fn endCheck(t: *const Table) ?Broken {
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.action != .expect) continue;
            const e = r.action.expect;
            if (!e.witness and r.acted < e.at_least) return .{ .index = @intCast(i), .why = .too_few, .count = r.acted };
        }
        return null;
    }

    /// `kind` and what an entry matches, for a report.
    pub fn describe(t: *const Table, i: u8, buf: []u8) []const u8 {
        const r = &t.rules[i];
        var w: std.Io.Writer = .fixed(buf);
        w.print(".{s}", .{@tagName(r.kind)}) catch return buf[0..w.end];
        if (r.has_path) w.print(" matching {s} \"{s}\"", .{ if (r.kind == .lookup) "host" else "path", r.path() }) catch return buf[0..w.end];
        if (r.node) |n| w.print(" on node {d}", .{n}) catch return buf[0..w.end];
        if (r.peer_node) |n| w.print(" with node {d}", .{n}) catch return buf[0..w.end];
        if (r.port) |p| w.print(" port {d}", .{p}) catch return buf[0..w.end];
        return buf[0..w.end];
    }
};

/// The operations a check's runs made, in groups, to write as
/// expectations a test can start from (`Options.record_calls`; plan4.md
/// R4, revision 184). It only counts: no draw, no trace event, no step
/// of the search depends on it.
pub const Recorder = struct {
    pub const max = 256;
    pub const none: u16 = 0xffff;
    /// The groups one operation counts in.
    pub const Pair = [2]u16;
    pub const nothing: Pair = .{ none, none };

    /// What one written line matches, exactly as an expectation with that
    /// match would: operations of one kind on one node, and of them
    /// - file kinds: those that name this path (a rename or a link names
    ///   two, and counts in the group of each; a handle's is the one it
    ///   was opened by), compared as the persona compares names;
    /// - `.lookup`: those of this host name;
    /// - network kinds: all of them (no peer, no port), or those with
    ///   this peer (a connect: and this port), or an accept on this port.
    pub const Group = struct {
        kind: Kind,
        node: u8,
        peer_node: ?u8 = null,
        port: ?u16 = null,
        has_path: bool = false,
        path_len: u8 = 0,
        path_buf: [path_max]u8 = undefined,
        /// This run's: those that passed their fail point (a send or a
        /// receive: those that completed), and those of them that
        /// succeeded.
        tried: u32 = 0,
        ok: u32 = 0,
        /// The runs kept: all tried, and the fewest and the most that
        /// succeeded in one.
        tried_all: u64 = 0,
        least: u32 = 0,
        most: u32 = 0,

        pub fn path(g: *const Group) ?[]const u8 {
            return if (g.has_path) g.path_buf[0..g.path_len] else null;
        }
    };

    groups: [max]Group = undefined,
    len: u16 = 0,
    /// Runs kept (`endRun`).
    runs: u32 = 0,
    /// Counts left out: the table was full, or the path was unknown or
    /// longer than 255 bytes.
    dropped: u64 = 0,
    /// Those of the run under way.
    dropped_run: u64 = 0,
    /// A run to record is under way.
    live: bool = false,
    /// A run failed: nothing more is recorded.
    stopped: bool = false,
    /// Directed exploration's sites come from it: groups are noted in every
    /// run, a failed one's too, though only those of runs before a failure
    /// are counted.
    directed: bool = false,

    fn isNet(k: Kind) bool {
        return switch (k) {
            .connect, .accept, .send, .recv => true,
            else => false,
        };
    }

    fn same(a: ?[]const u8, b: ?[]const u8, fold: bool) bool {
        if (a == null or b == null) return a == null and b == null;
        return if (fold) std.ascii.eqlIgnoreCase(a.?, b.?) else std.mem.eql(u8, a.?, b.?);
    }

    /// The group with this match, made if need be, counted as tried;
    /// `none` when it cannot be held.
    fn group(r: *Recorder, kind: Kind, node: u8, peer: ?u8, port: ?u16, p: ?[]const u8, fold: bool) u16 {
        for (r.groups[0..r.len], 0..) |*g, i| {
            if (g.kind == kind and g.node == node and g.peer_node == peer and g.port == port and same(g.path(), p, fold)) {
                g.tried += 1;
                return @intCast(i);
            }
        }
        if (r.len == max or (if (p) |x| x.len else 0) > path_max) {
            r.dropped_run += 1;
            return none;
        }
        const g = &r.groups[r.len];
        // A group first seen after a run without it: that run had none.
        g.* = .{ .kind = kind, .node = node, .peer_node = peer, .port = port, .tried = 1, .least = if (r.runs == 0) std.math.maxInt(u32) else 0 };
        if (p) |x| {
            // `x` may be another group's own bytes (a handle's path).
            std.mem.copyForwards(u8, g.path_buf[0..x.len], x);
            g.path_len = @intCast(x.len);
            g.has_path = true;
        }
        r.len += 1;
        return r.len - 1;
    }

    /// The groups of `op`, which passed its fail point.
    pub fn note(r: *Recorder, op: Table.Op) Pair {
        if (isNet(op.kind)) {
            const all = r.group(op.kind, op.node, null, null, null, false);
            const narrow = switch (op.kind) {
                .accept => if (op.port) |p| r.group(op.kind, op.node, null, p, null, false) else none,
                .connect => if (op.peer_node != null and op.port != null) r.group(op.kind, op.node, op.peer_node, op.port, null, false) else none,
                else => if (op.peer_node) |n| r.group(op.kind, op.node, n, null, null, false) else none,
            };
            return .{ all, narrow };
        }
        if (op.kind.onHandle()) {
            if (op.rec >= r.len) {
                r.dropped_run += 1;
                return nothing;
            }
            return .{ r.group(op.kind, op.node, null, null, r.groups[op.rec].path(), op.fold), none };
        }
        const p = op.path orelse {
            r.dropped_run += 1;
            return nothing;
        };
        const first = r.group(op.kind, op.node, null, null, p, op.fold);
        var second: u16 = none;
        if (op.path2) |p2| {
            if (!same(p, p2, op.fold)) second = r.group(op.kind, op.node, null, null, p2, op.fold);
        }
        return .{ first, second };
    }

    /// The groups of `op`, made if need be, not counted as tried: for
    /// directed exploration's sites, of an operation a rule failed or of a
    /// send or receive however it ended.
    pub fn noteUncounted(r: *Recorder, op: Table.Op) Pair {
        const pair = r.note(op);
        for (pair) |g| {
            if (g < r.len) r.groups[g].tried -= 1;
        }
        return pair;
    }

    /// The site of an operation with these groups: for a network one the
    /// narrow group (its peer or port) when there is one; null for none.
    pub fn site(r: *const Recorder, pair: Pair) ?u16 {
        if (pair[0] >= r.len) return null;
        if (isNet(r.groups[pair[0]].kind) and pair[1] < r.len) return pair[1];
        return pair[0];
    }

    /// An operation `note` gave `pair` for succeeded.
    pub fn succeeded(r: *Recorder, pair: Pair) void {
        for (pair) |g| {
            if (g < r.len) r.groups[g].ok += 1;
        }
    }

    /// A group of a file kind with this path on this node (the open that
    /// has just been noted), for the handle it gave.
    pub fn pathGroup(r: *const Recorder, node: u8, p: []const u8, fold: bool) u16 {
        for (r.groups[0..r.len], 0..) |*g, i| {
            if (g.node == node and g.kind != .lookup and g.has_path and same(g.path(), p, fold)) return @intCast(i);
        }
        return none;
    }

    /// The run ended. `keep`: its counts join the recording (a run that
    /// failed, or one made again to compare, does not).
    pub fn endRun(r: *Recorder, keep: bool) void {
        for (r.groups[0..r.len]) |*g| {
            if (keep) {
                g.tried_all += g.tried;
                g.least = @min(g.least, g.ok);
                g.most = @max(g.most, g.ok);
            }
            g.tried = 0;
            g.ok = 0;
        }
        if (keep) {
            r.runs += 1;
            r.dropped += r.dropped_run;
        }
        r.dropped_run = 0;
    }

    fn quoted(w: *std.Io.Writer, text: []const u8) !void {
        try w.writeByte('"');
        for (text) |c| switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            0x20, 0x21, 0x23...0x5b, 0x5d...0x7e => try w.writeByte(c),
            else => try w.print("\\x{x:0>2}", .{c}),
        };
        try w.writeByte('"');
    }

    /// The recording, as source text: a comment that says what it is,
    /// then one commented-out `expect` line for each group.
    pub fn print(r: *const Recorder, w: *std.Io.Writer, who: []const u8) !void {
        try w.print(
            \\// Operations recorded by TARDIS for {s}: {d} run{s} that passed.
            \\// A line expects what was seen: `at_least` and `at_most` are the fewest and
            \\// the most operations that succeeded in one run. Copy the lines a test should
            \\// hold to into its body, before the code under test, and edit them (one run
            \\// holds 32 rules and expectations). The same kind and match make a failure:
            \\//   env.calls().fail(.sync, .{{ .path = "/data/wal" }}, error.InputOutput, .{{}});
            \\
        , .{ who, r.runs, if (r.runs == 1) "" else "s" });
        if (r.stopped) try w.writeAll("// A run failed: it and the runs after it are not counted.\n");
        if (r.dropped != 0) try w.print("// {d} count(s) are left out: more than {d} lines, or a path unknown or over {d} bytes.\n", .{ r.dropped, max, path_max });
        var several = false;
        for (r.groups[0..r.len]) |*g| {
            if (g.node != r.groups[0].node) several = true;
        }
        for (r.groups[0..r.len]) |*g| {
            if (g.tried_all == 0) continue;
            try w.print("// env.calls().expect(.{s}, .{{", .{@tagName(g.kind)});
            var first = true;
            var pattern = false;
            if (g.path()) |p| {
                try w.print(" .{s} = ", .{if (g.kind == .lookup) "host" else "path"});
                try quoted(w, p);
                pattern = std.mem.indexOfAny(u8, p, "*?") != null;
                first = false;
            }
            if (several) {
                try w.print("{s} .node = {d}", .{ if (first) "" else ",", g.node });
                first = false;
            }
            if (g.peer_node) |n| {
                try w.print("{s} .peer_node = {d}", .{ if (first) "" else ",", n });
                first = false;
            }
            if (g.port) |n| {
                try w.print("{s} .port = {d}", .{ if (first) "" else ",", n });
                first = false;
            }
            try w.print("{s}}}, .{{ .at_least = {d}, .at_most = {d} }});", .{ if (first) "" else " ", g.least, g.most });
            // A send or a receive is only seen when it completes.
            if (g.kind != .send and g.kind != .recv) try w.print(" // tried {d} time{s} in all", .{ g.tried_all, if (g.tried_all == 1) "" else "s" });
            if (pattern) try w.writeAll(" // its * or ? is a pattern's here: it may match more");
            try w.writeByte('\n');
        }
    }
};

test "recorder: groups, the fewest and the most in one run, and the text (revision 184)" {
    const r = try std.testing.allocator.create(Recorder);
    defer std.testing.allocator.destroy(r);
    r.* = .{};
    // Run 1: a file created, written twice (once failing), and renamed.
    const c = r.note(.{ .kind = .create, .node = 0, .path = "/a" });
    r.succeeded(c);
    const h = r.pathGroup(0, "/a", false);
    try std.testing.expectEqual(c[0], h);
    r.succeeded(r.note(.{ .kind = .write, .node = 0, .rec = h }));
    _ = r.note(.{ .kind = .write, .node = 0, .rec = h });
    r.succeeded(r.note(.{ .kind = .rename, .node = 0, .path = "/a", .path2 = "/b \"x\"" }));
    // A handle whose path is unknown is left out.
    try std.testing.expectEqual(Recorder.nothing, r.note(.{ .kind = .read, .node = 0 }));
    r.endRun(true);
    // Run 2: the file created only, and a connection, first seen now.
    r.succeeded(r.note(.{ .kind = .create, .node = 0, .path = "/a" }));
    r.succeeded(r.note(.{ .kind = .connect, .node = 0, .peer_node = 1, .port = 80 }));
    r.succeeded(r.note(.{ .kind = .send, .node = 0, .peer_node = 1, .port = 4000 }));
    r.succeeded(r.note(.{ .kind = .send, .node = 0, .peer_node = 1, .port = 4001 }));
    // A datagram receive knows no peer: in the line for all of them only.
    r.succeeded(r.note(.{ .kind = .recv, .node = 0, .port = 53 }));
    r.succeeded(r.note(.{ .kind = .recv, .node = 0, .peer_node = 1, .port = 4000 }));
    // Names a persona takes for the same are one group; a rename onto
    // itself counts once.
    const upper = r.note(.{ .kind = .stat, .node = 0, .path = "/X?", .fold = true });
    try std.testing.expectEqual(upper, r.note(.{ .kind = .stat, .node = 0, .path = "/x?", .fold = true }));
    try std.testing.expectEqual(Recorder.none, r.note(.{ .kind = .rename, .node = 0, .path = "/q", .path2 = "/q" })[1]);
    r.endRun(true);
    // A run that is not kept changes nothing.
    r.succeeded(r.note(.{ .kind = .create, .node = 0, .path = "/a" }));
    r.succeeded(r.note(.{ .kind = .create, .node = 0, .path = "/a" }));
    r.succeeded(r.note(.{ .kind = .lookup, .node = 0, .path = "db" }));
    r.endRun(false);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try r.print(&out.writer, "a test");
    const text = out.written();
    const lines = [_][]const u8{
        "for a test: 2 runs that passed.",
        "// 1 count(s) are left out",
        "// env.calls().expect(.create, .{ .path = \"/a\" }, .{ .at_least = 1, .at_most = 1 }); // tried 2 times in all\n",
        "// env.calls().expect(.write, .{ .path = \"/a\" }, .{ .at_least = 0, .at_most = 1 }); // tried 2 times in all\n",
        "// env.calls().expect(.rename, .{ .path = \"/a\" }, .{ .at_least = 0, .at_most = 1 }); // tried 1 time in all\n",
        "// env.calls().expect(.rename, .{ .path = \"/b \\\"x\\\"\" }, .{ .at_least = 0, .at_most = 1 }); // tried 1 time in all\n",
        "// env.calls().expect(.connect, .{}, .{ .at_least = 0, .at_most = 1 }); // tried 1 time in all\n",
        "// env.calls().expect(.connect, .{ .peer_node = 1, .port = 80 }, .{ .at_least = 0, .at_most = 1 }); // tried 1 time in all\n",
        "// env.calls().expect(.send, .{}, .{ .at_least = 0, .at_most = 2 });\n",
        "// env.calls().expect(.send, .{ .peer_node = 1 }, .{ .at_least = 0, .at_most = 2 });\n",
        "// env.calls().expect(.recv, .{}, .{ .at_least = 0, .at_most = 2 });\n",
        "// env.calls().expect(.recv, .{ .peer_node = 1 }, .{ .at_least = 0, .at_most = 1 });\n",
        "// env.calls().expect(.stat, .{ .path = \"/X?\" }, .{ .at_least = 0, .at_most = 0 }); // tried 2 times in all // its * or ? is a pattern's here: it may match more\n",
    };
    for (lines) |line| {
        if (std.mem.indexOf(u8, text, line) == null) {
            std.debug.print("missing: {s}\nin:\n{s}\n", .{ line, text });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, text, ".lookup") == null);
}

/// Files another program holds open without sharing them, for a while
/// (`Calls.heldByAnother`; plan4.md R5, revision 186).
pub const Holds = struct {
    pub const max = 8;

    pub const Entry = struct {
        node: u8,
        /// Virtual time the program lets go at.
        until_ns: u64,
        path_len: u8,
        path_buf: [path_max]u8 = undefined,

        pub fn path(e: *const Entry) []const u8 {
            return e.path_buf[0..e.path_len];
        }
    };

    entries: [max]Entry = undefined,
    len: u8 = 0,

    pub fn clear(t: *Holds) void {
        t.len = 0;
    }

    /// Forgets the holds that have ended, so that a run is as without
    /// them again (and the 8 are those that last).
    pub fn prune(t: *Holds, now_ns: u64) void {
        var kept: u8 = 0;
        for (t.entries[0..t.len]) |e| {
            if (now_ns >= e.until_ns) continue;
            t.entries[kept] = e;
            kept += 1;
        }
        t.len = kept;
    }

    pub fn add(t: *Holds, node: u8, pattern: []const u8, until_ns: u64) void {
        if (pattern.len > path_max) @panic("tardis: a held file's pattern is longer than 255 bytes");
        if (t.len == max) @panic("tardis: more than 8 files held by another program in one run (env.calls().heldByAnother)");
        const e = &t.entries[t.len];
        e.* = .{ .node = node, .until_ns = until_ns, .path_len = @intCast(pattern.len) };
        @memcpy(e.path_buf[0..pattern.len], pattern);
        t.len += 1;
    }

    /// The node went down, and the programs on it (null: every node).
    pub fn reboot(t: *Holds, node: ?u8) void {
        var kept: u8 = 0;
        for (t.entries[0..t.len]) |e| {
            if (node == null or e.node == node.?) continue;
            t.entries[kept] = e;
            kept += 1;
        }
        t.len = kept;
    }

    /// Whether the file at `p` (from the node's root) is held at `now_ns`.
    pub fn held(t: *const Holds, node: u8, p: []const u8, fold: bool, now_ns: u64) bool {
        for (t.entries[0..t.len]) |*e| {
            if (e.node == node and now_ns < e.until_ns and globMatch(e.path(), p, fold)) return true;
        }
        return false;
    }
};

test "holds: by node, path and time, and gone at a reboot (revision 186)" {
    var t: Holds = .{};
    t.add(0, "data/*.db", 100);
    t.add(1, "/log", std.math.maxInt(u64));
    try std.testing.expect(t.held(0, "/data/a.db", true, 99));
    try std.testing.expect(t.held(0, "/DATA/A.DB", true, 0));
    try std.testing.expect(!t.held(0, "/data/a.db", true, 100));
    try std.testing.expect(!t.held(1, "/data/a.db", true, 0));
    try std.testing.expect(!t.held(0, "/data/sub/a.db", true, 0));
    try std.testing.expect(t.held(1, "/log", true, 1 << 60));
    t.prune(99);
    try std.testing.expectEqual(@as(u8, 2), t.len);
    t.add(0, "/gone", 100);
    t.prune(100);
    try std.testing.expectEqual(@as(u8, 1), t.len);
    try std.testing.expect(t.held(1, "/log", true, 100));
    t.add(0, "data/*.db", 1000);
    t.reboot(0);
    try std.testing.expect(!t.held(0, "/data/a.db", true, 0));
    try std.testing.expect(t.held(1, "/log", true, 0));
    t.reboot(null);
    try std.testing.expectEqual(@as(u8, 0), t.len);
}

/// Answers for what the simulation does not answer in system-call mode
/// (plan4.md R3, revision 183): a system call by its number, and a file
/// of the host's own trees (`/proc`, `/sys`, `/dev`) by its path.
pub const Strays = struct {
    pub const max = 16;
    /// All the files' contents together.
    pub const text_bytes_max = 8192;

    pub const Entry = struct {
        /// A system call's number and what it returns (the value of
        /// `rax`); or, with `is_file`, a file.
        number: u64 = 0,
        value: u64 = 0,
        is_file: bool = false,
        path_buf: [path_max]u8 = undefined,
        path_len: u8 = 0,
        text_at: u32 = 0,
        text_len: u32 = 0,
        /// Calls it answered, or opens.
        hits: u32 = 0,

        pub fn path(e: *const Entry) []const u8 {
            return e.path_buf[0..e.path_len];
        }
    };

    entries: [max]Entry = undefined,
    len: u8 = 0,
    text: [text_bytes_max]u8 = undefined,
    text_len: u32 = 0,

    pub fn clear(t: *Strays) void {
        t.len = 0;
        t.text_len = 0;
    }

    fn next(t: *Strays) *Entry {
        if (t.len == max) @panic("tardis: more than 16 answers for stray calls in one run (env.calls())");
        t.len += 1;
        return &t.entries[t.len - 1];
    }

    /// A later answer for the same number replaces the earlier one.
    pub fn addNumber(t: *Strays, number: u64, value: u64) void {
        for (t.entries[0..t.len]) |*e| if (!e.is_file and e.number == number) {
            e.value = value;
            return;
        };
        t.next().* = .{ .number = number, .value = value };
    }

    /// A later file of the same path replaces the earlier one, whose
    /// bytes are given back.
    pub fn addFile(t: *Strays, p: []const u8, bytes: []const u8) void {
        if (p.len > path_max) @panic("tardis: a stray file's path is longer than 255 bytes");
        const old: ?*Entry = for (t.entries[0..t.len]) |*e| {
            if (e.is_file and std.mem.eql(u8, e.path(), p)) break e;
        } else null;
        if (old) |o| {
            const end = o.text_at + o.text_len;
            std.mem.copyForwards(u8, t.text[o.text_at..], t.text[end..t.text_len]);
            for (t.entries[0..t.len]) |*x| {
                if (x.is_file and x.text_at >= end) x.text_at -= o.text_len;
            }
            t.text_len -= o.text_len;
            o.text_len = 0;
        }
        if (bytes.len > text_bytes_max - t.text_len) @panic("tardis: the stray files of one run hold more than 8192 bytes together");
        const e = old orelse t.next();
        e.* = .{ .is_file = true, .path_len = @intCast(p.len), .text_at = t.text_len, .text_len = @intCast(bytes.len) };
        @memcpy(e.path_buf[0..p.len], p);
        @memcpy(t.text[t.text_len..][0..bytes.len], bytes);
        t.text_len += @intCast(bytes.len);
    }

    pub fn answer(t: *Strays, number: u64) ?u64 {
        for (t.entries[0..t.len]) |*e| if (!e.is_file and e.number == number) {
            e.hits +|= 1;
            return e.value;
        };
        return null;
    }

    pub fn file(t: *const Strays, p: []const u8) ?u8 {
        for (t.entries[0..t.len], 0..) |*e, i| {
            if (e.is_file and std.mem.eql(u8, e.path(), p)) return @intCast(i);
        }
        return null;
    }

    pub fn contents(t: *const Strays, i: u8) []const u8 {
        const e = &t.entries[i];
        return t.text[e.text_at..][0..e.text_len];
    }
};

test "stray answers: a number, a file, and a later one replacing an earlier (revision 183)" {
    var t: Strays = .{};
    t.addNumber(102, 1000);
    t.addNumber(102, 1001);
    t.addFile("/proc/self/cgroup", "0::/\n");
    t.addFile("/proc/self/cgroup", "0::/app\n");
    try std.testing.expectEqual(@as(u8, 2), t.len);
    try std.testing.expectEqual(@as(?u64, 1001), t.answer(102));
    try std.testing.expect(t.answer(104) == null);
    try std.testing.expectEqualStrings("0::/app\n", t.contents(t.file("/proc/self/cgroup").?));
    try std.testing.expect(t.file("/proc/self/cgroupx") == null);
    // A replaced file's bytes are given back, and the others keep theirs.
    t.addFile("/sys/a", "aaaa");
    const big: [Strays.text_bytes_max - 16]u8 = @splat('x');
    for (0..4) |_| t.addFile("/proc/self/cgroup", &big);
    t.addFile("/proc/self/cgroup", "b");
    try std.testing.expectEqualStrings("aaaa", t.contents(t.file("/sys/a").?));
    try std.testing.expectEqualStrings("b", t.contents(t.file("/proc/self/cgroup").?));
    try std.testing.expectEqual(@as(u32, 5), t.text_len);
}

/// Whether `path` (components separated by `/`, a leading `/` optional)
/// matches `pattern`.
pub fn globMatch(pattern: []const u8, path: []const u8, fold: bool) bool {
    return matchParts(trimLead(pattern), trimLead(path), fold);
}

fn trimLead(s: []const u8) []const u8 {
    var x = s;
    while (x.len > 0 and x[0] == '/') x = x[1..];
    return x;
}

const parts_max = 256;

/// The components of `s`, empty ones dropped; null if there are too many.
fn split(s: []const u8, out: *[parts_max][]const u8) ?[]const []const u8 {
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, s, '/');
    while (it.next()) |c| {
        if (n == parts_max) return null;
        out[n] = c;
        n += 1;
    }
    return out[0..n];
}

/// Components against pattern components, `**` matching any number of
/// them: greedy, backtracking only to the last `**`, as `matchPart` does
/// within a component, so the cost stays near linear.
fn matchParts(pattern: []const u8, path: []const u8, fold: bool) bool {
    var pbuf: [parts_max][]const u8 = undefined;
    var cbuf: [parts_max][]const u8 = undefined;
    const p = split(pattern, &pbuf) orelse return false;
    const c = split(path, &cbuf) orelse return false;
    var pi: usize = 0;
    var ci: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (ci < c.len) {
        if (pi < p.len and std.mem.eql(u8, p[pi], "**")) {
            star = pi;
            pi += 1;
            resume_at = ci;
        } else if (pi < p.len and matchPart(p[pi], c[ci], fold)) {
            pi += 1;
            ci += 1;
        } else if (star) |st| {
            pi = st + 1;
            resume_at += 1;
            ci = resume_at;
        } else return false;
    }
    while (pi < p.len and std.mem.eql(u8, p[pi], "**")) pi += 1;
    return pi == p.len;
}

/// `*` and `?` within one component; linear in practice, backtracking only
/// to the last `*`.
fn matchPart(p: []const u8, c: []const u8, fold: bool) bool {
    var pi: usize = 0;
    var ci: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (ci < c.len) {
        if (pi < p.len and p[pi] == '*') {
            star = pi;
            pi += 1;
            resume_at = ci;
        } else if (pi < p.len and (p[pi] == '?' or p[pi] == c[ci] or (fold and std.ascii.toLower(p[pi]) == std.ascii.toLower(c[ci])))) {
            pi += 1;
            ci += 1;
        } else if (star) |st| {
            pi = st + 1;
            resume_at += 1;
            ci = resume_at;
        } else return false;
    }
    while (pi < p.len and p[pi] == '*') pi += 1;
    return pi == p.len;
}

test "a star does not backtrack without end" {
    const long: [200]u8 = @splat('a');
    try std.testing.expect(!globMatch("*a*a*a*a*a*a*a*b", &long, false));
    try std.testing.expect(globMatch("*a*a*a*a*a*a*a*", &long, false));
    var deep: [200]u8 = undefined;
    for (0..100) |i| {
        deep[2 * i] = '/';
        deep[2 * i + 1] = 'a';
    }
    try std.testing.expect(!globMatch("**/**/**/**/**/**/**/**/z", &deep, false));
    try std.testing.expect(globMatch("**/a/**/a/**", &deep, false));
}

test "glob" {
    try std.testing.expect(globMatch("data/*.wal", "/data/a.wal", false));
    try std.testing.expect(!globMatch("data/*.wal", "/data/x/a.wal", false));
    try std.testing.expect(globMatch("data/**", "/data/x/a.wal", false));
    try std.testing.expect(globMatch("**/*.wal", "/a.wal", false));
    try std.testing.expect(globMatch("/etc/app.conf", "etc/app.conf", false));
    try std.testing.expect(!globMatch("Data/A", "/data/a", false));
    try std.testing.expect(globMatch("Data/A", "/data/a", true));
    try std.testing.expect(globMatch("f?le", "/file", false));
    try std.testing.expect(!globMatch("a", "/a/b", false));
    try std.testing.expect(globMatch("**", "/", false));
    try std.testing.expect(globMatch("a/**", "/a", false));
    try std.testing.expect(globMatch("**/b/**/d", "/a/b/c/d", false));
    try std.testing.expect(!globMatch("**/b/**/d", "/a/b/c/e", false));
}

test "every matching rule counts; the first due acts" {
    var t: Table = .{};
    _ = t.add(.sync, .{}, .{ .fail = error.A }, .{ .skip = 1, .times = 1 });
    _ = t.add(.sync, .{}, .{ .fail = error.B }, .{});
    const op: Table.Op = .{ .kind = .sync, .node = 0 };
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(op, .fail, null).?.fail); // A skips its first
    try std.testing.expectEqual(@as(anyerror, error.A), t.take(op, .fail, null).?.fail);
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(op, .fail, null).?.fail); // A used up
    try std.testing.expect(t.take(.{ .kind = .write, .node = 0 }, .fail, null) == null);
}

test "expectations count, keep order, and start again per boot (revision 182)" {
    var t: Table = .{};
    const sync_i = t.add(.sync, .{}, .{ .expect = .{ .witness = true } }, .{});
    const ren = t.add(.rename, .{}, .{ .expect = .{ .at_least = 1, .at_most = 2, .after = sync_i, .each = true } }, .{});
    const op_sync: Table.Op = .{ .kind = .sync, .node = 0 };
    const op_ren: Table.Op = .{ .kind = .rename, .node = 0 };
    try std.testing.expectEqual(Broken0.too_few, t.endCheck().?.why);
    try std.testing.expectEqual(@as(u32, 1) << @intCast(ren), t.expectBits(op_ren));
    // A rename before any sync breaks the order.
    try std.testing.expectEqual(Broken0.order, t.commit(t.expectBits(op_ren)).?.why);
    try std.testing.expect(t.commit(t.expectBits(op_sync)) == null);
    try std.testing.expect(t.commit(t.expectBits(op_ren)) == null);
    // `each`: a second rename needs a sync of its own; and a third is too many.
    try std.testing.expectEqual(Broken0.order, t.commit(t.expectBits(op_ren)).?.why);
    try std.testing.expect(t.endCheck() == null);
    try std.testing.expect(t.commit(t.expectBits(op_sync)) == null);
    try std.testing.expectEqual(Broken0.too_many, t.commit(t.expectBits(op_ren)).?.why);
    // Rules ignore expectations, and expectations ignore rules.
    try std.testing.expect(t.take(op_sync, .fail, null) == null);
    _ = t.add(.sync, .{}, .{ .fail = error.A }, .{});
    try std.testing.expectEqual(@as(u32, 1) << @intCast(sync_i), t.expectBits(op_sync));
}

test "a per-boot expectation starts again at a crash (revision 182)" {
    var t: Table = .{};
    _ = t.add(.open, .{}, .{ .expect = .{ .at_most = 1, .per_boot = true } }, .{});
    const op: Table.Op = .{ .kind = .open, .node = 0 };
    try std.testing.expect(t.commit(t.expectBits(op)) == null);
    t.reboot(null);
    try std.testing.expect(t.commit(t.expectBits(op)) == null);
    try std.testing.expectEqual(Broken0.too_many, t.commit(t.expectBits(op)).?.why);
    // One on node 0 keeps its count when node 1 crashes.
    var u: Table = .{};
    _ = u.add(.open, .{ .node = 0 }, .{ .expect = .{ .at_most = 1, .per_boot = true } }, .{});
    try std.testing.expect(u.commit(u.expectBits(op)) == null);
    u.reboot(1);
    try std.testing.expectEqual(Broken0.too_many, u.commit(u.expectBits(op)).?.why);
    u.reboot(0);
    try std.testing.expect(u.commit(u.expectBits(op)) == null);
    // An expectation and its `after` on different nodes start again
    // together, by the expectation's node.
    var v: Table = .{};
    const w = v.add(.sync, .{}, .{ .expect = .{ .per_boot = true, .witness = true } }, .{});
    _ = v.add(.rename, .{ .node = 0 }, .{ .expect = .{ .per_boot = true, .after = w, .each = true } }, .{});
    const sy: Table.Op = .{ .kind = .sync, .node = 0 };
    const rn: Table.Op = .{ .kind = .rename, .node = 0 };
    try std.testing.expect(v.commit(v.expectBits(sy)) == null);
    try std.testing.expect(v.commit(v.expectBits(rn)) == null);
    v.reboot(1); // neither starts again
    try std.testing.expect(v.commit(v.expectBits(sy)) == null);
    try std.testing.expect(v.commit(v.expectBits(rn)) == null);
    v.reboot(0); // both do
    try std.testing.expectEqual(Broken0.order, v.commit(v.expectBits(rn)).?.why);
}

const Broken0 = @FieldType(Table.Broken, "why");

test "a rule forgotten at a crash keeps the others' indices" {
    var t: Table = .{};
    _ = t.add(.mkdir, .{}, .{ .fail = error.A }, .{ .until_reboot = true });
    _ = t.add(.sync, .{ .path = "x" }, .{ .fail = error.B }, .{});
    const bits = t.handleBits("/x", false);
    t.reboot(null);
    try std.testing.expect(!t.names(.mkdir));
    try std.testing.expectEqual(bits, t.handleBits("/x", false));
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(.{ .kind = .sync, .node = 0, .handle_bits = bits }, .fail, null).?.fail);
}
