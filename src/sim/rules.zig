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

    /// Kinds that name a handle, and are matched by the path it was opened by.
    pub fn onHandle(k: Kind) bool {
        return switch (k) {
            .read, .write, .set_length, .sync => true,
            else => false,
        };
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

pub const Action = union(enum) {
    fail: anyerror,
    delay_ns: u64,
    /// A read or write moves half the bytes asked for, at least one
    /// (revision 178).
    short,
};

pub const rules_max = 16;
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
    /// Operations it matched, and times it acted.
    matched: u32 = 0,
    acted: u32 = 0,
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

    pub fn add(t: *Table, kind: Kind, m: Match, action: Action, count: Count) u8 {
        if (t.len == rules_max) @panic("tardis: more than 16 rules in one run (env.calls(); rules forgotten at a crash count)");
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
        return index;
    }

    pub fn clear(t: *Table) void {
        t.len = 0;
        t.kinds = 0;
    }

    /// Forgets the rules marked `until_reboot`. Every rule keeps its index,
    /// which handles still open on another node name it by.
    pub fn reboot(t: *Table) void {
        t.kinds = 0;
        for (t.rules[0..t.len]) |*r| {
            if (r.count.until_reboot) r.dead = true;
            if (!r.dead) t.kinds |= @as(u32, 1) << @intCast(@backingInt(r.kind));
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
    pub fn handleBits(t: *const Table, p: []const u8, fold: bool) u16 {
        var bits: u16 = 0;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.dead or !r.kind.onHandle() or !r.has_path) continue;
            if (globMatch(r.path(), p, fold)) bits |= @as(u16, 1) << @intCast(i);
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
        handle_bits: u16 = 0,
        /// For network kinds, when known (see `Match`).
        peer_node: ?u8 = null,
        port: ?u16 = null,
        fold: bool = false,
    };

    /// Where a rule's chance is drawn: the decider, and the running task's
    /// count of draws per rule (`Sim.Task.rule_draws`).
    pub const Draw = struct { d: *decide.Decider, per_rule: *[rules_max]u32 };

    /// Counts `op` against every rule of its kind and phase that matches,
    /// and returns the action of the first that is due (and, with a
    /// chance, drew to act).
    pub fn take(t: *Table, op: Op, comptime phase: std.meta.Tag(Action), draw: ?Draw) ?Action {
        var acted: ?Action = null;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.dead or r.kind != op.kind or std.meta.activeTag(r.action) != phase) continue;
            if (r.node) |n| if (n != op.node) continue;
            if (r.peer_node) |n| if (op.peer_node == null or op.peer_node.? != n) continue;
            if (r.port) |p| if (op.port == null or op.port.? != p) continue;
            if (r.has_path) {
                const ok = if (op.kind.onHandle())
                    op.handle_bits & (@as(u16, 1) << @intCast(i)) != 0
                else
                    (if (op.path) |p| globMatch(r.path(), p, op.fold) else false) or
                        (if (op.path2) |p| globMatch(r.path(), p, op.fold) else false);
                if (!ok) continue;
            }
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
};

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

test "a rule forgotten at a crash keeps the others' indices" {
    var t: Table = .{};
    _ = t.add(.mkdir, .{}, .{ .fail = error.A }, .{ .until_reboot = true });
    _ = t.add(.sync, .{ .path = "x" }, .{ .fail = error.B }, .{});
    const bits = t.handleBits("/x", false);
    t.reboot();
    try std.testing.expect(!t.names(.mkdir));
    try std.testing.expectEqual(bits, t.handleBits("/x", false));
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(.{ .kind = .sync, .node = 0, .handle_bits = bits }, .fail, null).?.fail);
}
