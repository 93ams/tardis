//! Commands answered without a program (`src/check/answers.zig`, plan5.md
//! item 29).

const std = @import("std");
const tardis = @import("../root.zig");
const Env = tardis.Env;
const testing = std.testing;
const gpa = testing.allocator;
const quiet: tardis.Options = .{ .iterations = 50, .report = false };

fn ask(env: *Env, argv: []const []const u8) !std.process.RunResult {
    return std.process.run(env.allocator, env.io, .{ .argv = argv });
}

fn expectRun(env: *Env, argv: []const []const u8, stdout: []const u8, stderr: []const u8, code: u8) !void {
    const r = try ask(env, argv);
    defer env.allocator.free(r.stdout);
    defer env.allocator.free(r.stderr);
    try testing.expectEqualStrings(stdout, r.stdout);
    try testing.expectEqualStrings(stderr, r.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
}

test "answers: a program that runs git in three ways needs no function" {
    const S = struct {
        fn body(env: *Env) !void {
            const git = try env.answerProgram("git", &.{
                .{ .args = &.{ "rev-parse", "HEAD" }, .stdout = "1f2e3d\n" },
                .{ .args = &.{ "push", "**" }, .stderr = "rejected\n", .exit_code = 1, .times = 1 },
                .{ .args = &.{ "push", "**" }, .spawn_error = error.AccessDenied, .times = 1 },
                .{ .args = &.{ "push", "**" } },
                .{ .args = &.{ "hash-object", "*" }, .reads_stdin = true, .stdout = "blob\n", .takes_ns = std.time.ns_per_s },
            });
            try expectRun(env, &.{ "git", "rev-parse", "HEAD" }, "1f2e3d\n", "", 0);
            try expectRun(env, &.{ "/usr/bin/git", "push" }, "", "rejected\n", 1);
            try testing.expectError(error.AccessDenied, ask(env, &.{ "git", "push", "origin", "main" }));
            try expectRun(env, &.{ "git", "push", "origin", "main" }, "", "", 0);
            try expectRun(env, &.{ "git", "push", "-f" }, "", "", 0);
            const before = env.nowNs();
            var child = try std.process.spawn(env.io, .{ .argv = &.{ "git", "hash-object", "--stdin" }, .stdin = .pipe });
            try child.stdin.?.writeStreamingAll(env.io, "some ");
            try child.stdin.?.writeStreamingAll(env.io, "text");
            child.stdin.?.close(env.io);
            child.stdin = null;
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(env.io));
            try testing.expect(env.nowNs() - before >= std.time.ns_per_s);

            try testing.expectEqual(@as(usize, 6), git.commands.len);
            for (git.commands, [_]u32{ 0, 1, 2, 3, 3, 4 }) |c, answer| try testing.expectEqual(answer, c.answer);
            try testing.expectEqualStrings("main", git.commands[2].argv[3]);
            try testing.expect(!git.commands[2].done and git.commands[3].done);
            try testing.expectEqualStrings("some text", git.commands[5].stdin);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "answers: a command that no answer fits fails the run, whatever the program does about it" {
    const S = struct {
        fn other(env: *Env) !void {
            const git = try env.answerProgram("git", &.{.{ .args = &.{"status"} }});
            try testing.expectError(error.FileNotFound, ask(env, &.{ "git", "status", "-s" }));
            try testing.expectEqual(@as(usize, 0), git.commands.len);
        }
        fn usedUp(env: *Env) !void {
            _ = try env.answerProgram("git", &.{.{ .times = 2 }});
            for (0..3) |_| expectRun(env, &.{"git"}, "", "", 0) catch {};
        }
    };
    try testing.expectError(error.UnexpectedCommand, tardis.check(gpa, S.other, quiet));
    try testing.expectError(error.UnexpectedCommand, tardis.check(gpa, S.usedUp, quiet));
}

test "answers: every run begins with all of them, and a name is answered or run, by what was said last" {
    const S = struct {
        fn hello(p: *tardis.Process) anyerror!u8 {
            try p.stdout.writeStreamingAll(p.io, "a function\n");
            return 0;
        }
        fn body(env: *Env) !void {
            _ = try env.answerProgram("x", &.{ .{ .stdout = "first\n", .times = 1 }, .{ .stdout = "then\n" } });
            try expectRun(env, &.{"x"}, "first\n", "", 0);
            try expectRun(env, &.{ "x", "y" }, "then\n", "", 0);
            try env.registerProgram("x", hello);
            try expectRun(env, &.{"x"}, "a function\n", "", 0);
            _ = try env.answerProgram("x", &.{.{ .stdout = "again\n" }});
            try expectRun(env, &.{"x"}, "again\n", "", 0);
            _ = try env.answerProgram(tardis.any_program, &.{.{ .args = &.{"--version"}, .stdout = "1.0\n" }});
            try expectRun(env, &.{ "tool", "--version" }, "1.0\n", "", 0);
        }
    };
    try tardis.check(gpa, S.body, quiet);
    var o = quiet;
    o.setup = S.body;
    o.iterations = 5;
    try tardis.check(gpa, struct {
        fn body(env: *Env) !void {
            try expectRun(env, &.{"x"}, "again\n", "", 0);
        }
    }.body, o);
}

test "answers: output larger than a pipe waits for its reader" {
    const S = struct {
        fn body(env: *Env) !void {
            const big = try env.allocator.alloc(u8, 200_000);
            defer env.allocator.free(big);
            @memset(big, 'x');
            const x = try env.answerProgram("x", &.{.{ .stdout = big }});
            var child = try std.process.spawn(env.io, .{ .argv = &.{"x"}, .stdout = .pipe });
            defer child.kill(env.io);
            try env.io.sleep(.fromSeconds(1), .awake);
            try testing.expect(!x.commands[0].done);
        }
    };
    try tardis.check(gpa, S.body, quiet);
}

test "answers: a child that calls execve has them too" {
    if (!tardis.syscall_mode_supported) return error.SkipZigTest;
    const linux = std.os.linux;
    const S = struct {
        fn status(program: [*:0]const u8, arg: [*:0]const u8) !u32 {
            const argv = [_:null]?[*:0]const u8{ program, arg };
            const envp = [_:null]?[*:0]const u8{};
            const pid: isize = @bitCast(linux.syscall0(.fork));
            if (pid == 0) {
                const rc: isize = @bitCast(linux.syscall3(.execve, @intFromPtr(program), @intFromPtr(&argv), @intFromPtr(&envp)));
                _ = linux.syscall1(.exit_group, @intCast(-rc));
                unreachable;
            }
            if (pid < 0) return error.CallFailed;
            var got: u32 = 0;
            if (linux.syscall4(.wait4, @bitCast(pid), @intFromPtr(&got), 0, 0) != @as(usize, @bitCast(pid))) return error.CallFailed;
            return got >> 8;
        }
        fn body(env: *Env) !void {
            const tool = try env.answerProgram("tool", &.{
                .{ .args = &.{"a"}, .exit_code = 3, .times = 1 },
                .{ .args = &.{"a"}, .spawn_error = error.AccessDenied },
            });
            try testing.expectEqual(@as(u32, 3), try status("/bin/tool", "a"));
            try testing.expectEqual(@as(u32, @backingInt(linux.E.ACCES)), try status("/bin/tool", "a"));
            try testing.expectEqual(@as(usize, 2), tool.commands.len);
        }
        fn unknown(env: *Env) !void {
            _ = try env.answerProgram("tool", &.{.{ .args = &.{"a"} }});
            try testing.expectEqual(@as(u32, @backingInt(linux.E.NOENT)), try status("/bin/tool", "b"));
        }
    };
    var o = quiet;
    o.mode = .syscalls;
    try tardis.check(gpa, S.body, o);
    try testing.expectError(error.UnexpectedCommand, tardis.check(gpa, S.unknown, o));
}

test "directed: a campaign with nothing to aim at says it in one line" {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var report: tardis.TargetsReport = undefined;
    try tardis.check(gpa, struct {
        fn body(_: *Env) !void {}
    }.body, .{ .iterations = 20, .report = false, .explore = .directed, .targets_report = &report });
    try report.write(&out.writer);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "\n"));
    try testing.expect(std.mem.indexOf(u8, out.written(), "nothing to aim at") != null);
}

fn failsElsewhere(env: *Env) !void {
    const git = try env.answerProgram("git", &.{ .{ .stdout = "one", .times = 1 }, .{ .stdout = "two" } });
    try testing.expectError(error.FileNotFound, std.process.run(env.allocator, env.io, .{ .argv = &.{"git"}, .cwd = .{ .path = "nowhere" } }));
    try testing.expectEqual(0, git.commands.len);
    const r = try std.process.run(env.allocator, env.io, .{ .argv = &.{"git"} });
    defer env.allocator.free(r.stdout);
    defer env.allocator.free(r.stderr);
    try testing.expectEqualStrings("one", r.stdout);
    try testing.expectEqual(1, git.commands.len);
}

test "answers: a spawn that fails for another reason leaves its answer" {
    try tardis.check(testing.allocator, failsElsewhere, .{ .iterations = 50 });
}
