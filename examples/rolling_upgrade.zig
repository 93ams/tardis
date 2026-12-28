//! Example: a replicated register whose nodes are upgraded one at a time.
//!
//! The bug class: **a new version that speaks to an old one.** Version 1 of
//! the primary forwards a write to its replica as `W <value>`. Version 2
//! forwards `S <sequence> <value>`, so that a late forward cannot undo a
//! newer one. A replica of version 1 does not know `S`, takes it for a read
//! and answers with its value. The buggy version 2 counts any answer as an
//! acknowledgment. Each version works with itself, and a replica upgraded
//! before its primary works too; the other order loses writes.
//!
//! The fix reads the answer, and falls back to `W` when it is not `OK`.
//!
//! The property: once both nodes run version 2 again, they agree.

const std = @import("std");
const tardis = @import("tardis");
const Io = std.Io;
const Env = tardis.Env;

const Variant = enum { buggy, fixed };

pub const options: tardis.Options = .{ .nodes = 3, .iterations = 200 };

const primary = 1;
const replica = 2;
const port = 7000;

const Cluster = tardis.Cluster(Variant);
const v1: Cluster.Service = .{ .name = "version 1", .run = version1 };
const v2: Cluster.Service = .{ .name = "version 2", .run = version2 };

fn version1(variant: Variant, env: *Env, node: tardis.NodeId) anyerror!void {
    return serve(env, node, 1, variant);
}

fn version2(variant: Variant, env: *Env, node: tardis.NodeId) anyerror!void {
    return serve(env, node, 2, variant);
}

/// What a node keeps on its disk: the value and the sequence number of the
/// write it is from (version 1 leaves that as it is).
const State = struct { value: u64 = 0, sequence: u64 = 0 };

fn load(io: Io) !State {
    var buf: [64]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, "register", &buf) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => |e| return e,
    };
    var words = std.mem.splitScalar(u8, text, ' ');
    return .{
        .value = try std.fmt.parseInt(u64, words.first(), 10),
        .sequence = try std.fmt.parseInt(u64, words.rest(), 10),
    };
}

/// In a new file that takes the old one's place, so that a stop in the
/// middle leaves one or the other.
fn save(io: Io, state: State) !void {
    var buf: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&buf, "{d} {d}", .{ state.value, state.sequence });
    const dir = Io.Dir.cwd();
    try dir.writeFile(io, .{ .sub_path = "register.new", .data = text });
    try dir.rename("register.new", dir, "register", io);
}

/// One request, one reply line.
fn ask(env: *Env, node: tardis.NodeId, request: []const u8, out: []u8) ![]const u8 {
    const io = env.io;
    const stream = try env.address(node, port).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var w = stream.writer(io, &.{});
    try w.interface.writeAll(request);
    var buf: [64]u8 = undefined;
    var r = stream.reader(io, &buf);
    const line = try r.interface.takeDelimiterExclusive('\n');
    @memcpy(out[0..line.len], line);
    return out[0..line.len];
}

fn serve(env: *Env, node: tardis.NodeId, version: u8, variant: Variant) !void {
    const io = env.io;
    var state = try load(io);
    var server = try env.address(node, port).listen(io, .{});
    defer server.deinit(io);
    while (true) {
        const stream = try server.accept(io);
        defer stream.close(io);
        var rbuf: [64]u8 = undefined;
        var r = stream.reader(io, &rbuf);
        const line = r.interface.takeDelimiterExclusive('\n') catch continue;
        var out: [32]u8 = undefined;
        const answer = try handle(env, node, version, variant, &state, line, &out);
        var w = stream.writer(io, &.{});
        w.interface.writeAll(answer) catch continue;
    }
}

fn handle(env: *Env, node: tardis.NodeId, version: u8, variant: Variant, state: *State, line: []const u8, out: []u8) ![]const u8 {
    var words = std.mem.splitScalar(u8, line, ' ');
    const kind = words.first();
    if (std.mem.eql(u8, kind, "W")) {
        state.value = try std.fmt.parseInt(u64, words.rest(), 10);
        if (version == 2 and node == primary) state.sequence += 1;
        try save(env.io, state.*);
        if (node == primary) try forward(env, version, variant, state.*);
        return "OK\n";
    }
    if (version == 2 and std.mem.eql(u8, kind, "S")) {
        const sequence = try std.fmt.parseInt(u64, words.next() orelse "", 10);
        if (sequence > state.sequence) {
            state.* = .{ .value = try std.fmt.parseInt(u64, words.rest(), 10), .sequence = sequence };
            try save(env.io, state.*);
        }
        return "OK\n";
    }
    // Anything else is a read.
    return std.fmt.bufPrint(out, "V {d}\n", .{state.value});
}

/// Until the replica has it.
fn forward(env: *Env, version: u8, variant: Variant, state: State) !void {
    var old_buf: [32]u8 = undefined;
    const old = try std.fmt.bufPrint(&old_buf, "W {d}\n", .{state.value});
    var new_buf: [64]u8 = undefined;
    const new = try std.fmt.bufPrint(&new_buf, "S {d} {d}\n", .{ state.sequence, state.value });
    var out: [64]u8 = undefined;
    var request = if (version == 2) new else old;
    while (true) {
        if (ask(env, replica, request, &out)) |answer| {
            // The whole difference: what is an acknowledgment?
            if (variant == .buggy or std.mem.eql(u8, answer, "OK")) return;
            request = old;
        } else |_| {
            request = if (version == 2) new else old;
            try env.io.sleep(.fromMilliseconds(5), .awake);
        }
    }
}

fn write(env: *Env, value: u64) !void {
    var request: [32]u8 = undefined;
    const text = try std.fmt.bufPrint(&request, "W {d}\n", .{value});
    var out: [64]u8 = undefined;
    // The primary may be the one that is down.
    while (true) {
        _ = ask(env, primary, text, &out) catch {
            try env.io.sleep(.fromMilliseconds(5), .awake);
            continue;
        };
        return;
    }
}

fn read(env: *Env, node: tardis.NodeId) !u64 {
    var out: [64]u8 = undefined;
    return std.fmt.parseInt(u64, (try ask(env, node, "R\n", &out))[2..], 10);
}

fn scenario(env: *Env, variant: Variant) !void {
    var cluster: Cluster = .init(env, variant, .{});
    try cluster.start(primary, v1);
    try cluster.start(replica, v1);
    // Writes go on all through the upgrade.
    var upgrade = try env.io.concurrent(Cluster.upgradeEach, .{ &cluster, v2 });
    defer upgrade.cancel(env.io) catch {};
    for (1..6) |value| {
        try write(env, value);
        try env.io.sleep(.fromMilliseconds(try env.fuzz(u8) % 50), .awake);
    }
    try upgrade.await(env.io);
    while (cluster.running(primary) == null or cluster.running(replica) == null) try env.io.sleep(.fromMilliseconds(1), .awake);
    try env.io.sleep(.fromMilliseconds(5), .awake);
    try env.always("after the upgrade both nodes have the last write", try read(env, primary) == 5 and try read(env, replica) == 5);
}

pub fn buggy(env: *Env) !void {
    return scenario(env, .buggy);
}

pub fn fixed(env: *Env) !void {
    return scenario(env, .fixed);
}

test "rolling_upgrade: a new primary takes an old replica's answer for an acknowledgment" {
    var o = options;
    o.report = false;
    try std.testing.expectError(error.AssertionFailed, tardis.check(std.testing.allocator, buggy, o));
}

test "rolling_upgrade: reading the answer keeps the nodes the same" {
    try tardis.check(std.testing.allocator, fixed, options);
}
