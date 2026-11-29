//! Rules on the operations the code under test makes (plan4.md R0, R1;
//! revision 177). Experimental (docs/stability.md).
//!
//! A rule names an operation kind (`Kind`), optionally a path pattern and
//! a node, and an action: fail the operation with an error, or delay it.
//! Rules are tried in the order they were registered; every rule that
//! matches an operation counts it, and the first one that is due acts
//! (`skip` matches first, then at most `times`, 0 for no limit). A rule
//! acts at its own point of the operation: a delay before the operation
//! looks its file up (so the wait never holds a handle another task or a
//! crash may drop), a failure where the simulator's own faults are drawn.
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
//! Tasks of the harness (chaos's nemesis) are never matched. Rules hold no
//! draws, so a run with rules replays as any other; they are cleared at
//! the end of every run, and those marked `until_reboot` at a crash.

const std = @import("std");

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
    /// leading `/` is taken from the root too. Null: any path.
    path: ?[]const u8 = null,
    /// Only on this node. Null: any node.
    node: ?u8 = null,
};

pub const Count = struct {
    /// Matches to let through first.
    skip: u32 = 0,
    /// Times to act after them; 0: every time.
    times: u32 = 0,
    /// Forgotten at the next crash (`crashAndReboot`, or any node's crash).
    until_reboot: bool = false,
};

pub const Action = union(enum) {
    fail: anyerror,
    delay_ns: u64,
};

pub const rules_max = 16;
pub const path_max = 255;

pub const Rule = struct {
    kind: Kind,
    node: ?u8,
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
        var r: Rule = .{ .kind = kind, .node = m.node, .has_path = m.path != null, .action = action, .count = count };
        if (m.path) |p| {
            if (p.len > path_max) @panic("tardis: a rule's path pattern is longer than 255 bytes");
            @memcpy(r.path_buf[0..p.len], p);
            r.path_len = @intCast(p.len);
        }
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
        fold: bool = false,
    };

    /// Counts `op` against every rule of its kind and phase that matches,
    /// and returns the action of the first that is due.
    pub fn take(t: *Table, op: Op, comptime phase: std.meta.Tag(Action)) ?Action {
        var acted: ?Action = null;
        for (t.rules[0..t.len], 0..) |*r, i| {
            if (r.dead or r.kind != op.kind or std.meta.activeTag(r.action) != phase) continue;
            if (r.node) |n| if (n != op.node) continue;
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
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(op, .fail).?.fail); // A skips its first
    try std.testing.expectEqual(@as(anyerror, error.A), t.take(op, .fail).?.fail);
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(op, .fail).?.fail); // A used up
    try std.testing.expect(t.take(.{ .kind = .write, .node = 0 }, .fail) == null);
}

test "a rule forgotten at a crash keeps the others' indices" {
    var t: Table = .{};
    _ = t.add(.mkdir, .{}, .{ .fail = error.A }, .{ .until_reboot = true });
    _ = t.add(.sync, .{ .path = "x" }, .{ .fail = error.B }, .{});
    const bits = t.handleBits("/x", false);
    t.reboot();
    try std.testing.expect(!t.names(.mkdir));
    try std.testing.expectEqual(bits, t.handleBits("/x", false));
    try std.testing.expectEqual(@as(anyerror, error.B), t.take(.{ .kind = .sync, .node = 0, .handle_bits = bits }, .fail).?.fail);
}
