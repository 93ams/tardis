//! Operations left out one at a time (`tardis.strength`; plan5.md item 2,
//! revision 206). Experimental (docs/stability.md).
//!
//! A campaign first notes the places the code under test reaches (`Sites`):
//! a sync of this file, a rename to that name. Then one of them is left out
//! (`Job.leave_out`): the operation passes its checks and fault points,
//! does nothing, and says it succeeded; one that would have failed (a
//! delete of a file that is not there) still fails. That is what a program with the
//! line missing does, and what one that ignores the operation's error
//! lives with. If the test still passes, it would not notice either.
//!
//! A place is a kind and a path, not a node: a line missing is missing on
//! every node. Nothing here draws a decision or writes to the trace, and
//! without a job no operation does more than one comparison.

const std = @import("std");

pub const Kind = enum(u8) {
    /// Of a file or a directory.
    sync,
    write,
    set_length,
    /// Of a file or a directory.
    delete,
    /// Named by its destination.
    rename,
    /// `File.lock`, `tryLock`, and a lock asked for in an open.
    file_lock,
    /// A `tardis.sync.Mutex` or `RwLock`, named by where it is locked.
    mutex,
};

pub const path_max = 255;
pub const sites_max = 256;
pub const none: u16 = 0xffff;

pub const Site = struct {
    kind: Kind,
    /// `.mutex`: the return address of the call that locks. Else 0.
    address: usize = 0,
    path_len: u8 = 0,
    path_buf: [path_max]u8 = undefined,
    /// The most calls of it in one run.
    most: u32 = 0,
    /// The run's calls so far.
    now: u32 = 0,

    pub fn path(s: *const Site) []const u8 {
        return s.path_buf[0..s.path_len];
    }

    fn is(s: *const Site, kind: Kind, address: usize, p: []const u8, fold: bool) bool {
        if (s.kind != kind or s.address != address) return false;
        return if (fold) std.ascii.eqlIgnoreCase(s.path(), p) else std.mem.eql(u8, s.path(), p);
    }
};

/// What the runs of a campaign with nothing left out reached.
pub const Sites = struct {
    sites: [sites_max]Site = undefined,
    len: u16 = 0,
    /// Calls with no place in the table: it was full, or their path was
    /// unknown or too long.
    dropped: u64 = 0,
    /// The paths open handles name.
    paths: [sites_max]Path = undefined,
    paths_len: u16 = 0,
    /// The most scheduling points and operations in one run.
    steps: u64 = 0,

    const Path = struct { len: u8, buf: [path_max]u8 };

    fn note(s: *Sites, kind: Kind, address: usize, p: []const u8, fold: bool) void {
        const at = for (s.sites[0..s.len]) |*x| {
            if (x.is(kind, address, p, fold)) break x;
        } else blk: {
            if (s.len == sites_max or p.len > path_max) {
                s.dropped += 1;
                return;
            }
            const x = &s.sites[s.len];
            x.* = .{ .kind = kind, .address = address, .path_len = @intCast(p.len) };
            @memcpy(x.path_buf[0..p.len], p);
            s.len += 1;
            break :blk x;
        };
        at.now += 1;
        at.most = @max(at.most, at.now);
    }

    fn pathIndex(s: *Sites, p: []const u8) u16 {
        for (s.paths[0..s.paths_len], 0..) |*x, i| {
            if (std.mem.eql(u8, x.buf[0..x.len], p)) return @intCast(i);
        }
        if (s.paths_len == sites_max or p.len > path_max) return none;
        const x = &s.paths[s.paths_len];
        x.len = @intCast(p.len);
        @memcpy(x.buf[0..p.len], p);
        s.paths_len += 1;
        return s.paths_len - 1;
    }
};

pub const Job = union(enum) {
    /// Note what is reached. One simulator only.
    collect: *Sites,
    leave_out: struct {
        site: *const Site,
        /// Only this call of it in a run, from 0; null: every one.
        nth: ?u32 = null,
        /// The scheduling points and operations a run may take: code whose
        /// delete does nothing may try it for ever (`Dir.deleteTree` does).
        /// Past them the run ends with `error.Livelock`.
        steps_max: u64 = steps_unbounded,
    },
};

pub const steps_unbounded = std.math.maxInt(u64) / 2;

/// One simulator's side of a job.
pub const State = struct {
    job: Job,
    /// The run's calls of the place left out.
    seen: u32 = 0,
    /// Locks a task thinks it holds: its unlock does nothing.
    pretended: [64]Pretended = undefined,
    pretended_len: u8 = 0,

    const Pretended = struct { lock: usize, task: u32 };

    pub fn beginRun(s: *State) void {
        s.seen = 0;
        s.pretended_len = 0;
        switch (s.job) {
            .collect => |sites| {
                for (sites.sites[0..sites.len]) |*x| x.now = 0;
                sites.paths_len = 0;
            },
            .leave_out => {},
        }
    }

    pub fn stepsMax(s: *const State) u64 {
        return switch (s.job) {
            .collect => steps_unbounded,
            .leave_out => |l| l.steps_max,
        };
    }

    /// A run ended after `steps` scheduling points and operations.
    pub fn endRun(s: *State, steps: u64) void {
        switch (s.job) {
            .collect => |sites| sites.steps = @max(sites.steps, steps),
            .leave_out => {},
        }
    }

    /// `task` is a new task: what one with its number thought it held went
    /// with it (it was dropped in a crash).
    pub fn newTask(s: *State, task: u32) void {
        var i: usize = 0;
        while (i < s.pretended_len) {
            if (s.pretended[i].task != task) {
                i += 1;
                continue;
            }
            s.pretended_len -= 1;
            s.pretended[i] = s.pretended[s.pretended_len];
        }
    }

    /// What a handle opened by `p` keeps, to know its place by.
    pub fn mark(s: *State, p: []const u8, fold: bool) u16 {
        const n = named(p);
        return switch (s.job) {
            .collect => |sites| sites.pathIndex(n),
            .leave_out => |l| if (if (fold) std.ascii.eqlIgnoreCase(l.site.path(), n) else std.mem.eql(u8, l.site.path(), n)) 0 else none,
        };
    }

    pub fn atHandle(s: *State, kind: Kind, m: u16, fold: bool) bool {
        switch (s.job) {
            .collect => |sites| {
                if (m == none) sites.dropped += 1 else sites.note(kind, 0, sites.paths[m].buf[0..sites.paths[m].len], fold);
                return false;
            },
            .leave_out => |l| return m != none and l.site.kind == kind and s.turn(l.nth),
        }
    }

    pub fn atPath(s: *State, kind: Kind, p: ?[]const u8, fold: bool) bool {
        switch (s.job) {
            .collect => |sites| {
                if (p) |x| sites.note(kind, 0, named(x), fold) else sites.dropped += 1;
                return false;
            },
            .leave_out => |l| return p != null and l.site.is(kind, 0, named(p.?), fold) and s.turn(l.nth),
        }
    }

    /// Whether the lock at `lock`, taken from `address`, is left out: `task`
    /// then holds it in its own mind only, once for each time.
    pub fn atLock(s: *State, address: usize, lock: usize, task: u32) bool {
        switch (s.job) {
            .collect => |sites| {
                sites.note(.mutex, address, "", false);
                return false;
            },
            .leave_out => |l| {
                if (!l.site.is(.mutex, address, "", false) or s.pretended_len == s.pretended.len or !s.turn(l.nth)) return false;
                s.pretended[s.pretended_len] = .{ .lock = lock, .task = task };
                s.pretended_len += 1;
                return true;
            },
        }
    }

    /// `task` gives `lock` back: true if it never had it.
    pub fn unlocked(s: *State, lock: usize, task: u32) bool {
        for (s.pretended[0..s.pretended_len], 0..) |x, i| {
            if (x.lock != lock or x.task != task) continue;
            s.pretended_len -= 1;
            s.pretended[i] = s.pretended[s.pretended_len];
            return true;
        }
        return false;
    }

    fn turn(s: *State, nth: ?u32) bool {
        defer s.seen +|= 1;
        return nth == null or nth.? == s.seen;
    }
};

/// `Io.Dir.createFileAtomic` names its file by 16 random hexadecimal
/// digits: one place, whatever they are.
fn named(p: []const u8) []const u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0;
    const base = p[slash..];
    if (base.len != 16) return p;
    for (base) |c| if (!std.ascii.isHex(c)) return p;
    return temporary;
}

/// The path of a place in any temporary file.
pub const temporary = "(temporary file)";

test "a place is a kind and a path; a temporary file's name is any" {
    var sites: Sites = .{};
    var s: State = .{ .job = .{ .collect = &sites } };
    s.beginRun();
    const m = s.mark("/a/db", false);
    try std.testing.expect(!s.atHandle(.sync, m, false));
    try std.testing.expect(!s.atHandle(.sync, m, false));
    try std.testing.expect(!s.atHandle(.write, m, false));
    try std.testing.expect(!s.atPath(.delete, "/a/0123456789abcdef", false));
    try std.testing.expect(!s.atPath(.delete, "/b/fedcba9876543210", false));
    try std.testing.expect(!s.atPath(.delete, null, false));
    s.beginRun();
    _ = s.atPath(.sync, "/a/db", false);
    try std.testing.expectEqual(3, sites.len);
    try std.testing.expectEqual(2, sites.sites[0].most);
    try std.testing.expectEqualStrings(temporary, sites.sites[2].path());
    try std.testing.expectEqual(1, sites.dropped);

    var out: State = .{ .job = .{ .leave_out = .{ .site = &sites.sites[0], .nth = 1 } } };
    out.beginRun();
    const h = out.mark("/a/db", false);
    try std.testing.expectEqual(none, out.mark("/a/DB", false));
    try std.testing.expect(!out.atHandle(.sync, h, false));
    try std.testing.expect(!out.atHandle(.write, h, false));
    try std.testing.expect(out.atHandle(.sync, h, false));
    try std.testing.expect(!out.atHandle(.sync, h, false));
}
