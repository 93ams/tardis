//! Random sequences of operations against a model (plan5.md item 3,
//! revision 207). Experimental (docs/stability.md).
//!
//! The test says what an operation is, how to make one on the code under
//! test, and what a correct answer is; `run` draws the sequences, one task
//! or several, with crashes if asked, and checks every answer. The model is
//! one of `tardis.lin`'s (its file header says what it declares), so the
//! same model serves one task, several at once, and crashes.
//!
//! Shrinking finds a short sequence because every operation is a decision
//! of its own, and one whose decision is the least value is not made.
//! Its draws, and those of all it does, are keyed by its place in the
//! sequence and not by what was drawn before (`Sim.KeyScope`), so leaving
//! one out changes no other.

const std = @import("std");
const tardis = @import("../root.zig");
const lin = tardis.lin;
const Env = tardis.Env;
const Io = std.Io;

/// How much `run` does.
pub const Options = struct {
    /// The most operations each task makes (before each crash, and after
    /// the last).
    ops_max: u32 = 20,
    /// Tasks that make operations at the same time.
    tasks: u32 = 1,
    /// The most crashes of node 0 in a run. Needs a model with `crash` and
    /// a system with `restart`. One comes at a drawn file operation of the
    /// operations before it, or after the last of them.
    crashes_max: u32 = 0,
    /// Null: drawn.
    crash_mode: ?tardis.CrashMode = .power_loss,
    /// A crash comes within this many file operations.
    crash_within: u32 = 60,
    /// What an error from `apply` is: a failure of the check, or an
    /// operation that may have taken effect or not (for a check that
    /// injects errors).
    errors: enum { fail, unknown } = .fail,
};

/// Draws operations and makes them on `system`, then checks every answer
/// against `Model`, a model of `tardis.lin`. `system` is a pointer to a
/// type that declares:
///   `fn apply(s: *S, io: std.Io, input: Model.Input) anyerror!Model.Output`,
///   with crashes, `fn restart(s: *S, env: *Env) anyerror!void`: node 0
///     crashed, with every task and open file of `apply`; open the system
///     again from what is on the disk (what `s` held in memory is lost to
///     a real program: reset it),
///   optionally `fn generate(g: *tardis.Generator) error{OutOfMemory}!Model.Input`,
///     to draw an operation; without it one is drawn as `env.fuzz` draws a
///     value of its type. Few keys and few values find more than many.
/// Fails with `error.NotLinearizable` when no order of the operations gives
/// the answers seen (with one task and no crash the only order is the one
/// they were made in), or with the error of `apply`.
pub fn run(env: *Env, comptime Model: type, system: anytype, options: Options) !void {
    const S = @typeInfo(@TypeOf(system)).pointer.child;
    const W = Workload(Model, S);
    if (options.tasks == 0) @panic("tardis: a workload needs a task");
    const can_crash = comptime @hasDecl(Model, "crash") and @hasDecl(S, "restart");
    if (options.crashes_max > 0 and !can_crash) @panic("tardis: a workload with crashes needs a model with fn crash and a system with fn restart");

    const s = env.sim;
    s.orderUnknown();
    var w: W = .{
        .env = env,
        .system = system,
        .options = options,
        // Not the node's heap: the history outlives its crashes.
        // Nor freed here: a run that ends in a deadlock never returns.
        .history = .initRecorded(s.fuzz_arena.allocator(), env.linRecorder()),
    };
    // Two workloads of one body draw apart.
    var call = s.callScope();
    defer call.end();

    w.drawLeftOut();
    // What follows a crash that does not come does not come either.
    for (0..options.crashes_max + 1) |i| {
        var scope = s.keyScope(scope_base + @as(u32, @intCast(i)));
        defer scope.end();
        var g = s.generator();
        const crash = can_crash and i < options.crashes_max and g.uniform(2) != 0;
        const crashes = env.nodeCrashCount(0);
        if (crash) s.armCrash(0, 0, null, options.crash_within, options.crash_mode);
        try w.operations();
        if (w.failed) |err| {
            if (w.failed_op == null or !w.prints()) return err;
            std.debug.print("tardis: workload: its operations up to there:\n", .{});
            w.history.dumpAll();
            return err;
        }
        if (can_crash) {
            if (crash and env.nodeCrashCount(0) == crashes) if (s.crash_at) |c| {
                // Too few operations for it: it comes now, as the next one
                // begins.
                s.armCrash(0, 0, 0, 1, c.mode);
                var group: Io.Group = .init;
                defer group.cancel(env.io);
                try group.concurrent(env.io, W.lookAtRoot, .{env.io});
                try group.await(env.io);
            };
            // Not this crash, if a nemesis's came first.
            if (crash and !s.chaosArmed()) s.crash_at = null;
            if (env.nodeCrashCount(0) != crashes) {
                try w.history.crash(0);
                try system.restart(env);
            }
        }
        if (!crash) break;
    }
    switch (try lin.check(s.gpa, Model, &w.history, .{})) {
        .linearizable => {},
        .not_linearizable => |v| {
            if (s.shrunk_shown) std.debug.print("tardis: workload: the operations of the shrunk run:\n", .{});
            if (w.prints()) w.history.dump(v);
            return error.NotLinearizable;
        },
        .unknown => return error.LinearizabilityUnknown,
    }
}

/// Above the numbers of a task's children, whose keys share the space.
const scope_base = 0x8000_0000;

fn Workload(comptime Model: type, comptime S: type) type {
    return struct {
        const W = @This();
        /// The operations' kinds, for a model whose input is a tagged union.
        const kinds: ?type = switch (@typeInfo(Model.Input)) {
            .@"union" => std.meta.Tag(Model.Input),
            else => null,
        };

        env: *Env,
        system: *S,
        options: Options,
        history: lin.History(Model),
        /// Kinds this run does not make (swarm testing): a bug that needs
        /// many of one kind in a row is otherwise rarely reached.
        left_out: std.StaticBitSet(kinds_max) = .empty,
        failed: ?anyerror = null,
        failed_op: ?usize = null,
        /// The check itself is canceled, and `operations` with it.
        canceled: bool = false,

        const kinds_max = if (kinds) |K| std.enums.values(K).len else 0;

        fn drawLeftOut(w: *W) void {
            if (!w.env.sim.config.swarm) return;
            var g = w.env.sim.generator();
            for (0..kinds_max) |i| {
                if (g.uniform(4) == 3) w.left_out.set(i);
            }
            if (w.left_out.count() == kinds_max) w.left_out = .empty;
        }

        fn isLeftOut(w: *const W, input: Model.Input) bool {
            const K = kinds orelse return false;
            const tag: K = input;
            for (std.enums.values(K), 0..) |k, i| {
                if (tag == k) return w.left_out.isSet(i);
            }
            unreachable;
        }

        fn prints(w: *const W) bool {
            return w.env.sim.config.report or w.env.sim.shrunk_shown;
        }

        fn operations(w: *W) !void {
            const io = w.env.io;
            var group: Io.Group = .init;
            defer group.cancel(io);
            for (0..w.options.tasks) |i| try group.concurrent(io, client, .{ w, @as(u32, @intCast(i)) });
            group.await(io) catch |err| {
                w.canceled = true;
                return err;
            };
        }

        fn client(w: *W, id: u32) Io.Cancelable!void {
            for (0..w.options.ops_max) |i| {
                var scope = w.env.sim.keyScope(scope_base + @as(u32, @intCast(i)));
                defer scope.end();
                if (w.options.tasks > 1) tardis.yield();
                if (w.failed != null) return;
                w.operation(id) catch |err| {
                    if (err == error.Canceled and w.canceled) return error.Canceled;
                    if (w.failed == null) w.failed = err;
                    return;
                };
            }
        }

        fn operation(w: *W, id: u32) anyerror!void {
            var g = w.env.sim.generator();
            // The least value: this one is not made.
            if (g.uniform(8) == 0) return;
            const input: Model.Input = if (comptime @hasDecl(S, "generate")) try S.generate(&g) else try g.value(Model.Input);
            if (w.isLeftOut(input)) return;
            const op = try w.history.invoke(id, input);
            const output: Model.Output = w.system.apply(w.env.io, input) catch |err| {
                if (err == error.Canceled and w.canceled) return err;
                if (w.options.errors == .unknown) return;
                if (w.failed_op == null) w.failed_op = op;
                if (w.prints()) {
                    std.debug.print("tardis: workload: operation #{d}{s}, by client {d}, failed: {any}: {s}\n", .{ op, if (w.env.sim.shrunk_shown) " of the shrunk run" else "", id, input, @errorName(err) });
                }
                return err;
            };
            w.history.ok(op, output);
        }

        fn lookAtRoot(io: Io) Io.Cancelable!void {
            const d = Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true }) catch return;
            d.close(io);
        }
    };
}
