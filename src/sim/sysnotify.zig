//! `inotify` in system-call mode (plan5.md item 30, revision 235).
//!
//! The file system tells of every change of a name (`Vfs.notify`), and the
//! operations of `std.Io` (which the calls on files go through) of every
//! open, read, write and close, once a node has an instance. What a watch
//! asked for goes into its instance's queue as Linux has it
//! (`fs/notify/inotify`, 6.18, compared with it by
//! `src/tests/inotify_test.zig`):
//!
//! - A watch is of the file, whatever it is called later; one of a
//!   directory hears of what happens to the names in it and to the files
//!   they name, by the name each was opened by.
//! - An event the same as the last in the queue is dropped.
//! - The queue holds `ResourceLimits.watch_events` events, 16,384 unless
//!   the test says otherwise (`fs.inotify.max_queued_events`); past them
//!   events are lost, and one `IN_Q_OVERFLOW` says so.
//! - `IN_DELETE_SELF` comes with the last name and the last open
//!   descriptor gone, and the watch ends with `IN_IGNORED`.
//!
//! A store into a mapped file is no event, on Linux as here. Differs from
//! Linux: a mapping does not keep a deleted file from being gone.

const std = @import("std");
const Sim = @import("Sim.zig");
const vfs_mod = @import("../model/vfs.zig");
const InodeId = vfs_mod.InodeId;

pub const in_access: u32 = 0x1;
pub const in_modify: u32 = 0x2;
pub const in_attrib: u32 = 0x4;
pub const in_close_write: u32 = 0x8;
pub const in_close_nowrite: u32 = 0x10;
pub const in_open: u32 = 0x20;
const in_moved_from: u32 = 0x40;
const in_moved_to: u32 = 0x80;
const in_create: u32 = 0x100;
const in_delete: u32 = 0x200;
const in_delete_self: u32 = 0x400;
const in_move_self: u32 = 0x800;
const in_q_overflow: u32 = 0x4000;
const in_ignored: u32 = 0x8000;
const in_onlydir: u32 = 0x100_0000;
const in_dont_follow: u32 = 0x200_0000;
const in_excl_unlink: u32 = 0x400_0000;
const in_mask_create: u32 = 0x1000_0000;
const in_mask_add: u32 = 0x2000_0000;
const in_isdir: u32 = 0x4000_0000;
const in_oneshot: u32 = 0x8000_0000;
/// What may be asked for (`ALL_INOTIFY_BITS`).
const all_bits: u32 = 0xfff | 0x2000 | in_q_overflow | in_ignored | in_onlydir | in_dont_follow | in_excl_unlink | in_mask_create | in_mask_add | in_isdir | in_oneshot;
/// What of it a watch keeps.
const kept_bits: u32 = 0xfff | in_excl_unlink | in_oneshot;

/// `fs.inotify.max_queued_events`.
pub const events_max = 16384;
const header_bytes = 16;
const event_bytes_max = header_bytes + std.mem.alignForward(usize, vfs_mod.name_bytes_max + 1, 16);
const queue_bytes = (events_max + 1) * event_bytes_max;
pub const instances_max = 16;
pub const watches_max = 512;

const Instance = struct {
    holders: u8 = 0,
    node: u16 = 0,
    next_wd: i32 = 1,
    /// Its events are `head`..`tail` of its bytes, the last at `last`.
    head: usize = 0,
    tail: usize = 0,
    last: usize = 0,
    len: u32 = 0,
    /// The queue holds an `IN_Q_OVERFLOW`.
    overflown: bool = false,
    /// Events ever queued: an edge for `epoll`.
    queued: u64 = 0,
};

const Watch = struct { used: bool = false, instance: u8 = 0, wd: i32 = 0, ino: InodeId = 0, mask: u32 = 0 };

/// The name a handle's file had when it was removed: Linux goes on telling
/// the directory by it.
const Removed = struct { used: bool = false, node: u16 = 0, handle: u32 = 0, parent: InodeId = 0, len: u8 = 0, name: [vfs_mod.name_bytes_max]u8 = undefined };
const removed_max = 64;

threadlocal var instances: [instances_max]Instance = @splat(.{});
threadlocal var watches: [watches_max]Watch = @splat(.{});
threadlocal var removed: [removed_max]Removed = @splat(.{});
threadlocal var cookies: u32 = 0;
/// Numbers for directories that are gone but for a removed file in them
/// that is open, past every inode's.
const kept_base: InodeId = std.math.maxInt(InodeId) / 2;
threadlocal var keeps: InodeId = 0;
/// Each instance's queue, allocated when it is first used on the thread
/// and kept; only what is written costs memory.
threadlocal var queues: [instances_max]?[]u8 = @splat(null);

pub fn reset() void {
    instances = @splat(.{});
    watches = @splat(.{});
    removed = @splat(.{});
    cookies = 0;
    keeps = 0;
}

/// A node crashed (null: every node): its handles are gone.
pub fn dropNode(node: ?u16) void {
    for (&removed) |*r| if (node == null or r.node == node.?) {
        r.* = .{};
    };
}

/// A new instance on the running task's node; null when there is no room.
pub fn create(s: *Sim) ?u8 {
    const i = for (&instances, 0..) |*x, i| {
        if (x.holders == 0) break i;
    } else {
        s.limitHit(.sys_watches, s.currentNode());
        return null;
    };
    if (queues[i] == null) queues[i] = std.heap.page_allocator.alloc(u8, queue_bytes) catch return null;
    instances[i] = .{ .holders = 1, .node = s.currentNode() };
    s.vfs.notify = .{ .ctx = s, .f = changed };
    s.touchGlobal();
    return @intCast(i);
}

pub fn duplicated(index: u8) void {
    instances[index].holders += 1;
}

/// One descriptor of it was closed; its watches go with the last.
pub fn closed(index: u8) void {
    const x = &instances[index];
    x.holders -= 1;
    if (x.holders != 0) return;
    for (&watches) |*w| if (w.used and w.instance == index) {
        w.* = .{};
    };
}

pub fn readable(index: u8) bool {
    return instances[index].len > 0;
}

pub fn activity(index: u8) u64 {
    return instances[index].queued;
}

/// `FIONREAD`.
pub fn pending(index: u8) usize {
    return instances[index].tail - instances[index].head;
}

pub const AddError = error{ Exists, NoRoom };

pub fn maskValid(mask: u32) bool {
    return mask & ~all_bits == 0 and mask != 0;
}

pub fn onlyDir(mask: u32) bool {
    return mask & in_onlydir != 0;
}

pub fn follows(mask: u32) bool {
    return mask & in_dont_follow == 0;
}

pub fn contradicts(mask: u32) bool {
    return mask & in_mask_add != 0 and mask & in_mask_create != 0;
}

/// A watch of `ino`, or other events for the one there is: its number.
pub fn add(s: *Sim, index: u8, ino: InodeId, mask: u32) AddError!i32 {
    s.touchGlobal();
    const x = &instances[index];
    var free: ?*Watch = null;
    var used: u32 = 0;
    for (&watches) |*w| {
        if (!w.used) {
            if (free == null) free = w;
            continue;
        }
        if (instances[w.instance].node == x.node) used += 1;
        if (w.instance != index or w.ino != ino) continue;
        if (mask & in_mask_create != 0) return error.Exists;
        w.mask = (if (mask & in_mask_add != 0) w.mask else 0) | (mask & kept_bits);
        return w.wd;
    }
    if (s.vfs.resources.watches) |max| if (used >= max) {
        s.vfs.refused(.watches, max, 0);
        return error.NoRoom;
    };
    const w = free orelse {
        s.limitHit(.sys_watches, s.currentNode());
        return error.NoRoom;
    };
    w.* = .{ .used = true, .instance = index, .wd = x.next_wd, .ino = ino, .mask = mask & kept_bits };
    x.next_wd += 1;
    return w.wd;
}

/// `inotify_rm_watch`; false: there is no such watch.
pub fn remove(s: *Sim, index: u8, wd: i32) bool {
    s.touchGlobal();
    for (&watches) |*w| if (w.used and w.instance == index and w.wd == wd) {
        end(s, w);
        return true;
    };
    return false;
}

fn end(s: *Sim, w: *Watch) void {
    const was = w.*;
    w.* = .{};
    queue(s, was.instance, was.wd, in_ignored, 0, "");
}

/// The events waiting that fit in `buf`, taken from the queue: 0 bytes for
/// none waiting, null when the first does not fit.
pub fn take(index: u8, buf: []u8) ?usize {
    const x = &instances[index];
    const bytes = queues[index].?;
    var done: usize = 0;
    while (x.len > 0) {
        const n = header_bytes + std.mem.readInt(u32, bytes[x.head..][12..16], .little);
        if (done + n > buf.len) return if (done > 0) done else null;
        @memcpy(buf[done..][0..n], bytes[x.head..][0..n]);
        if (std.mem.readInt(u32, bytes[x.head..][4..8], .little) & in_q_overflow != 0) x.overflown = false;
        x.head += n;
        x.len -= 1;
        done += n;
    }
    x.head = 0;
    x.tail = 0;
    return done;
}

fn queue(s: *Sim, index: u8, wd: i32, mask: u32, cookie: u32, name: []const u8) void {
    const x = &instances[index];
    const max = @min(s.vfs.resources.watch_events orelse events_max, events_max);
    if (x.len >= max) {
        if (x.overflown) return;
        x.overflown = true;
        s.vfs.refused(.watch_events, max, 0);
        return put(s, index, -1, in_q_overflow, 0, "");
    }
    if (x.len > 0 and mask & in_ignored == 0) {
        const e = queues[index].?[x.last..x.tail];
        const padded = e[header_bytes..];
        if (std.mem.readInt(i32, e[0..4], .little) == wd and std.mem.readInt(u32, e[4..8], .little) == mask and
            std.mem.eql(u8, padded[0 .. std.mem.findScalar(u8, padded, 0) orelse padded.len], name)) return;
    }
    put(s, index, wd, mask, cookie, name);
}

fn put(s: *Sim, index: u8, wd: i32, mask: u32, cookie: u32, name: []const u8) void {
    const x = &instances[index];
    const bytes = queues[index].?;
    const padded = if (name.len == 0) 0 else std.mem.alignForward(usize, name.len + 1, 16);
    const n = header_bytes + padded;
    if (x.tail + n > bytes.len) {
        std.mem.copyForwards(u8, bytes[0 .. x.tail - x.head], bytes[x.head..x.tail]);
        x.tail -= x.head;
        x.head = 0;
    }
    const e = bytes[x.tail..][0..n];
    @memset(e, 0);
    std.mem.writeInt(i32, e[0..4], wd, .little);
    std.mem.writeInt(u32, e[4..8], mask, .little);
    std.mem.writeInt(u32, e[8..12], cookie, .little);
    std.mem.writeInt(u32, e[12..16], @intCast(padded), .little);
    @memcpy(e[header_bytes..][0..name.len], name);
    x.last = x.tail;
    x.tail += n;
    x.len += 1;
    x.queued += 1;
    @import("sysfd.zig").notifyChanged(index);
    s.wakeNetwork();
}

// --- what happens ----------------------------------------------------------------

/// `excluded`: the name is gone, and `IN_EXCL_UNLINK` keeps the event from
/// the watches that asked for it. No name: only the file's own watch hears.
const Where = struct { parent: ?InodeId = null, name: []const u8 = "", excluded: bool = false };

/// `mask` happened to `ino`, which was reached by the name `where`: the
/// directory's watch hears first, with the name, then the file's own.
fn tell(s: *Sim, ino: ?InodeId, mask_in: u32, cookie: u32, where: ?Where, dir: bool) void {
    s.touchGlobal();
    const node = s.currentNode();
    const mask = mask_in | if (dir) in_isdir else 0;
    for (&instances, 0..) |*x, i| {
        if (x.holders == 0 or x.node != node) continue;
        const at: Where = where orelse .{};
        if (at.parent) |p| if (find(i, p)) |w| {
            if (!(at.excluded and w.mask & in_excl_unlink != 0)) hear(s, w, mask, cookie, at.name);
        };
        if (ino) |n| if (find(i, n)) |w| {
            if (!(at.excluded and w.mask & in_excl_unlink != 0)) hear(s, w, mask, cookie, "");
        };
    }
}

fn find(instance: usize, ino: InodeId) ?*Watch {
    for (&watches) |*w| if (w.used and w.instance == instance and w.ino == ino) return w;
    return null;
}

fn hear(s: *Sim, w: *Watch, mask: u32, cookie: u32, name: []const u8) void {
    if (w.mask & mask & 0xfff == 0) return;
    // Linux keeps the directory's flag from these two.
    const said = if (mask & (in_delete_self | in_move_self) != 0) mask & ~in_isdir else mask;
    queue(s, w.instance, w.wd, said, cookie, name);
    if (w.mask & in_oneshot != 0) end(s, w);
}

/// `Vfs.notify`.
fn changed(ctx: *anyopaque, v: *vfs_mod.Vfs, c: vfs_mod.NameChange) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    const dir = v.inodes[c.ino].kind == .dir;
    switch (c.what) {
        .made => tell(s, null, in_create, 0, .{ .parent = c.parent, .name = c.name }, dir),
        .linked => {
            tell(s, c.ino, in_attrib, 0, null, dir);
            tell(s, null, in_create, 0, .{ .parent = c.parent, .name = c.name }, dir);
        },
        .removed => {
            if (!dir) tell(s, c.ino, in_attrib, 0, null, dir);
            // Linux lets go of the file before it tells the directory.
            if (v.inodes[c.ino].cur_links == 1 and v.inodes[c.ino].open_count == 0) gone(s, c.ino, dir);
            tell(s, null, in_delete, 0, .{ .parent = c.parent, .name = c.name }, dir);
            keepName(s, v, c.entry, c.ino, c.parent, c.name);
        },
        .moved => {
            cookies += 1;
            tell(s, null, in_moved_from, cookies, .{ .parent = c.parent, .name = c.name }, dir);
            tell(s, null, in_moved_to, cookies, .{ .parent = c.new_parent, .name = c.new_name }, dir);
            if (c.victim) |victim| {
                tell(s, victim, in_attrib, 0, null, v.inodes[victim].kind == .dir);
                keepName(s, v, c.entry, victim, c.new_parent, c.new_name);
            }
            tell(s, c.ino, in_move_self, 0, null, dir);
        },
        .gone => gone(s, c.ino, dir),
    }
}

fn gone(s: *Sim, ino: InodeId, dir: bool) void {
    const node = s.currentNode();
    // A removed file that is open keeps the directory it was in, which goes
    // with it. Its inode is used again: it gets a number of its own.
    if (dir and ino < kept_base) {
        var kept = false;
        for (&removed) |*r| if (r.used and r.node == node and r.parent == ino) {
            r.parent = kept_base + keeps;
            kept = true;
        };
        if (kept) {
            for (&watches) |*w| if (w.used and w.ino == ino and instances[w.instance].node == node) {
                w.ino = kept_base + keeps;
            };
            keeps += 1;
            return;
        }
    }
    tell(s, ino, in_delete_self, 0, null, dir);
    for (&watches) |*w| if (w.used and w.ino == ino and instances[w.instance].node == node) end(s, w);
}

/// The name in slot `entry` is about to go: handles opened by it keep it.
fn keepName(s: *Sim, v: *vfs_mod.Vfs, entry: u32, ino: InodeId, parent: InodeId, name: []const u8) void {
    for (v.handles, 0..) |*h, i| {
        if (!h.used or !h.opened or h.inode != ino or h.entry != entry) continue;
        h.entry = vfs_mod.no_entry;
        const r = for (&removed) |*r| {
            if (!r.used) break r;
        } else return s.limitHit(.sys_watches, s.currentNode());
        r.* = .{ .used = true, .node = s.currentNode(), .handle = @intCast(i), .parent = parent, .len = @intCast(name.len) };
        @memcpy(r.name[0..name.len], name);
    }
}

fn removedName(node: u16, slot: u32) ?*Removed {
    for (&removed) |*r| if (r.used and r.node == node and r.handle == slot) return r;
    return null;
}

/// `mask` happened through handle `value`; `by_path`: it is of a kind that
/// `IN_EXCL_UNLINK` keeps from the directory once the name is gone.
pub fn onHandle(s: *Sim, value: u32, mask: u32, by_path: bool) void {
    const slot = s.vfs.decodeHandle(value) catch return;
    const h = &s.vfs.handles[slot];
    const dir = s.vfs.inodes[h.inode].kind == .dir;
    if (removedName(s.currentNode(), slot)) |r| {
        const at: Where = .{ .parent = r.parent, .name = r.name[0..r.len], .excluded = by_path };
        tell(s, h.inode, mask, 0, at, dir);
        if (mask & (in_close_write | in_close_nowrite) == 0) return;
        const parent = r.parent;
        r.* = .{};
        if (parent < kept_base) return;
        for (&removed) |*o| if (o.used and o.parent == parent) return;
        gone(s, parent, true);
        return;
    }
    // Removed before anybody listened: its name is not known.
    if (s.vfs.inodes[h.inode].cur_links == 0) return tell(s, h.inode, mask, 0, .{ .excluded = by_path and h.inode != vfs_mod.root_inode }, dir);
    onInode(s, h.inode, h.entry, mask);
}

/// `mask` happened to `ino`, reached by the name in slot `entry`, or by its
/// only one.
pub fn onInode(s: *Sim, ino: InodeId, entry: u32, mask: u32) void {
    const name = s.vfs.nameOf(ino, entry);
    tell(s, ino, mask, 0, if (name) |n| .{ .parent = n.parent, .name = n.name } else null, s.vfs.inodes[ino].kind == .dir);
}
