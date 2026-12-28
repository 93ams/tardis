//! The services of several nodes: started, stopped, restarted, and replaced
//! by another version while the others run on (plan5.md item 7, revision
//! 211). Experimental (docs/stability.md).
//!
//! A service is a function that runs until it is canceled. Each runs as a
//! process of its own on its node (`Env.spawnProcess`), so it can be asked
//! to stop, killed, or lose its machine, and what it held open is closed.
//! Two versions of a program are two functions, or one with a parameter.
//! A nemesis starts again what it crashed or killed, without being told
//! how (`Nemesis.restart` and `process_killed` go first where given).

const std = @import("std");
const tardis = @import("../root.zig");
const net = @import("../model/net.zig");
const Env = tardis.Env;
const Io = std.Io;
const NodeId = tardis.NodeId;

/// How a service ends.
pub const Stop = union(enum) {
    /// Its task is canceled, as a program is that handles `SIGTERM`; killed
    /// if it still runs after so many nanoseconds.
    ask: u64,
    /// `Env.killProcess`: what it wrote is in the page cache.
    kill,
    /// `Env.crashNode`: the machine goes down with it, and with the node's
    /// other processes. Not for node 0, where the body runs.
    crash: tardis.CrashMode,
};

pub const Options = struct {
    /// How `upgradeEach` and `restart` end a service unless told otherwise.
    stop: Stop = .{ .ask = std.time.ns_per_s },
    /// The longest a service is down in `restart`, `upgrade` and
    /// `upgradeEach`; how long is drawn.
    down_max_ns: u64 = 10 * std.time.ns_per_ms,
    /// The longest between two nodes in `upgradeEach`, while both versions
    /// run; drawn.
    between_max_ns: u64 = 200 * std.time.ns_per_ms,
    /// `upgradeEach` takes the nodes in a drawn order, not in theirs.
    any_order: bool = true,
};

/// `Context` is what every service is given: `void`, or a value or pointer
/// all of them share.
pub fn Cluster(comptime Context: type) type {
    return struct {
        env: *Env,
        context: Context,
        options: Options,
        slots: [net.nodes_limit]Slot,

        const Self = @This();

        pub const Service = struct {
            /// For the trace, and to tell versions apart.
            name: []const u8,
            /// Returns when it is canceled. An error other than
            /// `error.Canceled` fails the run, unless the service had been
            /// asked to stop.
            run: *const fn (context: Context, env: *Env, node: NodeId) anyerror!void,
        };

        const Slot = struct {
            /// What should run here; kept over a crash.
            service: ?Service = null,
            process: ?tardis.ProcessId = null,
            asked: Io.Event = .unset,
        };

        /// Keep it where it is while a service should run: they, and the
        /// nemesis, hold its address. `deinit`, or a `stop` of the last
        /// one, ends that. One cluster at a time has the nemesis's
        /// restarts: the one that started a service last.
        pub fn init(env: *Env, context: Context, options: Options) Self {
            env.sim.orderUnknown();
            return .{ .env = env, .context = context, .options = options, .slots = @splat(.{}) };
        }

        /// Kills the services that still run, and is done: for a cluster
        /// that ends before the run does.
        pub fn deinit(c: *Self) void {
            for (&c.slots) |*slot| {
                slot.service = null;
                if (slot.process) |p| c.env.killProcess(p);
            }
            c.letGo();
        }

        /// Starts `service` on `node`. It has not run yet when this
        /// returns. A node may start 15 processes in a run
        /// (`error.TooManyProcesses`), those the nemesis starts again among
        /// them; the nemesis spares a node that has started 8, and leaves
        /// the rest to the test. A service that returned should still run:
        /// it is started again with its node.
        pub fn start(c: *Self, node: NodeId, service: Service) !void {
            if (c.running(node) != null) return error.AlreadyRunning;
            c.slots[node].service = service;
            c.env.sim.services = .{ .ctx = c, .f = again };
            errdefer {
                c.slots[node].service = null;
                c.letGo();
            }
            try c.recover(node);
        }

        /// Nothing should run: the nemesis forgets this cluster.
        fn letGo(c: *Self) void {
            for (&c.slots) |*slot| if (slot.service != null) return;
            const s = c.env.sim;
            if (s.services) |have| if (have.ctx == @as(*anyopaque, @ptrCast(c))) {
                s.services = null;
            };
        }

        /// The service that runs on `node`. Null while it is down, and
        /// once it has returned.
        pub fn running(c: *const Self, node: NodeId) ?Service {
            const p = c.slots[node].process orelse return null;
            return if (c.env.sim.processRuns(p.node, p.number)) c.slots[node].service else null;
        }

        /// Ends the service of `node`, and returns when it is gone and what
        /// it had open is closed. Nothing starts it again but `start`.
        pub fn stop(c: *Self, node: NodeId, how: Stop) !void {
            c.slots[node].service = null;
            defer c.letGo();
            try c.end(node, how);
        }

        /// Ends the service of `node` and starts it again. Nothing if
        /// none should run there.
        pub fn restart(c: *Self, node: NodeId, how: Stop) !void {
            const service = c.slots[node].service orelse return;
            try c.upgrade(node, service, how);
        }

        /// Ends the service of `node` and starts `service` in its place.
        pub fn upgrade(c: *Self, node: NodeId, service: Service, how: Stop) !void {
            try c.stop(node, how);
            try c.pause(c.options.down_max_ns);
            try c.start(node, service);
        }

        /// Replaces the service of each node that should run one by
        /// `service`, one node after another, as a rolling upgrade does:
        /// in between, both versions run. The older version undoes it.
        pub fn upgradeEach(c: *Self, service: Service) !void {
            var nodes: [net.nodes_limit]NodeId = undefined;
            var len: usize = 0;
            for (&c.slots, 0..) |*slot, node| {
                if (slot.service == null) continue;
                nodes[len] = @intCast(node);
                len += 1;
            }
            const d = &c.env.sim.decider;
            for (0..len) |i| {
                if (i != 0) try c.pause(c.options.between_max_ns);
                // The benign decision takes the next in order.
                const k = if (c.options.any_order) i + @as(usize, @intCast(d.uniform(.fault, len - i))) else i;
                const node = nodes[k];
                std.mem.copyBackwards(NodeId, nodes[i + 1 .. k + 1], nodes[i..k]);
                nodes[i] = node;
                // Stopped by another task meanwhile.
                if (c.slots[node].service == null) continue;
                try c.upgrade(node, service, c.options.stop);
            }
        }

        /// Starts the service of `node` again if it should run and does
        /// not: after a crash the test made itself (`Env.crashNode`,
        /// `Env.killProcess`). A nemesis does so for its own.
        pub fn recover(c: *Self, node: NodeId) !void {
            const slot = &c.slots[node];
            if (c.running(node) != null) return;
            // Killed: its port is free once its exit has run. That one's:
            // another task may start the next meanwhile.
            if (slot.process) |p| try c.gone(p, null);
            const service = slot.service orelse return;
            if (c.alive(node)) return; // another task was faster
            slot.asked = .unset;
            slot.process = try c.env.spawnProcess(node, main, .{ c.context, c.env, node, service.run, &slot.asked });
            c.env.sim.record(.note, node, slot.process.?.number, 0, service.name);
        }

        fn alive(c: *const Self, node: NodeId) bool {
            const p = c.slots[node].process orelse return false;
            return c.env.processAlive(p);
        }

        fn end(c: *Self, node: NodeId, how: Stop) !void {
            const slot = &c.slots[node];
            const process = slot.process;
            switch (how) {
                .ask => |ns| if (c.alive(node)) {
                    const p = process.?;
                    slot.asked.set(c.env.io);
                    try c.gone(p, c.env.nowNs() +| ns);
                    if (c.env.processAlive(p)) c.env.killProcess(p);
                },
                .kill => if (process) |p| c.env.killProcess(p),
                .crash => |mode| {
                    if (node == 0) @panic("tardis: a cluster cannot crash node 0, where the body runs");
                    c.env.crashNode(node, mode);
                },
            }
            if (process) |p| try c.gone(p, null);
        }

        /// Waits until `p`, killed or asked to end, is gone, or until
        /// `deadline`.
        fn gone(c: *Self, p: tardis.ProcessId, deadline: ?u64) !void {
            var ns: u64 = std.time.ns_per_us;
            while (c.env.processAlive(p)) : (ns = @min(2 * ns, std.time.ns_per_ms)) {
                const now = c.env.nowNs();
                if (deadline) |d| {
                    if (now >= d) return;
                    ns = @min(ns, d - now);
                }
                try c.env.io.sleep(.fromNanoseconds(ns), .awake);
            }
        }

        fn pause(c: *Self, max_ns: u64) !void {
            const ns = c.env.sim.decider.range(.fault, 0, max_ns);
            if (ns != 0) try c.env.io.sleep(.fromNanoseconds(ns), .awake);
        }

        /// The process: the service as a task, and this one to cancel it.
        fn main(context: Context, env: *Env, node: NodeId, run: *const fn (Context, *Env, NodeId) anyerror!void, asked: *Io.Event) anyerror!void {
            var by_itself = false;
            var service = try env.io.concurrent(serve, .{ context, env, node, run, asked, &by_itself });
            asked.wait(env.io) catch {};
            const result = service.cancel(env.io);
            // Asked to stop: whatever its end was called, it is one.
            if (by_itself) try result;
        }

        fn serve(context: Context, env: *Env, node: NodeId, run: *const fn (Context, *Env, NodeId) anyerror!void, asked: *Io.Event, by_itself: *bool) anyerror!void {
            defer {
                by_itself.* = !asked.isSet();
                asked.set(env.io);
            }
            try run(context, env, node);
        }

        /// `number`: the process the nemesis killed, which may be none of
        /// the cluster's; null if the node crashed.
        fn again(ctx: *anyopaque, node: NodeId, number: ?u8) anyerror!void {
            const c: *Self = @ptrCast(@alignCast(ctx));
            if (number) |n| if (c.slots[node].process == null or c.slots[node].process.?.number != n) return;
            try c.recover(node);
        }
    };
}
