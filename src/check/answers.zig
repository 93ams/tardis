//! Commands answered without a program (plan5.md item 29): what a spawn of
//! a name gives, by its arguments: output and an exit code, or an error of
//! the spawn. `Env.answerProgram` registers them. Experimental
//! (docs/stability.md).

const std = @import("std");
const Sim = @import("../sim/Sim.zig");
const Allocator = std.mem.Allocator;

/// What one command gives.
pub const Answer = struct {
    /// The arguments after the program's name. `"*"` is any one argument,
    /// and `"**"`, as the last, any number. Null: whatever they are.
    args: ?[]const []const u8 = null,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    exit_code: u8 = 0,
    /// Reads its standard input to the end before it answers
    /// (`Command.stdin`). A program that does not, as most, is gone when a
    /// slow parent writes to it.
    reads_stdin: bool = false,
    /// It works for so long before it answers.
    takes_ns: u64 = 0,
    /// The spawn fails with this, and nothing runs.
    spawn_error: ?std.process.SpawnError = null,
    /// Given so many times, and then the next answer that fits; 0 is any
    /// number of times.
    times: u32 = 0,
};

/// A command that was spawned, and which answer it had.
pub const Command = struct {
    /// With the program's name, as it was spawned.
    argv: []const []const u8,
    answer: u32,
    /// With `Answer.reads_stdin`, once it has read it.
    stdin: []const u8 = "",
    /// It has written its output and returned. False for one that was
    /// killed before, that nobody read from, or that failed to spawn.
    done: bool = false,
    /// The answers it was one of.
    of: *Answered,
};

/// The answers of one name, for one run.
pub const Answered = struct {
    /// Every command so far, in the order they were spawned, also those
    /// whose spawn an answer made fail.
    commands: []const *const Command = &.{},

    sim: *Sim,
    name: []const u8,
    answers: []Answer,
    given: []u32,
    list: std.ArrayList(*Command) = .empty,

    /// In the run's own memory, with copies of all it is given.
    pub fn init(s: *Sim, name: []const u8, answers: []const Answer) !*Answered {
        const a = s.fuzz_arena.allocator();
        const own = try a.create(Answered);
        const copies = try a.dupe(Answer, answers);
        for (copies) |*x| {
            if (x.args) |args| x.args = try dupeAll(a, args);
            x.stdout = try a.dupe(u8, x.stdout);
            x.stderr = try a.dupe(u8, x.stderr);
        }
        const given = try a.alloc(u32, answers.len);
        @memset(given, 0);
        own.* = .{ .sim = s, .name = try a.dupe(u8, name), .answers = copies, .given = given };
        return own;
    }

    /// For a spawn (`Sim.Answering`): the command it is, or its error.
    pub fn pick(ctx: *anyopaque, argv: []const []const u8) std.process.SpawnError!*anyopaque {
        const x: *Answered = @ptrCast(@alignCast(ctx));
        const s = x.sim;
        s.orderAll();
        const which: u32 = for (x.answers, 0..) |*answer, i| {
            if (answer.times != 0 and x.given[i] == answer.times) continue;
            if (answer.args) |want| if (!fits(want, argv[1..])) continue;
            break @intCast(i);
        } else {
            if (s.config.report and s.daemon_error == null) say(argv, x.answers.len);
            // The run fails, whatever the program makes of the error.
            s.daemonFailed(error.UnexpectedCommand);
            return error.FileNotFound;
        };
        const command = x.add(argv, which) catch return error.SystemResources;
        x.given[which] += 1;
        return x.answers[which].spawn_error orelse command;
    }

    /// The spawn that `picked` was for has failed: the answer is there for
    /// the next one.
    pub fn back(picked: *anyopaque) void {
        const command: *Command = @ptrCast(@alignCast(picked));
        const x = command.of;
        std.debug.assert(x.list.items[x.list.items.len - 1] == command);
        x.list.items.len -= 1;
        x.commands = @ptrCast(x.list.items);
        x.given[command.answer] -= 1;
    }

    fn add(x: *Answered, argv: []const []const u8, which: u32) !*Command {
        const a = x.sim.fuzz_arena.allocator();
        const command = try a.create(Command);
        command.* = .{ .argv = try dupeAll(a, argv), .answer = which, .of = x };
        try x.list.append(a, command);
        x.commands = @ptrCast(x.list.items);
        return command;
    }
};

fn dupeAll(a: Allocator, list: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |from, *to| to.* = try a.dupe(u8, from);
    return out;
}

fn fits(want: []const []const u8, args: []const []const u8) bool {
    for (want, 0..) |w, i| {
        if (i == want.len - 1 and std.mem.eql(u8, w, "**")) return true;
        if (i == args.len) return false;
        if (!std.mem.eql(u8, w, "*") and !std.mem.eql(u8, w, args[i])) return false;
    }
    return want.len == args.len;
}

fn say(argv: []const []const u8, count: usize) void {
    std.debug.print("tardis: no answer (of {d}) is left for the command:", .{count});
    for (argv) |arg| std.debug.print(" \"{f}\"", .{std.zig.fmtString(arg)});
    std.debug.print("\n", .{});
}

/// The program of an answered command: `p` is a `*tardis.Process`.
pub fn run(p: anytype, command: *Command) !u8 {
    const x = command.of;
    const answer = &x.answers[command.answer];
    var buf: [512]u8 = undefined;
    if (answer.reads_stdin) {
        var r = p.stdin.readerStreaming(p.io, &buf);
        command.stdin = try r.interface.allocRemaining(x.sim.fuzz_arena.allocator(), .unlimited);
    }
    if (answer.takes_ns > 0) try p.io.sleep(.fromNanoseconds(answer.takes_ns), .awake);
    if (answer.stdout.len > 0) try p.stdout.writeStreamingAll(p.io, answer.stdout);
    if (answer.stderr.len > 0) try p.stderr.writeStreamingAll(p.io, answer.stderr);
    command.done = true;
    return answer.exit_code;
}

test "arguments fit" {
    const t = std.testing;
    try t.expect(fits(&.{ "a", "*" }, &.{ "a", "b" }));
    try t.expect(!fits(&.{ "a", "*" }, &.{"a"}));
    try t.expect(!fits(&.{"a"}, &.{ "a", "b" }));
    try t.expect(fits(&.{ "a", "**" }, &.{"a"}));
    try t.expect(fits(&.{ "a", "**" }, &.{ "a", "b", "c" }));
    try t.expect(fits(&.{}, &.{}) and !fits(&.{}, &.{"a"}));
    try t.expect(!fits(&.{ "**", "a" }, &.{ "b", "c", "a" }));
}
