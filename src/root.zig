//! TARDIS: deterministic simulation testing for Zig `std.Io` programs.
//!
//! The user guide is `docs/guide.md`; `plan.md` is the design record.
//! Entry points:
//!
//! * `check(gpa, body, options)`: run `body(*Env)` across many seeds and
//!   personas; report a replayable failure.
//! * `sim(gpa, options)`: the same, as a plain `while (s.step()) |env|` loop.
//! * `Env`: the simulated world handed to the test body (`env.io`, `env.dir`,
//!   `env.allocator`, fault injection, crashes, fuzz input, assertions).

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// The simulator itself. Internal: not covered by docs/stability.md.
pub const Sim = @import("sim/Sim.zig");
/// The seam an optional security layer plugs into (plan2.md §2.2).
/// Internal: not covered by docs/stability.md.
pub const sec_seam = @import("sim/sec_seam.zig");
/// `src/sim/sec_default.zig`, or `tardis_sec` under `TARDIS_SEC=1` (seam 4).
const sec_default = @import("tardis_sec_default");
/// True when this build attaches a security layer to every simulator whose
/// options name none (`TARDIS_SEC=1 zig build test`, seam 4).
pub const security_by_default = @TypeOf(sec_default.default_security) != @TypeOf(null);
/// Decisions drawn from the seed. Internal: not covered by docs/stability.md.
pub const decide = @import("sim/decide.zig");
/// The fault plan; `FaultOptions` and `OpKind` are public. Internal: not covered by docs/stability.md.
pub const fault = @import("sim/fault.zig");
/// The filesystem model; `Persona` and `CrashMode` are public. Internal: not covered by docs/stability.md.
pub const vfs = @import("model/vfs.zig");
/// Structure-aware input; `Generator` is public.
pub const fuzz = @import("search/fuzz.zig");
/// The trace ring. Internal: not covered by docs/stability.md.
pub const trace = @import("sim/trace.zig");
/// Shrinking. Internal: not covered by docs/stability.md.
pub const shrink = @import("search/shrink.zig");
/// Guided exploration. Internal: not covered by docs/stability.md.
pub const explore = @import("search/explore.zig");
const directed = @import("search/directed.zig");
/// What `Options.explore = .directed` reached (`Options.targets_report`).
/// Experimental (docs/stability.md).
pub const TargetsReport = directed.Report;
pub const Target = directed.Listed;
pub const TargetStatus = directed.Status;
pub const TargetOutcome = directed.Outcome;
/// What a crash left of what was unsynced (`TargetOutcome.survival`).
/// Experimental (docs/stability.md).
pub const CrashSurvival = directed.Survival;
const edges_mod = @import("search/edges.zig");
const Branching = @import("search/branch.zig").Branching;
const places_mod = @import("search/places.zig");
/// Two targets in one run (`TargetsReport.pairs`).
pub const TargetPairs = directed.Pairs;
/// The code whose edges directed exploration goes for
/// (`Options.edge_scope`), and what it reached (`TargetsReport.edges`).
/// Experimental (docs/stability.md).
pub const EdgeScope = edges_mod.Scope;
pub const EdgesReport = edges_mod.Report;
pub const EdgeTarget = edges_mod.Target;
pub const EdgeStatus = edges_mod.Status;
/// Whether this build of TARDIS carries edge counters (its module was
/// built with `fuzz = true`, for an ELF or Mach-O target).
/// Experimental (docs/stability.md).
pub const edges_instrumented = edges_mod.instrumented;
const persist = @import("search/persist.zig");
const crash = @import("sim/crash.zig");
const alloc_mod = @import("sim/alloc.zig");
const tasktls = @import("sim/tasktls.zig");

/// Whether `Options.task_locals` can be used on this target (Linux and
/// Windows; any target in a single-threaded build).
pub const task_locals_supported = tasktls.supported;
pub const lin = @import("check/lin.zig");
/// Random sequences of operations against a model (`workload.run`).
/// Experimental (docs/stability.md).
pub const workload = @import("check/workload.zig");
/// What told a failure from the nearest run that passes
/// (`ShrinkReport.explanation`). Experimental (docs/stability.md).
pub const explain = @import("check/explain.zig");
/// An HTTP service and an object store that fail as real ones do.
/// Experimental (docs/stability.md).
pub const services = @import("check/services.zig");
/// Runs held to a TLA+ specification by TLC. Experimental
/// (docs/stability.md).
pub const tla = @import("check/tla.zig");
const answers_mod = @import("check/answers.zig");
/// What a command gives (`Env.answerProgram`). Experimental
/// (docs/stability.md).
pub const Answer = answers_mod.Answer;
/// The answers of a program and the commands that had them
/// (`Env.answerProgram`). Experimental (docs/stability.md).
pub const Answered = answers_mod.Answered;
const page = @import("check/page.zig");
/// The services of several nodes, and rolling upgrades. Experimental
/// (docs/stability.md).
pub const cluster = @import("check/cluster.zig");
/// Experimental (docs/stability.md).
pub const Cluster = cluster.Cluster;
pub const elle = @import("check/elle.zig");
pub const ledger = @import("check/ledger.zig");
/// Hostile peers for testing a protocol server, and their oracles
/// (docs/guide.md §10, "Hostile peers"). Experimental (docs/stability.md).
pub const peer = @import("check/peer.zig");
const oracle = @import("check/oracle.zig");
const forkserver = @import("sim/forkserver.zig");
const hostspeed = @import("sim/hostspeed.zig");
const syscalls = @import("sim/syscalls.zig");
const sysstep = @import("sim/sysstep.zig");
const syssignal = @import("sim/syssignal.zig");
const tsc = @import("sim/tsc.zig");
const vdso = @import("sim/vdso.zig");
const sysemu = @import("sim/sysemu.zig");

/// Whether `Options.virtual_tsc` answers `rdtsc` on this target (Linux
/// x86_64).
pub const virtual_tsc_supported = tsc.supported;

/// Whether `Options.trap_syscalls` traps on this target (Linux x86_64).
pub const trap_syscalls_supported = syscalls.supported;

/// Whether `Options.mode = .syscalls` exists on this target (Linux x86_64).
/// The kernel must also have syscall user dispatch (Linux 5.11): where it
/// does not, `check` returns `error.SyscallModeUnsupported`.
pub const syscall_mode_supported = syscalls.supported;

/// Whether system-call mode works here and now: the target has it and the
/// running kernel has syscall user dispatch. For a test to skip on.
pub fn syscallModeAvailable() bool {
    return syscalls.available();
}

/// Whether system-call mode can run threads here: code under test that
/// calls `pthread_create` or `std.Thread.spawn`. It needs, beside
/// `syscallModeAvailable`, a processor and a kernel that let user code set
/// the thread pointer (FSGSBASE: 2012 and Linux 5.9). Where it is false,
/// starting a thread is a stray call. Experimental (docs/stability.md).
pub fn syscallThreadsAvailable() bool {
    return syscalls.threadsAvailable();
}

/// The seed of the first run of the latest `check` whose crash dropped a
/// task inside a system call in system-call mode, if any (on several
/// workers, the first noted). Process-wide: two `check`s running at once
/// on two threads share it. A C library's
/// state outlives runs: later runs may inherit a lock or state that run
/// left behind, and a failure report says so. (A daemon parked when a
/// run ends is normal for a server, and not counted.) Experimental (docs/stability.md).
pub fn droppedInCallSeed() ?u64 {
    return syscalls.droppedInCallSeed();
}

/// How the code under test reaches the simulation.
pub const SimMode = enum {
    /// Through `env.io`: the code does its I/O with `std.Io`. Every
    /// platform; the default.
    std_io,
    /// Through its own system calls as well: direct `std.os.linux` calls,
    /// `std.posix`, a C library. The simulator answers the file, clock,
    /// sleep and randomness calls of `src/sim/sysemu.zig`; any other call
    /// that is not the harness's own fails the run with
    /// `error.StraySyscall`. `env.io` and `env.dir` work as before, on the
    /// same simulated files. Linux on x86_64 (`syscall_mode_supported`);
    /// elsewhere `check` returns `error.SyscallModeUnsupported`.
    /// Experimental (docs/stability.md).
    syscalls,
};

/// The root directory as a descriptor for system-call mode: what
/// `AT_FDCWD` also means there. Experimental (docs/stability.md).
pub const syscall_root_fd: i32 = 0x7FFF_FFFF;

/// Whether `Options.fork` forks on this target (Linux; macOS and the BSDs
/// with libc). Elsewhere the same iterations run in-process.
pub const fork_supported = forkserver.supported;
/// The most `Options.nodes` can be.
pub const nodes_max = net.nodes_limit;
pub const Histogram = ledger.Histogram;
/// The network model; `NetOptions` and `NodeId` are public. Internal: not covered by docs/stability.md.
pub const net = @import("model/net.zig");
/// Atomics that the simulator schedules around, with store buffers for
/// weak orderings (`sim/atomic.zig`).
pub const atomic = @import("sim/atomic.zig");
const signal_mod = @import("sim/signal.zig");
/// Locks with scheduling points, and `sync.point` (`sim/sync.zig`,
/// revision 187). Experimental (docs/stability.md).
pub const sync = @import("sim/sync.zig");
const assert = std.debug.assert;

pub const Persona = vfs.Persona;
pub const CrashMode = vfs.CrashMode;
pub const OpKind = fault.OpKind;
/// Rules on operations (`Env.calls`, revision 177). Experimental (docs/stability.md).
pub const rules = @import("sim/rules.zig");
const omit = @import("sim/omit.zig");
pub const CallKind = rules.Kind;
pub const CallMatch = rules.Match;
pub const CallCount = rules.Count;

/// What `Calls.expect` expects of the operations it matches that succeed
/// (revision 182). Experimental (docs/stability.md).
pub const CallExpect = struct {
    /// At least this many by the end of the run (per boot: in its last
    /// boot). Checked only when the body passed.
    at_least: u32 = 0,
    /// At most this many; checked as each succeeds. Null: no limit.
    at_most: ?u32 = null,
    /// Each must come after an operation `after` matches that succeeded.
    after: ?CallAfter = null,
    /// Counts and order start again at a crash that reboots a node: for an
    /// expectation on no node, any (`crashAndReboot` in either mode, which
    /// reboots them all, or one node's crash); for one on a node
    /// (`CallMatch.node`), that node's. Its `after` starts again with it.
    /// A process's own crash (`crashAt` naming a process) is not a reboot.
    per_boot: bool = false,
};

/// The operations that must come first (`CallExpect.after`).
pub const CallAfter = struct {
    kind: CallKind,
    match: CallMatch = .{},
    /// One since the previous operation the expectation matched, rather
    /// than one at all before it.
    each: bool = false,
};
pub const FaultOptions = fault.FaultOptions;
/// What `Calls.damage` does to a page. Experimental (docs/stability.md).
pub const DiskDamage = rules.Damage;
pub const Limits = Sim.Limits;
pub const Schedule = Sim.Schedule;
pub const Ppm = decide.Ppm;
/// What a draw decides (`Verdict.Counterexample.uses`,
/// `ExhaustiveResult.unenumerated_classes`). Experimental
/// (docs/stability.md).
pub const DrawClass = decide.DrawClass;
pub const Generator = fuzz.Generator;
pub const NodeId = net.NodeId;

/// A signal, by Linux's names and numbers (`Env.signalProcess`).
/// Experimental (docs/stability.md).
pub const Signal = signal_mod.Signal;

/// A process: its node, and its number there. From 1 for one
/// `Env.spawnProcess` started; the node's own is 0; a program
/// `std.process.spawn` started has one of its own (`Env.processOf`). Experimental (docs/stability.md).
pub const ProcessId = struct {
    node: NodeId,
    number: u8,

    /// What `getpid` says in it (system-call mode).
    pub fn pid(p: ProcessId) i32 {
        return sysemu.pidOf(p.node, p.number);
    }
};
pub const NetOptions = net.Options;
/// How a link differs from the others (`NetOptions.links`,
/// `Env.shapeLink`). Experimental (docs/stability.md).
pub const LinkShape = net.LinkShape;
/// Experimental (docs/stability.md).
pub const LinkRule = net.LinkRule;

/// `Options.campaign_seed` unless a test sets its own: every check of every
/// test run draws the same run seeds from it, so a suite's results repeat.
pub const default_campaign_seed: u64 = 0x7A2D_1500_0000_0001;

/// Registers rules on operations (`Env.calls`). A rule is matched against
/// every operation of its kind the code under test makes, in `std.Io` mode
/// and in system-call mode alike; harness tasks are never matched. The
/// rules of a run are forgotten at its end. Experimental (docs/stability.md).
///
/// ```zig
/// env.calls().fail(.sync, .{ .path = "data/*.wal" }, error.InputOutput, .{ .times = 1 });
/// env.calls().delay(.open, .{ .path = "etc/**" }, 5 * std.time.ns_per_ms, .{});
/// ```
pub const Calls = struct {
    sim: *Sim,

    /// Operations of `kind` that `m` matches fail with `err`. `err` must be
    /// an error of every operation of the kind (`File.SyncError` for
    /// `.sync`, both of `Dir.DeleteFileError` and `Dir.DeleteDirError`
    /// for `.delete`, and so on), checked at compile time. In system-call
    /// mode it reaches the program as the errno the emulator gives that
    /// error.
    pub fn fail(c: Calls, comptime kind: CallKind, m: CallMatch, comptime err: anyerror, count: CallCount) void {
        comptime checkRuleError(kind, err);
        checkRuleMatch(kind, m);
        c.sim.addRule(kind, m, .{ .fail = err }, count);
    }

    /// Operations of `kind` that `m` matches wait `ns` of virtual time
    /// first (other tasks run). An operation on a handle waits before its
    /// handle is looked up, so a close or a crash during the wait is seen.
    pub fn delay(c: Calls, comptime kind: CallKind, m: CallMatch, ns: u64, count: CallCount) void {
        checkRuleMatch(kind, m);
        c.sim.addRule(kind, m, .{ .delay_ns = ns }, count);
    }

    /// Reads or writes (`kind` is `.read` or `.write`, or for a stream
    /// `.recv` or `.send`, revision 179) that `m` matches move half the
    /// bytes asked for, as a short transfer the program must loop on
    /// (revision 178).
    pub fn short(c: Calls, comptime kind: CallKind, m: CallMatch, count: CallCount) void {
        comptime if (kind != .read and kind != .write and kind != .recv and kind != .send) @compileError("tardis: a short rule is for .read, .write, .recv or .send");
        checkRuleMatch(kind, m);
        c.sim.addRule(kind, m, .short, count);
    }

    /// A `sync` that `m` matches, of a file with changed pages, puts one
    /// of them wrong on the disk and succeeds (`DiskDamage`; the rates
    /// are `FaultOptions.disk_lost_ppm` and the two after it). Which page
    /// is drawn. A `sync` with nothing to write is not counted.
    /// Experimental (docs/stability.md).
    ///
    /// ```zig
    /// env.calls().damage(.{ .path = "data/*.db" }, .lost, .{ .times = 1 });
    /// ```
    pub fn damage(c: Calls, m: CallMatch, how: DiskDamage, count: CallCount) void {
        checkRuleMatch(.sync, m);
        c.sim.addRule(.sync, m, .{ .damage = how }, count);
    }

    /// A read of a file that `m` matches returns its bytes with one bit
    /// changed, the file unharmed (the rate is
    /// `FaultOptions.read_flip_ppm`). A read of no bytes is not counted.
    /// Experimental (docs/stability.md).
    pub fn flip(c: Calls, m: CallMatch, count: CallCount) void {
        checkRuleMatch(.read, m);
        c.sim.addRule(.read, m, .{ .damage = .flipped }, count);
    }

    /// Expects the operations of `kind` that `m` matches and that succeed
    /// (return without an error) to be as many as `e` says, each after
    /// what it says (revision 182). They are matched as rules are, by
    /// the code under test's tasks only, from now to the end of the run.
    /// One that breaks the order, or goes past `at_most`, fails the run
    /// with `error.ExpectationFailed` whatever the body returns after it;
    /// `at_least` is checked when the body has passed. An expectation with
    /// `after` takes two of the run's 32 rules and expectations.
    ///
    /// As for rules, a path on `.read`, `.write`, `.sync` or `.set_length`
    /// reaches only files opened after the expectation (and its `after`)
    /// was registered: register it first. A read at the end of a file
    /// counts. In system-call mode the sync after an `O_SYNC` or `O_DSYNC`
    /// write is the emulator's, inside the write, and is not a `.sync`.
    ///
    /// ```zig
    /// calls.expect(.rename, .{ .path = "data/current" }, .{ .at_least = 1, .after = .{ .kind = .sync, .match = .{ .path = "data/current.tmp" }, .each = true } });
    /// ```
    pub fn expect(c: Calls, comptime kind: CallKind, m: CallMatch, e: CallExpect) void {
        checkRuleMatch(kind, m);
        if (e.after) |a| checkRuleMatch(a.kind, a.match);
        if (e.at_least == 0 and e.at_most == null and e.after == null) @panic("tardis: an expectation with no .at_least, .at_most or .after expects nothing");
        if (e.at_most) |most| if (most < e.at_least) @panic("tardis: an expectation's .at_most is below its .at_least");
        c.sim.addExpect(kind, m, .{
            .at_least = e.at_least,
            .at_most = e.at_most orelse std.math.maxInt(u32),
            .each = if (e.after) |a| a.each else false,
            .per_boot = e.per_boot,
        }, if (e.after) |a| .{ a.kind, a.match } else null);
    }

    /// Another program holds the files `path` matches (a pattern, as a
    /// rule's, written with `/`) open without sharing them for `ns` of
    /// virtual time from now, as an antivirus scanner, an indexer, a
    /// backup or an editor does on Windows (plan4.md R5, revision 186).
    /// What follows is a sharing violation, an error only NTFS has; on
    /// every other persona this does nothing, since an open file refuses
    /// no one there, so a test that runs on several personas keeps one
    /// body. On `windows_ntfs`, while a file that exists is held:
    /// - `openFile`, `statFile` and a `createFile` that is not exclusive
    ///   fail with `error.FileBusy`, after `std.Io` has tried as it does
    ///   on Windows: 14 times, sleeping 0, 1, 2, 4 ... 2048 ms between
    ///   them (4.095 s; a cancel ends the wait). If the program lets go
    ///   meanwhile, the try after that goes through;
    /// - `rename` fails the same way with the file as its source, and
    ///   with `error.AccessDenied` onto it; so `createFileAtomic` makes
    ///   its temporary file and fails at `replace`;
    /// - `deleteFile` fails with `error.FileBusy` at once.
    /// A handle the test already holds goes on working, and `access`, an
    /// exclusive `createFile` (`PathAlreadyExists`) and a path that names
    /// no file are as without it.
    ///
    /// The pattern is matched when an operation is made, against the path
    /// as the operation wrote it: a file made later whose path matches is
    /// held too (with `data/*`, the temporary file of `createFileAtomic`,
    /// which then fails as a rename's source and is left behind), and a
    /// file reached through a link is held by the link's path. The files
    /// are those on the node of the task that calls this. A power loss on
    /// the node ends it, and the run's end; a crash of the process under
    /// test alone does not. `std.math.maxInt(u64)`: for the rest of the
    /// run. In a check in system-call mode (its `env.dir` calls too) an
    /// open, an unlink and a rename fail at once with `EBUSY` (a rename
    /// onto the file: `EACCES`), since the retries are `std.Io`'s;
    /// `stat`, `access` and `truncate` by path are not refused. Not
    /// modelled: a program that shares deletion, `readLink`, hard links,
    /// permissions, starting a held program, and directories. 8 at a
    /// time. The model itself never gives this error for the test's own
    /// handles, which Zig opens sharing everything
    /// (`Persona.mandatoryLocks`). Experimental (docs/stability.md).
    ///
    /// ```zig
    /// env.calls().heldByAnother("data/*.db", 200 * std.time.ns_per_ms);
    /// ```
    pub fn heldByAnother(c: Calls, path: []const u8, ns: u64) void {
        if (c.sim.vfs.persona != .windows_ntfs) return;
        c.sim.addHold(path, ns);
    }

    /// System-call mode: a system call the simulation does not answer,
    /// by its number on the target (x86_64: `sysfs` is 139), returns
    /// `value` instead of failing the run with `error.StraySyscall`
    /// (plan4.md R3, revision 183). `value` is what the kernel would
    /// return: a result, or an error `E` as `-E` (above -4096). The rule
    /// answers every such call of the run from now on, whatever its
    /// arguments, and writes nothing to the program's memory, so it suits
    /// calls whose whole answer is the number returned. A call the
    /// simulation answers itself never reaches the rule (`getuid`,
    /// `getpid` and the like), nor does one a run makes without leaving
    /// the simulation, which still goes to the kernel (memory: `brk`,
    /// `mprotect`, `munmap`, `madvise`, an anonymous `mmap`;
    /// `exit_group`, `prctl`), nor the signal calls (`rt_sigaction` and
    /// the like, `sim/syssignal.zig`): the rule is then never
    /// used, and nothing says so. Nor do the harness's own calls. For a
    /// call a rule answers, the real kernel is never asked. A later answer
    /// for a number replaces the earlier one. Not portable: a panic
    /// outside system-call mode. Refused: the numbers of `open`, `openat`,
    /// `openat2`, `creat`, `mmap` and `futex`, whose answer is a
    /// descriptor or memory a number cannot stand for, and some of which
    /// the harness makes itself (a crash report opening
    /// `/proc/self/exe`): for a file, `strayFile`.
    ///
    /// ```zig
    /// env.calls().strayReturns(139, 0); // sysfs
    /// ```
    pub fn strayReturns(c: Calls, number: u32, value: i64) void {
        if (!c.sim.config.emulate_syscalls) @panic("tardis: an answer for a stray call needs system-call mode (Options.mode = .syscalls)");
        if (value <= -4096) @panic("tardis: a stray call's answer is a result or an error -1 to -4095");
        switch (number) {
            2, 257, 437, 85, 9, 202 => @panic("tardis: open, openat, openat2, creat, mmap and futex are not answered by a number (Calls.strayFile gives a file)"),
            else => {},
        }
        c.sim.addStray(number, @bitCast(value), "", "");
    }

    /// System-call mode: an open for reading of `path`, a file of the
    /// host's own trees (under `/proc`, `/sys` or `/dev`, which the
    /// simulated file system does not hold), gives a read-only file with
    /// `contents` (copied) instead of failing the run with
    /// `error.StraySyscall` (revision 183). The path is compared as
    /// written. It replaces what the simulation itself says of that path
    /// (the `/proc` files it answers, the ones it reports missing). Only
    /// an open: a `stat` or an `access` of the path is still a stray, and
    /// so is an open that writes, or one with `O_PATH`. A file anywhere else is the simulated
    /// file system's: make it with `env.dir`. All such files of a run
    /// hold at most 8192 bytes together. A later file for a path replaces
    /// the earlier one; a descriptor already open on it reads the new
    /// contents at its next read from the start.
    ///
    /// ```zig
    /// env.calls().strayFile("/proc/self/cgroup", "0::/\n");
    /// ```
    pub fn strayFile(c: Calls, path: []const u8, contents: []const u8) void {
        if (!c.sim.config.emulate_syscalls) @panic("tardis: an answer for a stray call needs system-call mode (Options.mode = .syscalls)");
        const host = for ([_][]const u8{ "/proc/", "/sys/", "/dev/" }) |prefix| {
            if (std.mem.startsWith(u8, path, prefix)) break true;
        } else false;
        if (!host) @panic("tardis: a stray file is one under /proc, /sys or /dev; any other is the simulated file system's (env.dir)");
        if (std.mem.eql(u8, path, "/dev/urandom") or std.mem.eql(u8, path, "/dev/random")) @panic("tardis: the random devices are the simulation's own");
        c.sim.addStray(null, 0, path, contents);
    }

    /// Expects no operation of `kind` that `m` matches to succeed.
    pub fn expectNone(c: Calls, comptime kind: CallKind, m: CallMatch) void {
        c.expect(kind, m, .{ .at_most = 0 });
    }
};

fn ruleErrorSets(comptime kind: CallKind) []const type {
    const Dir = std.Io.Dir;
    const File = std.Io.File;
    const Op = std.Io.Operation;
    return switch (kind) {
        .open => &.{File.OpenError},
        .create => &.{ File.OpenError, Dir.CreateFileAtomicError },
        .open_dir => &.{Dir.OpenError},
        .stat => &.{ Dir.StatFileError, Dir.AccessError },
        .read => &.{ File.ReadPositionalError, Op.FileReadStreaming.Error },
        .write => &.{ File.WritePositionalError, Op.FileWriteStreaming.Error },
        .set_length => &.{File.SetLengthError},
        .sync => &.{File.SyncError},
        .mkdir => &.{ Dir.CreateDirError, Dir.CreateDirPathError, Dir.CreateDirPathOpenError },
        .delete => &.{ Dir.DeleteFileError, Dir.DeleteDirError },
        .rename => &.{ Dir.RenameError, Dir.RenamePreserveError },
        .link => &.{ Dir.HardLinkError, File.HardLinkError, Dir.SymLinkError },
        .chmod => &.{Dir.SetFilePermissionsError},
        .connect => &.{std.Io.net.IpAddress.ConnectError},
        .accept => &.{std.Io.net.Server.AcceptError},
        .send => &.{ Op.NetWrite.Error, Op.NetSend.Error },
        .recv => &.{ Op.NetRead.Error, Op.NetReceive.Error },
        .lookup => &.{std.Io.net.HostName.LookupError},
        .hard_link => &.{ Dir.HardLinkError, File.HardLinkError },
        .clone => &.{CloneError},
        .spawn => &.{std.process.SpawnError},
    };
}

/// A field the kind never has would make a rule that never matches: refused.
fn checkRuleMatch(kind: CallKind, m: CallMatch) void {
    const file = kind.onFile();
    if (m.path != null and !file) std.debug.panic("tardis: a rule's .path is for file kinds (.{s})", .{@tagName(kind)});
    if (m.host != null and kind != .lookup) std.debug.panic("tardis: a rule's .host is for .lookup (.{s})", .{@tagName(kind)});
    if ((m.peer_node != null or m.port != null) and (file or kind == .lookup)) std.debug.panic("tardis: a rule's .peer_node and .port are for network kinds (.{s})", .{@tagName(kind)});
    if (m.peer_node != null and kind == .accept) @panic("tardis: an accept knows no peer before it completes: match it by .port");
}

fn checkRuleError(comptime kind: CallKind, comptime err: anyerror) void {
    inline for (ruleErrorSets(kind)) |E| {
        if (!fault.hasError(E, @errorName(err)))
            @compileError("tardis: error." ++ @errorName(err) ++ " is not an error of every ." ++ @tagName(kind) ++ " operation (not of " ++ @typeName(E) ++ ")");
    }
}

/// What a `check` runs: how many iterations, on which filesystem personas,
/// with which faults, and how it explores, reports and replays. Every field
/// has a default, so `.{}` is a campaign of 100 iterations on one persona;
/// `.quick`, `.thorough` and `.nightly` are the same with another size.
pub const Options = struct {
    /// Replay exactly this run seed (one iteration per persona). When null,
    /// the `TARDIS_SEED` environment variable is consulted (in tests).
    seed: ?u64 = null,
    /// Seed from which per-iteration run seeds are derived.
    campaign_seed: u64 = default_campaign_seed,
    iterations: u32 = 100,
    personas: []const Persona = &.{.linux_ext4},
    /// Probability of switching tasks at each `std.Io` call.
    preempt_ppm: Ppm = 250_000,
    /// How the next task is chosen: `.random` (with probability
    /// `preempt_ppm` the next task is drawn again among those that can
    /// run) or `.pct` (priorities with a few change points; see
    /// `Schedule`). `docs/measurements.md`
    /// compares them on the bug benchmark.
    schedule: Schedule = .random,
    /// `.pct`: the depth of ordering bug aimed at (1 to 8). A run changes
    /// a priority at `pct_depth - 1` points.
    pct_depth: u8 = 3,
    /// `.pct`: the number of steps among which those points are drawn;
    /// 0 lets each run draw a length (16 to 16,384). `exhaustive` does
    /// not use `schedule`: it enumerates the random schedule's choices.
    /// Under `.pct` a runnable task can wait 4,096 steps
    /// (`Sim.pct_spin_max`) before the task above it is made to give
    /// way, so an `expectProgress` bound in steps should be above that.
    pct_steps: u32 = 0,
    /// Probability that `io.async` runs the task inline.
    async_inline_ppm: Ppm = 200_000,
    /// Draw each latency of a file operation or a message from a few
    /// classes, not from its whole range: the least, the greatest, and one
    /// just before, at and just after each time something is already due (a
    /// task's deadline, a message's arrival, a connection's fault). For
    /// `exhaustive` and `verify`, which cannot enumerate a range: with the
    /// classes a search covers those latencies and says nothing of the
    /// ones between. `outcomes_max` does not apply to them: each thing due
    /// adds three. A replay token holds only under the setting it was
    /// found with. Under it no step that draws a latency commutes with
    /// another (`ExhaustiveOptions.reduce`). Experimental
    /// (docs/stability.md).
    latency_classes: bool = false,
    /// Draw a random subset of fault classes per iteration.
    swarm: bool = true,
    faults: FaultOptions = .{},
    limits: Limits = .{},
    /// After a successful body, fail on open handles, live tasks, or live allocations.
    leak_check: bool = true,
    /// Re-run every Nth iteration and compare trace hashes (0 disables).
    determinism_check_every: u32 = 16,
    epoch_offset_ns: u64 = 1_700_000_000 * std.time.ns_per_s,
    /// Model owners and permission bits (revision 212): a file keeps the
    /// bits it was made with or given, less the umask, and an operation
    /// its user may not do fails with `error.AccessDenied` (`EACCES`) or
    /// `error.PermissionDenied` (`EPERM`), as on Linux. Programs run as
    /// user and group 1000 with umask 0o022 unless `Env.setUser` says
    /// otherwise, and the root directory is theirs. False: every file is
    /// 0644 and every directory 0755, a change of them is accepted and
    /// changes nothing, and nobody is refused anything. The NTFS persona
    /// is as with false: its access lists are not modelled. Experimental
    /// (docs/stability.md).
    permissions: bool = false,
    /// Simulated nodes, each with its own filesystem, address
    /// (`10.0.0.(n+1)`) and clock. The test body runs on node 0. At most
    /// 128 (`nodes_max`); at most 32 with a security layer attached,
    /// which a check with more refuses with a panic. Each node costs
    /// about a megabyte with the default limits (`docs/measurements.md`).
    nodes: u8 = 1,
    net: NetOptions = .{},
    /// Print failure reports (seed, recent events, replay command) to stderr.
    /// Disable for tests that expect a failure.
    report: bool = true,
    /// On failure, shrink to the fewest natural decisions that still fail
    /// the same way, and print a replay token (M3).
    shrink: bool = true,
    /// At most this many runs of shrinking (`TARDIS_SHRINK_RUNS`; 0 there
    /// turns shrinking off).
    shrink_runs_max: u32 = 2000,
    /// At most this many seconds of shrinking, by the wall clock; 0 for no
    /// limit (`TARDIS_SHRINK_SECONDS`). A shrink cut off by it reports the
    /// smallest failing run it had found, which replays as any shrunk run
    /// does; which run that is depends on the machine's speed.
    shrink_seconds_max: u32 = 0,
    /// Decisions recorded per run while shrinking; larger runs are not shrunk.
    shrink_decisions_max: u32 = 1 << 18,
    shrink_report: ?*ShrinkReport = null,
    /// Run a shrunk failure again without each decision it keeps, to say
    /// what it needs and to show it beside the nearest run that passes: up
    /// to 33 runs more. Null: when the failure is printed. The result is
    /// in `ShrinkReport.explanation`. Experimental (docs/stability.md).
    explain: ?bool = null,
    /// Run this replay token once instead of a campaign (`TARDIS_REPLAY`
    /// does the same from the environment).
    replay: ?[]const u8 = null,
    /// Fuzzy replay: when the token passes as written, try it with its
    /// decisions moved by up to this many draws within their task and
    /// stream (`TARDIS_REPLAY_FUZZY` does the same from the environment).
    /// Code that has changed since the token was made may draw once more
    /// or once less before the decisions that mattered, which moves their
    /// keys; a decision that is moved keeps the value it had. 0: off. The
    /// first failure found is returned, whatever its error: the token does
    /// not say which error it stood for.
    replay_fuzzy: u8 = 0,
    replay_report: ?*ReplayReport = null,
    /// How iterations choose their decisions (M3).
    explore: Explore = .random,
    /// Corpus entries kept by guided exploration.
    corpus_max: u32 = 256,
    explore_report: ?*ExploreReport = null,
    /// Filled by a check with `explore = .directed`: the targets, reached
    /// and open (revision 197). Experimental (docs/stability.md).
    targets_report: ?*TargetsReport = null,
    /// With `explore = .directed`, in a build with edge counters: the code
    /// whose edges are targets too (revision 202). A build without them
    /// reports that they were not measured (docs/guide.md, "Edges").
    /// Experimental (docs/stability.md).
    edge_scope: []const EdgeScope = &.{},
    /// With `explore = .directed`: what else is a target.
    directed: DirectedOptions = .{},
    /// A directory where a campaign keeps what it learned for the next
    /// one (`search/persist.zig`): the runs that failed, which the next
    /// campaign runs first and drops once they pass, and with
    /// `explore = .guided` the corpus and the coverage it reached, so
    /// exploration goes on where it stopped. In tests
    /// `TARDIS_CORPUS_DIR` sets it. Null: nothing is kept. A seed or
    /// replay token still replays without it.
    corpus_dir: ?[]const u8 = null,
    /// The file's name in `corpus_dir`. By default the name of the
    /// function that called `check` (the test) when the program has
    /// debug info, or else of `body`, followed by a hash of `personas`,
    /// `nodes`, `mode` and `workers`, so two checks in one test keep two
    /// files. Two checks that share a name share a file: harmless (each
    /// run still replays from its token) but it dilutes both corpora.
    corpus_name: ?[]const u8 = null,
    /// With `corpus_dir`: a campaign stopped before its end (a job's time
    /// limit, a crash, a failure) goes on in the next where it stopped,
    /// rather than from iteration 0. The campaign keeps, in its corpus
    /// file, the first of its iterations not yet run (every
    /// `resume_save_ns`, and when it stops); the next campaign that is the
    /// same one (the same seeds and salt, iterations, personas and
    /// `explore`) runs the kept failures first, as always, then the rest of
    /// its iterations from there, with the seeds they would have had. One
    /// that ran to its end leaves nothing to resume: the same campaign
    /// again runs its kept failures and no iteration (it says so), so a
    /// job cut off and run again spends its time on what is left; another
    /// salt, or this off, runs it all again. Off by default: a resumed
    /// campaign does not run again the iterations that passed before,
    /// perhaps against other code. In
    /// tests `TARDIS_RESUME=1` sets it. On one worker in this process
    /// only: a campaign on several (`workers`), on the fork server (`fork`
    /// with `setup`), or under the security layer (whose evidence counts
    /// the runs of the process as the campaign's) starts at 0 and keeps no
    /// progress. (A random campaign that runs on one thread whatever
    /// `workers` says, in system-call mode with libc, keeps it.) With `explore = .guided` the corpus is saved with the
    /// progress, so it goes on too, though not in the very order an
    /// unbroken campaign's would; so are the failures `keep_going` found.
    /// A resumed campaign does not check `sometimes` (its earlier part may
    /// have seen it true, and that is not kept): a check that is always
    /// cut off never has it checked. One that fails with
    /// `SometimesNeverTrue` keeps no progress, and the next runs it all.
    resume_campaign: bool = false,
    /// How often, at most, a campaign with `resume_campaign` saves its
    /// progress (0: after every iteration).
    resume_save_ns: u64 = 10 * std.time.ns_per_s,
    /// A text file of the failures this check has found, to commit with
    /// the tests (revision 189): one replay token a line, the shrunk run's
    /// where the failure was shrunk, with the error it failed with after
    /// a `#`. A check that fails adds its token (a line that is there
    /// already is not added again); every check runs the file's tokens
    /// before its campaign, and one that fails fails the check, as a
    /// failing iteration does, without being shrunk again. A token that
    /// passes stays: unlike the failed runs of `corpus_dir`, which are
    /// dropped once they pass, these are regression tests, and a line
    /// goes when someone deletes it. A line that fails ends the check
    /// there, under `keep_going` too, and its run counts as a run of the
    /// check (a `sometimes` it makes true is true). The path is from the working
    /// directory (the project's root under `zig build test`); its
    /// directories are made. Lines that are empty or begin with `#` are
    /// comments, a token of a persona the check does not run is passed
    /// over, and one that does not parse is named and passed over.
    ///
    /// A token pins a run by its seed and the decisions that matter, so
    /// it keeps failing only while the code draws the same decisions on
    /// the way: after an edit that adds or removes a draw it may pass
    /// though the bug is still there (`replay_fuzzy` looks nearby). Not
    /// run under `seed` or `replay`, which replay one run. Read and
    /// written with `corpus_io` (tests: `std.testing.io`); elsewhere
    /// nothing is read or kept without it. Experimental
    /// (docs/stability.md).
    regressions: ?[]const u8 = null,
    /// The `std.Io` that reads and writes the corpus file and writes
    /// the trace files of `trace_dir`. Tests use `std.testing.io` when
    /// this is null; elsewhere nothing is kept or written without it.
    corpus_io: ?std.Io = null,
    /// A directory where a failure leaves a page to read,
    /// `<test>-<persona>-<seed>.html`, and its trace: the last 4,096
    /// events of the failing run (`limits.trace_ring_len` if that is
    /// more), in the format of `traceJson` (`docs/trace.md`), in
    /// `<test>-<persona>-<seed>.trace.json`, and of the shrunk run in
    /// `...shrunk.trace.json` (a name that is taken gets a number). A continuous-integration job uploads the
    /// directory (`docs/reproducing.md`). In tests `TARDIS_TRACE_DIR`
    /// sets it for every check that left this null, and then only a
    /// failure that is reported (`report`) leaves files: a test that
    /// expects its failure leaves none. Null and no variable: no file.
    trace_dir: ?[]const u8 = null,
    /// A file to write the operations this check's runs made (plan4.md
    /// R4, revision 184), as commented-out `env.calls().expect(...)`
    /// lines to start a test's expectations from. A line is for one kind
    /// of operation on one node and one path (a handle's: the path it was
    /// opened by; a rename counts in the line of each of its two paths),
    /// one host name, or one peer (a connect: and its port; an accept: its
    /// port), with one more line for all the network operations of a
    /// kind; it gives the fewest and the most that succeeded in one run,
    /// counted as an expectation with that match counts them. In tests
    /// `TARDIS_RECORD_CALLS=<file>` sets it for every check that left this
    /// null. The first check of a process that records to a file replaces
    /// it, and later ones add to it (past 32 files in one process, a
    /// check adds to what is there). Runs are counted until one fails;
    /// that run and the shrinking after it are not, and a check with no
    /// run to count writes nothing. Recording runs the check on one
    /// worker, in this process, with no warm start; it draws nothing and
    /// adds no event to a run's trace. Paths are as they were written, not
    /// made into patterns (one with `*` or `?` is marked: pasted, it is a
    /// pattern); 256 lines at most, and the file says how many counts that
    /// left out: a name of the run's own choosing (the temporary file of
    /// `createFileAtomic`) makes a line in every run and fills them, and
    /// an operation on a handle whose open was not recorded (one the
    /// simulation's own code made) is left out. Not grouped by where in
    /// the code a call was made. Written with
    /// `corpus_io` (tests: `std.testing.io`). `check` only: not the loop
    /// form (`Simulation`). Experimental (docs/stability.md).
    record_calls: ?[]const u8 = null,
    /// Threads for the campaign (M5), each with its own simulator. Results
    /// (which failure is reported, `sometimes` outcomes) do not depend on
    /// thread timing. Guided exploration with several workers runs in
    /// epochs (`epoch_iterations`) and gives the same results for any
    /// number of workers above one.
    ///
    /// In system-call mode a program that links libc has processes instead
    /// of threads (revision 225): the C library is the process's, not a
    /// simulator's. Each is a fork of this one as the campaign begins, so
    /// what the body writes to memory of its own stays there, and a fault
    /// that only comes after many runs in one process may come with one
    /// worker and not with several. (This process alone, with the security
    /// layer attached, with `resume_campaign`, or when it has threads of
    /// its own.) `fork` is off in that mode.
    workers: u32 = 1,
    /// Asks Windows for full speed, for this process and until it ends
    /// (revision 226). Windows runs a program in the background, as one
    /// started by an editor or a script is, at a lower clock and on the
    /// smaller cores: campaigns took two to four times as long on the
    /// machine measured. It costs the power that Windows meant to save.
    /// `TARDIS_FULL_SPEED=1` asks for a whole test run. Nothing elsewhere.
    full_speed: bool = false,
    /// Guided exploration on several workers: each epoch's iterations are
    /// planned from one corpus snapshot. Smaller epochs feed new coverage
    /// back sooner; larger ones keep more threads busy.
    epoch_iterations: u32 = 64,
    /// A deterministic warm-up run before every iteration's body with a fixed
    /// setup seed (the same state every time); the body then continues with
    /// the iteration's own seed. Lets `fork` reuse one warm-up (M5).
    setup: ?SetupFn = null,
    /// Automatic chaos -> heal schedule (M4): every iteration starts this
    /// nemesis before its body and heals (`Env.heal`) after a drawn duration
    /// of virtual time. The body runs its workload, calls `env.awaitHeal()`,
    /// then checks recovery (for example with `env.eventually`).
    chaos: ?Chaos = null,
    /// Run `setup` once per persona and `fork()` a child per iteration
    /// (Linux; elsewhere the same iterations run in-process with identical
    /// results). Applies to `explore = .random` with `workers = 1`, and
    /// not in system-call mode (`mode = .syscalls`), whose iterations run
    /// in this process: a forked child is not trapped.
    fork: bool = false,
    /// With `setup`, in-process: keep a snapshot of what setup left and
    /// start later iterations from it instead of running setup again, when
    /// setup left only files, clock steps, host names and time passed
    /// (`Sim.Warm`). The iterations are the same either way; false runs
    /// setup every time, with one difference: the disk pages setup wrote
    /// stay taken in a warm run when the body deletes or overwrites them,
    /// so a body that fills the disk is refused sooner. One snapshot is
    /// kept per persona. No run starts warm under guided exploration,
    /// chaos or a security layer.
    warm_restore: bool = true,
    warm_report: ?*WarmReport = null,
    /// Filled when the check ends: how many of its runs had tasks that
    /// came between one another (`InterleaveReport`), what the warning a
    /// passing check prints when none had is about.
    interleave_report: ?*InterleaveReport = null,
    /// Fail a run with `error.StraySyscall` when its code makes a real
    /// system call: it asked the kernel for the time, random bytes, a file
    /// or a socket instead of going through `env.io`, so the run no longer
    /// depends on its seed alone. Linux on x86_64 (syscall user dispatch,
    /// Linux 5.11); ignored elsewhere, in forked iterations and in `sim`'s
    /// loop form. Left null, the environment
    /// decides: `TARDIS_TRAP_SYSCALLS=1` turns it on for every check of a
    /// test run that did not say. `false` keeps it off whatever the
    /// environment says, for a check whose body makes real calls on
    /// purpose (system-call mode traps regardless). Experimental (docs/stability.md).
    trap_syscalls: ?bool = null,
    /// How the code under test reaches the simulation: through `env.io`
    /// alone (`.std_io`, the default), or through its own system calls as
    /// well (`.syscalls`, Linux on x86_64). See `SimMode`. System-call mode
    /// implies `trap_syscalls`, runs iterations in this process whatever
    /// `fork` says, and does not apply to `sim`'s loop form. `.syscalls` is
    /// experimental (docs/stability.md).
    mode: SimMode = .std_io,
    /// How many processors system-call mode tells the code under test it
    /// has (`sched_getaffinity`, and through it `sysconf`, C++'s
    /// `hardware_concurrency`, Rust's `available_parallelism`), 1 to 64
    /// (a value outside is taken as the nearer end).
    /// The same answer on every machine, so a runtime that sizes itself by
    /// the count (a thread pool, tokio's workers) is the same size
    /// everywhere. It changes what the program is told and nothing else:
    /// its threads are simulated tasks, one running at a time, whatever
    /// the count. Experimental (docs/stability.md).
    processors: u8 = 1,
    /// Probability that a thread of the code under test (system-call mode)
    /// is stopped between two instructions, decided each time it goes on
    /// after a system call and after such a stop. What another thread does
    /// then falls in the middle of what this one did to shared memory: a
    /// critical section without its lock, a lock-free structure that is
    /// not. Off (0), a thread runs from one system call to the next alone.
    /// The body, and tasks of `env`, are never stopped so. Slow: each
    /// instruction before a stop costs about a microsecond. A replay stops
    /// at the same instruction as long as the program runs the same ones: a
    /// library that keeps something from run to run (an allocator's cache)
    /// may need `prime`. Join every thread, also when the body fails: one
    /// stopped inside a lock of the process (`std.testing.allocator`'s) and
    /// then left keeps it for ever. `exhaustive` and `verify` do not. Experimental
    /// (docs/stability.md).
    thread_preempt_ppm: Ppm = 0,
    /// The most instructions before such a stop; how many is drawn, few as
    /// often as many (each power of two as likely as the next).
    thread_preempt_instructions: u32 = 10_000,
    /// The memory model of `tardis.atomic.Value`: `.tso`, x86's, or
    /// `.c11`, what C11's orderings allow and x86 does not show (ARM does):
    /// a flag stored with `.release` and read with `.monotonic` no longer
    /// says that what was stored before it is seen. Use the types of
    /// `tardis.sync` with it: an uncontended `std.Io.Mutex`, `Event` or
    /// `Queue` is not seen by the simulator, and would seem to order
    /// nothing. Experimental
    /// (docs/stability.md).
    atomics: atomic.Model = .tso,
    /// Run the body once before any run that counts, and throw that run
    /// away: its result, its trace and whatever it prints. For code with
    /// state it sets up once in the life of the process and cannot reset
    /// (a C library's tables for looking host names up, a lazily built
    /// cache): without it the first run of a seed does that work and no
    /// later one does, so the first run differs from its own replay and
    /// `check` fails with `error.NonDeterministic`. The run is made inside
    /// the simulation, with seed 0, before the first run of each simulator:
    /// by `check`, a replay, `traceHash`, `traceJson` and `exhaustive`
    /// alike, so a failure found after it replays after it; once on each
    /// worker's thread, and once in each forked iteration. It counts for
    /// nothing (`sometimes`, a security layer's tallies), except that with
    /// `warm_restore` it is the run that captures.
    /// What the once-only work read in that run stays for the process: a
    /// fault injected into it may be remembered.
    prime: bool = false,
    /// Answer `rdtsc` and `rdtscp` with the run's virtual time in
    /// nanoseconds (plus the number of reads so far), so code that times
    /// itself with the processor's counter follows the seed. Linux on
    /// x86_64 (`PR_SET_TSC`); ignored elsewhere, in forked iterations and
    /// in `sim`'s loop form. Experimental (docs/stability.md).
    virtual_tsc: bool = false,
    /// Fill each block freed through `env.allocator` with `0xAA`, so code
    /// that reads it after the free reads that instead of what it left
    /// there, the same on every replay; and check the fill when the block
    /// is given back for reuse (after 4,096 later frees on its node), when
    /// its node crashes and when the run ends: a block found changed fails
    /// the run with `error.WriteAfterFree`. Off, a freed block keeps its
    /// bytes until it is reused, and a read after the free reads the old
    /// value. With a security layer the layer fills freed blocks itself and
    /// this is not done. docs/guide.md §2.
    poison_freed: bool = true,
    /// `threadlocal` variables each task has its own copy of, given as
    /// their bytes (`std.mem.asBytes(&x)`) on the thread that calls
    /// `check`. Without this every task of a run shares the thread's one
    /// copy, as they share the one thread. Each task starts with the
    /// values the variables had on the calling thread when `check` began,
    /// and the thread a run is made on gets its own back when it ends.
    /// Naming any turns `warm_restore` off. At most 64; a variable that is not
    /// a `threadlocal` of the program panics. On a target that cannot
    /// tell one (`task_locals_supported`: Linux and Windows are supported)
    /// `check` returns `error.TaskLocalsUnsupported`. docs/threads.md.
    task_locals: []const []u8 = &.{},
    /// Set by `check` from `task_locals` for the simulators of its worker
    /// threads; not for callers. Internal: not covered by
    /// docs/stability.md.
    task_locals_resolved: ?tasktls.Resolved = null,
    /// Set by `strength` alone.
    omit: ?omit.Job = null,
    /// An optional security layer such as `tardis_sec` (plan2.md §2.2).
    /// A violation it reports fails the run with `error.SecurityViolation`.
    security: ?sec_seam.Security = null,
    /// Certification campaigns: do not stop at the first failure. Every
    /// failing run is reported, shrunk and logged here (up to
    /// `FailureLog.entries_max`; later ones are counted), the campaign runs
    /// to its last iteration, and `check` then returns the first failure's
    /// error. With `workers > 1` (random exploration) or `fork`, workers and
    /// forked children only note which runs failed; this thread then re-runs,
    /// reports, shrinks and logs the lowest `FailureLog.entries_max` of them
    /// in iteration order, so the log is the same for any number of workers.
    /// Guided exploration on several workers still stops at the first
    /// failure.
    keep_going: ?*FailureLog = null,

    /// Presets (plan3.md C7): `tardis.check(gpa, body, .quick)`. Each is
    /// the defaults with a campaign of another size; a test that needs one
    /// more option starts from one: `var o: tardis.Options = .thorough;`.
    /// Most tests pass `.{}` and let `TARDIS_PRESET` choose (see `Preset`).
    ///
    /// While writing a test: seconds, not coverage.
    pub const quick: Options = .{ .iterations = Preset.quick.iterations() };
    /// Before a release, or for a test of something subtle.
    pub const thorough: Options = .{ .iterations = Preset.thorough.iterations() };
    /// A scheduled job: long, and guided by coverage. With
    /// `TARDIS_CORPUS_DIR` it goes on where the last one stopped.
    pub const nightly: Options = .{ .iterations = Preset.nightly.iterations(), .explore = .guided };
};

/// `TARDIS_PRESET=quick|thorough|nightly` (in tests) sizes every check
/// whose `iterations` is 100, the default: it gets the preset's. A check
/// with any other number keeps it, so a test that needs exactly 5
/// iterations has them. A check that writes `.iterations = 100` cannot be
/// told from one that left it out and is sized too: a test that needs its
/// 100 (to find a planted bug, say) should ask for 101, or not run under
/// `quick`. With `nightly`, a check whose `explore` is the default also
/// gets guided exploration, unless it uses `fork` or `keep_going`, which
/// guided exploration would change. `TARDIS_ITERATIONS_SCALE` then
/// multiplies the result as before.
pub const Preset = enum {
    quick,
    thorough,
    nightly,

    /// Iterations per persona a check of this size runs.
    pub fn iterations(p: Preset) u32 {
        return switch (p) {
            .quick => 20,
            .thorough => 1000,
            .nightly => 10_000,
        };
    }

    /// Fills in what `o` left at its default.
    pub fn apply(p: Preset, o: *Options) void {
        const defaults: Options = .{};
        if (o.iterations == defaults.iterations) o.iterations = p.iterations();
        if (p == .nightly and o.explore == defaults.explore and !o.fork and o.keep_going == null) o.explore = .guided;
    }
};

/// `Env.expectProgress`: how long a run may go without progress. A limit
/// of 0 is not checked; at least one must be set.
pub const ProgressBound = struct {
    /// Virtual time. Catches retries that sleep between attempts.
    within_ns: u64 = 0,
    /// Simulated operations (file, network and atomic operations: every
    /// point where the simulator may switch tasks) and scheduling points.
    /// Catches tasks that spin without sleeping, where virtual time stands
    /// still. Reading a clock or drawing random bytes is not a step, and
    /// neither is code that calls nothing.
    within_steps: u64 = 0,
};

/// `Options.keep_going`: the failures of a campaign that ran to the end.
pub const FailureLog = struct {
    /// Failures logged in full; later ones are only counted (`dropped`).
    pub const entries_max = 32;
    /// The longest replay token an entry holds; a longer one is left empty
    /// and the run replays from its `seed`.
    pub const token_bytes_max = 1024;

    /// One failing run of the campaign.
    pub const Entry = struct {
        iteration: u32,
        persona: Persona,
        seed: u64,
        err: anyerror,
        /// The token pins the shrunk run (else the run as found).
        shrunk: bool,
        token_buf: [token_bytes_max]u8,
        token_len: u16,

        /// The run's replay token (`Options.replay`, `TARDIS_REPLAY`); empty when
        /// it did not fit.
        pub fn token(e: *const Entry) []const u8 {
            return e.token_buf[0..e.token_len];
        }
    };

    entries: [entries_max]Entry = undefined,
    len: u32 = 0,
    /// Failing runs beyond `entries_max`: counted, not shrunk or logged.
    dropped: u32 = 0,

    /// The logged failures, in the order of the campaign. (That is by
    /// iteration, but under `.directed` and `.branching`, where a run has
    /// the iteration of the one it was made from.)
    pub fn slice(l: *const FailureLog) []const Entry {
        return l.entries[0..l.len];
    }

    /// How many runs failed, logged or not.
    pub fn failures(l: *const FailureLog) u32 {
        return l.len + l.dropped;
    }

    /// The logged failure of the run with this seed.
    pub fn bySeed(l: *const FailureLog, seed: u64) ?*const Entry {
        for (l.slice()) |*e| if (e.seed == seed) return e;
        return null;
    }
};

var replay_command_state: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 being read, 2 known
var replay_command_buf: [128]u8 = undefined;
var replay_command_len: usize = 0;

/// The command a replay line ends in: `zig build test`, or what
/// `TARDIS_REPLAY_COMMAND` says (read once, in test builds). A build script
/// sets it on the run step of tests that another step runs, so that the
/// line a failure prints can be pasted as it is.
fn replayCommand() []const u8 {
    const default = "zig build test";
    if (!builtin.is_test) return default;
    while (true) switch (replay_command_state.load(.acquire)) {
        2 => return if (replay_command_len == 0) default else replay_command_buf[0..replay_command_len],
        1 => std.atomic.spinLoopHint(),
        else => if (replay_command_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const a = std.heap.page_allocator;
            if (std.testing.environ.getAlloc(a, "TARDIS_REPLAY_COMMAND")) |text| {
                defer a.free(text);
                // A command is one line of printable text that fits.
                var ok = text.len > 0 and text.len <= replay_command_buf.len;
                for (text) |c| ok = ok and c >= 0x20 and c < 0x7f;
                if (ok) {
                    @memcpy(replay_command_buf[0..text.len], text);
                    replay_command_len = text.len;
                }
            } else |_| {}
            replay_command_state.store(2, .release);
        },
    };
}

var trace_dir_state: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 being read, 2 known
var trace_dir_buf: [512]u8 = undefined;
var trace_dir_len: usize = 0;

/// `TARDIS_TRACE_DIR`, read once, in test builds; null when it is unset,
/// empty or too long.
fn traceDirFromEnv() ?[]const u8 {
    if (!builtin.is_test) return null;
    while (true) switch (trace_dir_state.load(.acquire)) {
        2 => return if (trace_dir_len == 0) null else trace_dir_buf[0..trace_dir_len],
        1 => std.atomic.spinLoopHint(),
        else => if (trace_dir_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const a = std.heap.page_allocator;
            if (std.testing.environ.getAlloc(a, "TARDIS_TRACE_DIR")) |text| {
                defer a.free(text);
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed.len <= trace_dir_buf.len) {
                    @memcpy(trace_dir_buf[0..trimmed.len], trimmed);
                    trace_dir_len = trimmed.len;
                }
            } else |_| {}
            trace_dir_state.store(2, .release);
        },
    };
}

var record_calls_state: std.atomic.Value(u8) = .init(0); // as `trace_dir_state`
var record_calls_buf: [512]u8 = undefined;
var record_calls_len: usize = 0;
/// The files this process's checks have written recordings to (hashes of
/// their paths), under a lock that also keeps two checks' writes apart.
var record_calls_lock: std.atomic.Value(bool) = .init(false);
var record_calls_files: [32]u64 = @splat(0);
var record_calls_files_len: usize = 0;

/// `TARDIS_RECORD_CALLS`, read once, in test builds; null when it is
/// unset, empty or too long.
fn recordCallsFromEnv() ?[]const u8 {
    if (!builtin.is_test) return null;
    while (true) switch (record_calls_state.load(.acquire)) {
        2 => return if (record_calls_len == 0) null else record_calls_buf[0..record_calls_len],
        1 => std.atomic.spinLoopHint(),
        else => if (record_calls_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            const a = std.heap.page_allocator;
            if (std.testing.environ.getAlloc(a, "TARDIS_RECORD_CALLS")) |text| {
                defer a.free(text);
                const trimmed = std.mem.trim(u8, text, " \t\r\n");
                if (trimmed.len <= record_calls_buf.len) {
                    @memcpy(record_calls_buf[0..trimmed.len], trimmed);
                    record_calls_len = trimmed.len;
                }
            } else |_| {}
            record_calls_state.store(2, .release);
        },
    };
}

/// Writes what `r` recorded of a check to `path` (`Options.record_calls`).
fn writeRecordedCalls(gpa: Allocator, s: *Sim, r: *const rules.Recorder, path: []const u8) void {
    // Nothing to say: no run was counted (a check that was skipped, or
    // whose first run failed).
    if (r.runs == 0) return;
    const io = s.config.trace_io orelse {
        std.debug.print("tardis: cannot write the recorded calls to {s}: no Io (Options.corpus_io)\n", .{path});
        return;
    };
    while (record_calls_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    defer record_calls_lock.store(false, .release);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const cwd = std.Io.Dir.cwd();
    // The first recording of the process to a file replaces it. (More
    // files than the list holds: the later ones are added to.)
    const id = std.hash.Wyhash.hash(0, path) | 1;
    const written = record_calls_files_len == record_calls_files.len or std.mem.indexOfScalar(u64, record_calls_files[0..record_calls_files_len], id) != null;
    if (written) {
        if (cwd.readFileAlloc(io, path, gpa, .limited(64 << 20))) |old| {
            defer gpa.free(old);
            out.writer.writeAll(old) catch return;
            out.writer.writeByte('\n') catch return;
        } else |err| if (err != error.FileNotFound) {
            std.debug.print("tardis: cannot add the recorded calls to {s} ({s})\n", .{ path, @errorName(err) });
            return;
        }
    } else {
        record_calls_files[record_calls_files_len] = id;
        record_calls_files_len += 1;
    }
    var who_buf: [256]u8 = undefined;
    r.print(&out.writer, callerName(s.config.trace_caller, &who_buf) orelse "a check") catch {
        std.debug.print("tardis: cannot write the recorded calls to {s} (out of memory)\n", .{path});
        return;
    };
    cwd.writeFile(io, .{ .sub_path = path, .data = out.written() }) catch |err| {
        std.debug.print("tardis: cannot write the recorded calls to {s} ({s})\n", .{ path, @errorName(err) });
    };
}

/// The number in the name of the last trace file this thread wrote for a
/// run as found.
threadlocal var trace_number_last: u32 = 0;

/// What the page of a failure says beside its events.
const FailedRun = struct {
    err: anyerror,
    /// Empty: the seed says it all, or `token_too_long`.
    token: []const u8 = "",
    token_too_long: bool = false,
    shrunk: ?page.Page.Shrunk = null,
    why: ?*const Explained = null,
};

/// Writes the trace ring, which holds the run that has just failed, to
/// `Options.trace_dir`, as a trace and as a page. `print`: the failure is
/// being reported. One that is not leaves files only when the options named
/// the directory.
fn writeFailureTrace(s: *Sim, persona: Persona, seed: u64, f: FailedRun, print: bool) void {
    const shrunk = f.shrunk != null;
    if (!print and !s.config.trace_always) return;
    const dir = s.config.trace_dir orelse return;
    const io = s.config.trace_io orelse return;
    var out: std.Io.Writer.Allocating = .init(s.gpa);
    defer out.deinit();
    s.writeChromeTrace(&out.writer) catch return;
    // The name of the function that called `check` when the program has
    // debug info (its last 64 bytes: the test's own name is at the end).
    var who_buf: [256]u8 = undefined;
    var safe: [64]u8 = undefined;
    const full = callerName(s.config.trace_caller, &who_buf) orelse "run";
    const who = full[full.len - @min(full.len, safe.len) ..];
    const n = who.len;
    for (who, safe[0..n]) |c, *o| o.* = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_';
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch |err| {
        if (print) std.debug.print("tardis: cannot create trace directory {s} ({s})\n", .{ dir, @errorName(err) });
        return;
    };
    // Seeds follow from the campaign seed and the iteration, which two
    // checks share: a name that is taken gets a number. The shrunk run
    // takes the number of the run it was shrunk from.
    var number: u32 = if (shrunk) trace_number_last else 0;
    var suffix_buf: [16]u8 = undefined;
    var suffix: []const u8 = "";
    const path = while (true) : (number += 1) {
        suffix = if (number == 0) "" else std.fmt.bufPrint(&suffix_buf, "-{d}", .{number}) catch unreachable;
        const p = std.fmt.allocPrint(s.gpa, "{s}{c}{s}-{s}-{x:0>16}{s}{s}.trace.json", .{ dir, std.fs.path.sep, safe[0..n], @tagName(persona), seed, suffix, if (shrunk) ".shrunk" else "" }) catch return;
        if (shrunk or number == 999) break p;
        cwd.access(io, p, .{}) catch break p;
        s.gpa.free(p);
    };
    defer s.gpa.free(path);
    if (!shrunk) trace_number_last = number;
    cwd.writeFile(io, .{ .sub_path = path, .data = out.written() }) catch |err| {
        if (print) std.debug.print("tardis: cannot write trace {s} ({s})\n", .{ path, @errorName(err) });
        return;
    };
    // One page for a failure: the shrunk run's takes the place of the
    // page of the run as it was found.
    out.clearRetainingCapacity();
    const p: page.Page = .{
        .name = full,
        .err = f.err,
        .persona = @tagName(persona),
        .seed = seed,
        .token = f.token,
        .token_too_long = f.token_too_long,
        .command = replayCommand(),
        .shrunk = f.shrunk,
        .events = &s.trace,
        .why = if (f.why) |w| .{ .what = &w.what, .failing = &w.failing, .passing = if (w.what.told_apart != null) &w.passing else null } else null,
    };
    if (writePage(&p, s.gpa, &out, io, dir, safe[0..n], suffix)) |page_path| {
        defer s.gpa.free(page_path);
        if (print) std.debug.print("tardis: the {s} run as a page: {s}\n", .{ if (shrunk) "shrunk" else "failing", page_path });
    } else |err| if (print) std.debug.print("tardis: cannot write the {s} run as a page ({s})\n", .{ if (shrunk) "shrunk" else "failing", @errorName(err) });
    if (print) std.debug.print("tardis: its trace (the last {d} events at most): {s}\n", .{ s.trace.ring.len, path });
}

/// The page's path, for the caller to free.
fn writePage(p: *const page.Page, gpa: std.mem.Allocator, out: *std.Io.Writer.Allocating, io: std.Io, dir: []const u8, who: []const u8, suffix: []const u8) ![]const u8 {
    try page.write(p, gpa, &out.writer);
    const path = try std.fmt.allocPrint(gpa, "{s}{c}{s}-{s}-{x:0>16}{s}.html", .{ dir, std.fs.path.sep, who, p.persona, p.seed, suffix });
    errdefer gpa.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
    return path;
}

var trap_env: std.atomic.Value(u8) = .init(0);

fn trapSyscallsFromEnv() bool {
    return syscalls.supported and flagFromEnv(&trap_env, "TARDIS_TRAP_SYSCALLS");
}

var full_speed_env: std.atomic.Value(u8) = .init(0);

fn fullSpeedFromEnv() bool {
    return hostspeed.supported and flagFromEnv(&full_speed_env, "TARDIS_FULL_SPEED");
}

/// `name` is `1`: read once, in test builds. `known`: 0 not read, 1 no, 2 yes.
fn flagFromEnv(known: *std.atomic.Value(u8), name: []const u8) bool {
    if (!builtin.is_test) return false;
    switch (known.load(.monotonic)) {
        1 => return false,
        2 => return true,
        else => {},
    }
    const a = std.heap.page_allocator;
    const on = if (std.testing.environ.getAlloc(a, name)) |text| blk: {
        defer a.free(text);
        break :blk std.mem.eql(u8, text, "1");
    } else |_| false;
    known.store(if (on) 2 else 1, .monotonic);
    return on;
}

threadlocal var task_locals_buf: [tasktls.ranges_max]tasktls.Range = undefined;

/// `task_locals`' places, found on this thread (the one that named them);
/// `Sim.create` keeps a copy.
fn taskLocalsHere(vars: []const []u8) []const tasktls.Range {
    return tasktls.ranges(vars, &task_locals_buf) catch @panic("tardis: Options.task_locals cannot be used on this target (task_locals_supported)");
}

fn simConfig(o: Options) Sim.Config {
    return .{
        .preempt_ppm = o.preempt_ppm,
        .schedule = o.schedule,
        .pct_depth = o.pct_depth,
        .pct_steps = o.pct_steps,
        .async_inline_ppm = o.async_inline_ppm,
        .latency_classes = o.latency_classes,
        .swarm = o.swarm,
        .trap_syscalls = o.mode == .syscalls or (o.trap_syscalls orelse trapSyscallsFromEnv()),
        .emulate_syscalls = o.mode == .syscalls,
        .processors = o.processors,
        .thread_preempt_ppm = o.thread_preempt_ppm,
        .thread_preempt_instructions = o.thread_preempt_instructions,
        .atomics = o.atomics,
        .prime = o.prime,
        .virtual_tsc = o.virtual_tsc,
        .poison_freed = o.poison_freed,
        .task_locals = if (o.task_locals_resolved) |r| r.ranges else if (o.task_locals.len == 0) &.{} else taskLocalsHere(o.task_locals),
        .task_locals_home = if (o.task_locals_resolved) |r| r.home else null,
        .faults = o.faults,
        .limits = o.limits,
        .epoch_offset_ns = o.epoch_offset_ns,
        .permissions = o.permissions,
        .nodes = o.nodes,
        .net = o.net,
        .report = o.report,
        .trace_dir = o.trace_dir orelse traceDirFromEnv(),
        .trace_always = o.trace_dir != null,
        .trace_io = o.corpus_io orelse (if (builtin.is_test) std.testing.io else null),
        .security = o.security orelse sec_default.default_security,
        .omit = o.omit,
    };
}

/// Run seed for iteration `i`, persona index `p`.
pub fn runSeed(campaign_seed: u64, iteration: u32, persona_index: usize) u64 {
    return decide.mix(campaign_seed +% @as(u64, iteration) *% decide.golden_gamma, persona_index);
}

/// What `check` itself returns, besides whatever error the body returned:
/// a run in which every task is blocked (`Deadlock`) or none makes progress
/// (`Livelock`, `Env.expectProgress`), something left behind (`ResourceLeak`),
/// a seed that did not repeat (`NonDeterministic`), a `sometimes` that never
/// held in the whole campaign, a failed `always`, and what the platform or
/// the mode cannot do.
pub const Error = error{
    Deadlock,
    Livelock,
    ResourceLeak,
    NonDeterministic,
    SometimesNeverTrue,
    AssertionFailed,
    FibersUnsupported,
    StraySyscall,
    SyscallModeUnsupported,
    /// `Options.task_locals` on a target that cannot tell a thread-local
    /// variable (`task_locals_supported`).
    TaskLocalsUnsupported,
    /// A block freed through `env.allocator` was changed after its free
    /// (`Options.poison_freed`).
    WriteAfterFree,
    /// An expectation registered with `env.calls().expect` was broken
    /// (revision 182).
    ExpectationFailed,
    /// A program was run in a way no answer of `Env.answerProgram` fits.
    UnexpectedCommand,
};

/// A simulated process: what a program registered with
/// `Env.registerProgram` is given. Its streams are pipes to the parent
/// where the parent asked for them (`StdIo.pipe`); for `StdIo.file`, a
/// duplicate of a pipe end (so a pipeline works and either side may close
/// its own) or the parent's own filesystem file, shared, not duplicated;
/// and otherwise a stream that reads as empty and discards writes.
pub const Process = struct {
    io: std.Io,
    /// The node's volatile heap, as `Env.allocator`.
    allocator: Allocator,
    /// The process's own copy of its arguments.
    argv: []const []const u8,
    /// Its working directory (revision 187): the one the spawn asked for
    /// (`SpawnOptions.cwd`), else the spawning program's own, else the
    /// filesystem's root. Paths are relative to it only where the program
    /// uses it: `Dir.cwd()` is the root in every simulated task.
    cwd: std.Io.Dir,
    /// Its environment, names and values (revision 187): the map the
    /// spawn gave (`SpawnOptions.environ_map`), else the spawning
    /// program's own, else empty. At most 256 variables and 32 KiB; a
    /// spawn with more fails with `error.SystemResources`.
    environ: []const [2][]const u8,
    stdin: std.Io.File,
    stdout: std.Io.File,
    stderr: std.Io.File,
    /// Set before returning to end another way than by an exit code: by a
    /// signal (`.{ .signal = .KILL }` on POSIX), stopped, or unknown. The
    /// parent's `wait` returns it and the returned code is not seen.
    term: ?std.process.Child.Term = null,
    /// What its parent handed it beside the streams
    /// (`SpawnOptions.inherit_files`, `inherit_dirs`): the parent's own
    /// open files, with one position for both, as on Linux. Its exit lets
    /// go of them. At most 16 together (`error.SystemResources`).
    inherited_files: []const std.Io.File = &.{},
    inherited_dirs: []const std.Io.Dir = &.{},
    /// `Env.answerProgram`'s: which answer it is.
    answer: ?*anyopaque = null,

    /// From now on `signal` is noted instead of ending the program:
    /// `waitSignal` or `takeSignal` give it. Revision 218. Experimental
    /// (docs/stability.md).
    pub fn catchSignal(p: *const Process, signal: Signal) void {
        _ = p;
        signal_mod.catches(Sim.active(), signal);
    }

    /// From now on `signal` does nothing to the program. Experimental
    /// (docs/stability.md).
    pub fn ignoreSignal(p: *const Process, signal: Signal) void {
        _ = p;
        signal_mod.ignores(Sim.active(), signal);
    }

    /// Waits for a signal the program catches. For a program that works
    /// while it waits, a task of its own does this and tells the others.
    /// Experimental (docs/stability.md).
    pub fn waitSignal(p: *const Process) std.Io.Cancelable!Signal {
        _ = p;
        return signal_mod.wait(Sim.active());
    }

    /// A signal the program caught and has not been given yet, or null.
    /// Experimental (docs/stability.md).
    pub fn takeSignal(p: *const Process) ?Signal {
        _ = p;
        return signal_mod.take(Sim.active());
    }

    /// The value of the environment variable `name`, compared as written.
    pub fn getEnv(p: *const Process, name: []const u8) ?[]const u8 {
        for (p.environ) |kv| {
            if (std.mem.eql(u8, kv[0], name)) return kv[1];
        }
        return null;
    }
};

/// The simulated world handed to a test body.
pub const Env = struct {
    sim: *Sim,
    io: std.Io,
    /// Root of the virtual filesystem. Valid across crashes.
    dir: std.Io.Dir,
    /// Volatile SUT heap: wiped on every crash and iteration; may inject OOM.
    allocator: Allocator,
    seed: u64,
    persona: Persona,
    iteration: u32,

    fn init(s: *Sim, iteration: u32) Env {
        return .{
            .sim = s,
            .io = s.io(),
            .dir = Sim.rootDir(),
            .allocator = s.nodes[0].heap.allocator(),
            .seed = s.seed,
            .persona = s.persona,
            .iteration = iteration,
        };
    }

    /// Generates a value of type `T` (structure-aware; see `fuzz.zig`).
    /// Slices are freed automatically at the end of the iteration.
    pub fn fuzz(env: *Env, comptime T: type) !T {
        env.sim.orderAll();
        var g = env.sim.generator();
        return g.value(T);
    }

    /// Simulates a crash and restart. Every task except the caller is dropped,
    /// open handles are invalidated, `env.allocator` is wiped, and the
    /// filesystem keeps only what `mode` lets survive.
    pub fn crashAndReboot(env: *Env, mode: CrashMode) !void {
        env.sim.orderAll();
        env.sim.crashAndReboot(mode);
    }

    /// Records a linearizability history through the simulator:
    /// `lin.History(M).initRecorded(gpa, env.linRecorder())`. Each of its
    /// events is then an event of the run (a trace note that may matter
    /// to every node), so `ExhaustiveOptions.reduce` and `merge` stay sound
    /// for the history's real-time order, and `lin.check` refuses a history
    /// that another run filled (plan4.md M1, revision 194). Give the
    /// history an allocator that outlives the run's crashes, such as the
    /// test's, not `env.allocator`. Experimental (docs/stability.md).
    pub fn linRecorder(env: *Env) lin.Recorder {
        return .{ .ctx = env.sim, .stamp = linStamp };
    }

    fn linStamp(ctx: *anyopaque, event: lin.Event, id: u64, content: u64) lin.Stamp {
        // Not this thread's simulator (destroyed, or another thread's):
        // nothing to record into, and the history is refused.
        if (Sim.activeOrNull() != @as(*Sim, @ptrCast(@alignCast(ctx)))) return .{ .run = 0, .seq = 0, .task = 0, .ns = 0 };
        const s: *Sim = @ptrCast(@alignCast(ctx));
        const st = s.recordHistory(@backingInt(event), id, content);
        return .{ .run = st.run, .seq = st.seq, .task = st.task, .ns = st.ns };
    }

    /// Rules on the operations the code under test makes, in both modes
    /// (`sim/rules.zig`; plan4.md R1, revision 177). Experimental
    /// (docs/stability.md).
    pub fn calls(env: *Env) Calls {
        env.sim.orderAll();
        return .{ .sim = env.sim };
    }

    /// The program the calling task belongs to runs as `user` from now on
    /// (its node's, or the one `spawnProcess` started; one it starts later
    /// runs as the same). Needs `Options.permissions`. Any program may
    /// become any user: this is the test's doing, not a `setuid`.
    /// Revision 212. Experimental (docs/stability.md).
    pub fn setUser(env: *Env, user: User) void {
        env.sim.orderAll();
        env.sim.setUser(user);
    }

    /// Whose the file at `path` (from the filesystem's root; a link is
    /// followed) is, and its permission bits. Needs `Options.permissions`;
    /// asked by the test, so nobody is refused. Revision 212. Experimental
    /// (docs/stability.md).
    pub fn fileAttrs(env: *Env, path: []const u8) !FileAttrs {
        env.sim.orderAll();
        return env.sim.fileAttrs(path);
    }

    /// Gives the file at `path` an owner and permission bits, as if it had
    /// always had them: at once durable, with every change of names so
    /// far. Needs `Options.permissions`. The way for a test on any host,
    /// Windows too (where `std.Io` has no permission bits), to set up a
    /// file its program may not read or write. Revision 212. Experimental
    /// (docs/stability.md).
    pub fn setFileAttrs(env: *Env, path: []const u8, attrs: FileAttrs) !void {
        env.sim.orderAll();
        try env.sim.setFileAttrs(path, attrs);
    }

    /// Makes the directory `sub_path` (from the filesystem's root; made
    /// with its parents if it is not there, and it must be empty) the root
    /// of another device, as a second filesystem mounted there. Revision
    /// 187. Experimental (docs/stability.md).
    ///
    /// A rename, a hard link or a clone between the device and the rest of
    /// the tree then fails with `error.CrossDevice` (`EXDEV`), which is
    /// what code that moves a file into place meets when its temporary
    /// directory and its destination are on different filesystems. The
    /// mount point itself is neither renamed nor deleted (`FileBusy`).
    /// `options` say what the device cannot do: no hard links
    /// (`error.PermissionDenied`, Linux's `EPERM` there), reflinks or
    /// not. Only the calling task's node is mounted on; a mount that is
    /// refused may leave the directories it made on the way.
    ///
    /// The devices share the run's one pool of space, its persona and its
    /// crash behaviour: the boundary is modelled, not a second filesystem.
    /// Mounting makes every name made so far durable (the mount point must
    /// survive a power loss), so call it before the code under test
    /// starts. At most three devices can be mounted in a run.
    pub fn mountDevice(env: *Env, sub_path: []const u8, options: DeviceOptions) !void {
        env.sim.orderAll();
        _ = try env.sim.mountDevice(sub_path, options);
    }

    /// The resource limits of the calling task's node, from now on
    /// (revision 189): how many 4 KiB pages its disk holds and how many
    /// files (`error.NoSpaceLeft`, `ENOSPC`), how many files and
    /// directories may be open at once on the node, by all its tasks and
    /// programs together (`error.ProcessFdQuotaExceeded`, `EMFILE`), and how many symbolic links one path may go through
    /// (`error.SymLinkLoop`, `ELOOP`). A field left null has no limit
    /// but the simulation's own (`Options.limits`), and each call replaces
    /// all four, so `.{}` lifts them. Experimental (docs/stability.md).
    ///
    /// These are limits of the system the code runs on, which the code
    /// must handle, where `Options.limits` are the simulation's: an
    /// operation one of these refuses is not reported as a limit of the
    /// simulation. The disk counts what the files hold now: the pages of
    /// every file that has a name or is open, a page two clones share
    /// once and a hole not at all. So writing over a file's own page
    /// takes no room, synced or not, a delete makes room at once, and a
    /// file deleted while open keeps its pages until it is closed. A
    /// truncation is never refused. A limit below what is in use (one
    /// lowered, or a power loss that brought a deleted file back)
    /// refuses the next new page, file or open and takes nothing away. The limits stay through a crash of the
    /// node (the disk is the same disk) and end with the run. The node's
    /// sockets and its ends of pipes are descriptors too, and count
    /// among `open_files` (revision 190): a listener, a bound socket,
    /// each end of a connection once it is connected or accepted (one
    /// that waits to be accepted is nobody's), both ends of a pipe to a
    /// child. `open_files` is the node's, over all its tasks and
    /// programs. A device mounted with a size of its own
    /// (`DeviceOptions.disk_pages`) is not part of `disk_pages`, and one
    /// with a number of files of its own (`DeviceOptions.files`) is not
    /// part of `files`. In system-call mode the program sees `ENOSPC`,
    /// `EMFILE` and `ELOOP`, and every descriptor counts from the call
    /// that makes it (revision 191): a socket from `socket` or `accept`
    /// (so `bind`, `listen` and `connect` are never refused for it), a
    /// pipe's two ends, a socket pair's, an event, a timer or an epoll
    /// descriptor, a Unix-domain socket. Every number is one, a
    /// duplicate's too (`dup`, revision 192), and a descriptor on its
    /// way in a message has none, as on Linux.
    ///
    /// ```zig
    /// env.setResourceLimits(.{ .disk_pages = 16, .open_files = 8 });
    /// ```
    pub fn setResourceLimits(env: *Env, limits: ResourceLimits) void {
        env.sim.orderAll();
        env.sim.setResourceLimits(limits);
    }

    /// A file the code under test finds as if it had been there before
    /// the run: made at `sub_path` (from the filesystem's root, with its
    /// directories) with `contents`, unless something is there already
    /// (a file, a directory or a link, whatever it holds), which is left
    /// as it is (plan4.md R1's `seedOnce`, revision 188). The file's
    /// time is the run's start; the directories it makes are dated now.
    /// A path with no name, a `.` or `..`, or a `/` at its end is
    /// `error.BadPathName`. Experimental (docs/stability.md).
    ///
    /// It is made outside the `Io`: no fault, rule (`env.calls()`),
    /// expectation or recording (`Options.record_calls`) sees it, and it
    /// is durable at once,
    /// as a file of the disk image would be: a power loss keeps it, torn
    /// writes and lost metadata included. Seeding commits every change of
    /// names made so far (the file's directory must survive a power loss
    /// too), as `mountDevice` does, so call it before the code under test
    /// starts, in the body or in `Options.setup`. The file is on the
    /// calling task's node. A seed that fails (`error.NoSpaceLeft`,
    /// `error.FileTooBig`, `error.NotDir` and the like) leaves no file,
    /// even after a power loss, but may leave the directories it made,
    /// and commits names as a seed that succeeds does. In system-call
    /// mode a path under `/proc`, `/sys` or `/dev` is a panic: the
    /// program's open of it is answered outside the simulated file
    /// system (`Calls.strayFile` answers it).
    ///
    /// ```zig
    /// try env.seedFile("etc/app.conf", "port=8080\n");
    /// ```
    pub fn seedFile(env: *Env, sub_path: []const u8, contents: []const u8) !void {
        env.sim.orderAll();
        _ = try env.sim.seedFile(sub_path, contents);
    }

    /// Another program, which is not in the test, has a lock on the file at
    /// `sub_path` for `ns` from now (revision 233): `tryLock`, `flock` with
    /// `LOCK_NB` and the like are refused, `lock` waits until it lets go,
    /// and on `windows_ntfs`, whose locks are mandatory, reads and writes
    /// fail while the lock is exclusive. The file is made if it is not
    /// there, as `seedFile` makes one, which also makes the names durable
    /// that wait for a sync: where that matters, make it before. `std.math.maxInt(u64)`: for the rest
    /// of the run. A power loss of the node ends it; a crash of the process
    /// under test alone does not. With system calls it counts for `flock`
    /// and for `fcntl` both. It is the file that is locked, whatever it is
    /// called by then. `error.LockedInTest`: a task of the test has a lock
    /// that this one would have to wait for. At most 8 on a node at a
    /// time. Experimental (docs/stability.md).
    ///
    /// ```zig
    /// try env.lockedByAnother("app.lock", .exclusive, 2 * std.time.ns_per_s);
    /// ```
    pub fn lockedByAnother(env: *Env, sub_path: []const u8, lock: enum { shared, exclusive }, ns: u64) !void {
        env.sim.orderAll();
        try env.sim.lockedByAnother(sub_path, lock == .exclusive, ns);
    }

    /// The next `successes` operations of kind `op` succeed; the one after
    /// fails with `err` (converted into that operation's error set).
    pub fn injectIoErrorAfter(env: *Env, op: OpKind, successes: u32, err: anyerror) void {
        env.sim.orderAll();
        env.sim.plan.addTargeted(.{ .op = op, .remaining_successes = successes, .err = err });
    }

    /// Sleeps the caller for `delta_ns` of virtual time (other tasks run).
    pub fn advanceTimeNs(env: *Env, delta_ns: u64) !void {
        env.sim.orderAll();
        env.sim.advanceTime(delta_ns);
    }

    /// Virtual time since the run began, in nanoseconds. It moves only when
    /// every task waits (a sleep, a timeout), never with the host's clock.
    pub fn nowNs(env: *const Env) u64 {
        return env.sim.now_ns;
    }

    /// When `crashAt` crashes its node.
    pub const CrashAt = struct {
        /// The node crashes as the file operation after this many begins:
        /// 0 is the next one. An operation is one call to the `Io`, so a
        /// write that comes back short and is written again is two. Null: drawn from 0 to `within - 1`, from
        /// the seed, so shrinking moves the crash towards the first one.
        after_file_ops: ?u32 = null,
        within: u32 = 100,
        /// Null: drawn, a power loss or a process crash.
        mode: ?CrashMode = null,
        node: NodeId = 0,
        /// Only this process dies (`spawnProcess`), not its node: only its
        /// own file operations are counted, and at the crash it dies as
        /// `killProcess` kills it, the task making the operation with
        /// it. `mode` and `node` are not used (its node is the
        /// process's), and `crashCount` does not count it. A process
        /// already gone, or ended by a crash of its node, never makes
        /// another operation: the crash stays armed (`crashArmed`) and
        /// never comes. Experimental, as processes are.
        process: ?ProcessId = null,
    };

    /// Arms a crash of `at.node` at a file operation (open, read, write,
    /// sync, or a metadata change, through `env.io`, or a file system call
    /// in system-call mode) of a task of that node other than the body and
    /// chaos's nemesis (a `spawnOn` task counts: it is how work gets onto
    /// another node): the crash comes as that operation begins, in the task
    /// making it, which never returns from it. Every task of the node is
    /// dropped as in `crashNode`, daemons too, the body excepted, and the
    /// node reboots; `crashCount` counts it. Run the workload on a task,
    /// and wait for it with a `std.Io.Group`, whose `await` returns once
    /// its tasks are dropped. Not with an `io.async` future: one the crash
    /// dropped is never filled in, so a body already in its `await` waits
    /// for ever (`error.Deadlock`), and one that awaits it afterwards
    /// panics in a safe build. If too few operations come, nothing crashes
    /// (`crashArmed` says so); the armed crash stays armed across a
    /// `crashAndReboot`, and a second call replaces it. A crash of the
    /// body's node keeps its heap (`env.allocator`): the body's memory is
    /// in it, among the dropped tasks', which stay allocated and are not
    /// leak-checked for the rest of the run.
    pub fn crashAt(env: *Env, at: CrashAt) void {
        env.sim.orderAll();
        if (at.process) |p| {
            if (p.number == 0) @panic("tardis: crashAt of a node's own process (0): crash the node instead");
            env.sim.armCrash(p.node, p.number, at.after_file_ops, at.within, null);
        } else env.sim.armCrash(at.node, 0, at.after_file_ops, at.within, at.mode);
    }

    /// Whether a crash armed by `crashAt` has yet to come.
    pub fn crashArmed(env: *const Env) bool {
        env.sim.orderAll();
        return env.sim.crashArmed() and !env.sim.chaosArmed();
    }

    /// Gives a `std.Io.Threaded` the code keeps for the whole process a
    /// random generator drawn from this run's seed. Such an `Io` (one
    /// blocking `Io` for a library's files, say) is outside the
    /// simulation, and its generator, seeded from the system once, goes on
    /// from one run to the next: a run and its repeat draw different bytes
    /// from it (temporary names, ids), and `check` fails with
    /// `error.NonDeterministic`, or a replay does not come back. Call it at
    /// the start of the body.
    ///
    /// It reseeds the generator `threaded.io().random` uses on a thread
    /// that is not a pool thread of any `std.Io.Threaded`, which the
    /// thread running a check usually is not (it is when the check itself
    /// was started from such an `Io`'s `async` or `concurrent`: then it
    /// does nothing). The threads of `threaded`'s own pool keep theirs,
    /// and `randomSecure` still asks the system. With `Options.workers`
    /// above 1 the workers share the one generator, and their runs take
    /// from it in an order no seed decides: it makes runs repeat only on
    /// one worker. docs/guide.md §12.
    pub fn reseedThreaded(env: *Env, threaded: *std.Io.Threaded) void {
        env.sim.orderAll();
        var seed: [std.Io.Threaded.Csprng.seed_len]u8 = undefined;
        env.io.random(&seed);
        // Its own lock, as its `random` takes it to read the generator.
        std.Io.Threaded.mutexLockUncancelable(&threaded.mutex);
        defer std.Io.Threaded.mutexUnlock(&threaded.mutex);
        threaded.csprng.rng = .init(seed);
    }

    /// Crashes so far in this run (`crashAndReboot`, `crashAt` and injected ones).
    pub fn crashCount(env: *const Env) u32 {
        env.sim.orderAll();
        return env.sim.crash_count;
    }

    /// Fails if any handle (other than `env.dir`), task (other than the
    /// caller), or `env.allocator` allocation is still live.
    pub fn expectNoLeaks(env: *Env) !void {
        env.sim.orderAll();
        return expectNoLeaksExcluding(env.sim, 0);
    }

    /// Records that `cond` held at least once across the campaign is required.
    pub fn sometimes(env: *Env, comptime name: []const u8, cond: bool) void {
        env.sim.catalog.sometimes(name, cond);
        if (cond) env.sim.coverNamed(explore.labelHash(name));
    }

    // --- chaos, liveness, cost ledger (M4) ----------------------------------

    /// Starts a nemesis: a background task that, every
    /// `[interval_min_ns, interval_max_ns]` of virtual time, partitions or
    /// isolates nodes, crashes nodes other than 0 (calling `restart`), steps
    /// clocks, or heals everything. Its choices are ordinary decisions, so
    /// failures under chaos replay and shrink. Stop it with `heal`.
    pub fn startChaos(env: *Env, nemesis: Nemesis) !void {
        env.sim.orderAll();
        const s = env.sim;
        s.chaos_active = true;
        s.chaos_generation +%= 1;
        try env.spawnChaos(nemesisLoop, .{ env, nemesis, s.chaos_generation });
    }

    /// A task of node 0 that a crash of node 0 spares.
    fn spawnChaos(env: *Env, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !void {
        env.sim.tasks[try env.spawnTaskOn(0, function, args)].chaos = true;
    }

    /// Ends chaos: stops the nemesis, heals every link, and turns off every
    /// probabilistic fault class, so the system can be checked for recovery
    /// with `eventually`.
    pub fn heal(env: *Env) void {
        env.sim.orderAll();
        const s = env.sim;
        s.chaos_active = false;
        env.healAll();
        env.healNodes();
        s.disarmChaos();
        s.plan.enabled = @splat(false);
        s.traceOnly(.note, 0, 0, 0, "heal");
    }

    /// Returns once chaos has healed: immediately if no chaos is active, at
    /// the drawn heal time under `Options.chaos`, or (after a manual
    /// `startChaos`) when the test calls `heal` from another task.
    pub fn awaitHeal(env: *Env) !void {
        env.sim.orderAll();
        const s = env.sim;
        while (s.chaos_active) {
            // `crashAndReboot` took the task that heals with the rest.
            if (s.heal_at_ns != 0 and s.now_ns > s.heal_at_ns) return env.heal();
            const wait = if (s.heal_at_ns > s.now_ns) s.heal_at_ns - s.now_ns else std.time.ns_per_ms;
            try env.io.sleep(.fromNanoseconds(wait), .awake);
        }
    }

    /// Polls `predicate(ctx)` every 10 ms of virtual time until it returns
    /// true. If it has not within `timeout_ns`, fails like `always(name, false)`.
    /// The predicate may do I/O; an error counts as "not yet".
    pub fn eventually(env: *Env, comptime name: []const u8, timeout_ns: u64, ctx: anytype, comptime predicate: fn (@TypeOf(ctx)) anyerror!bool) !void {
        const deadline = env.nowNs() + timeout_ns;
        while (true) {
            if (predicate(ctx) catch false) {
                env.sim.catalog.sometimes(name, true);
                return;
            }
            if (env.nowNs() >= deadline) return env.always(name, false);
            try env.io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// Liveness: from now on the run must report progress on `name`
    /// (`progress`) at least once within each of `bound`'s limits, or it
    /// fails with `error.Livelock`, like a deadlock: found at the point it
    /// happens, replayable and shrunk. This is what finds a system that
    /// stays busy without getting anywhere: tasks that retry for ever,
    /// yield to each other for ever, or wait on timeouts that only restart
    /// the same wait. Such a run otherwise never ends.
    ///
    /// Choose bounds far above what progress takes on a fair schedule: the
    /// scheduler picks among the runnable tasks at random, so it starves
    /// none of them for long, and a task that could run but was not chosen
    /// for the whole bound is not the finding you want. After `heal` (no
    /// faults, every link up) a bound that runs out means the system itself
    /// stopped: nothing outside it is in its way any more.
    ///
    /// Up to eight watches per run, each with its own name. Calling this
    /// again for an armed name sets new bounds and counts as progress.
    /// Under `check`; `sim`'s loop form does not watch. A watch armed in
    /// `Options.setup` is in force in every iteration (and turns the
    /// warm-start snapshot off). In system-call mode a run ended here may
    /// leave a C library's lock held, like one ended by a deadlock
    /// (`droppedInCallSeed`).
    pub fn expectProgress(env: *Env, comptime name: []const u8, bound: ProgressBound) void {
        env.sim.orderAll();
        if (bound.within_ns == 0 and bound.within_steps == 0) @panic("tardis: expectProgress needs a bound (within_ns or within_steps)");
        env.sim.watchArm(explore.labelHash(name), name, bound.within_ns, bound.within_steps);
    }

    /// Progress was made on `name`: its watch starts counting again. Call
    /// it where the system does what it is for (a request answered, an
    /// entry committed), not where it merely runs. Without a watch armed
    /// for `name` this does nothing, so the code under test can call it
    /// unconditionally.
    pub fn progress(env: *Env, comptime name: []const u8) void {
        env.sim.orderAll();
        _ = env.sim.watchFeed(explore.labelHash(name));
    }

    /// Ends the watch on `name` (the work it watched is done).
    pub fn progressDone(env: *Env, comptime name: []const u8) void {
        env.sim.orderAll();
        env.sim.watchDisarm(explore.labelHash(name));
    }

    /// A leads-to property, one instance per `key`: something that happened
    /// now for `key` (a request sent, a lock asked for, an entry proposed)
    /// must be followed by `fulfil(name, key)` (its answer, the grant, the
    /// commit) within `bound`, or the run fails with `error.Livelock` and
    /// the report names the key. `expectProgress` asks that something
    /// happen now and then; a promise asks that this particular thing
    /// happen. Promising a key again starts its bound again. A run may hold
    /// as many promises as memory allows. A promise still outstanding when
    /// the run ends is not a failure: its bound had not run out (ask
    /// `promisesOutstanding` to require none). A crash that drops the task
    /// that would have fulfilled one breaks it, as it should. Checked under
    /// `check`, as `expectProgress`; `sim`'s loop form keeps promises but
    /// never checks them.
    pub fn promise(env: *Env, comptime name: []const u8, key: u64, bound: ProgressBound) void {
        env.sim.orderAll();
        if (bound.within_ns == 0 and bound.within_steps == 0) @panic("tardis: promise needs a bound (within_ns or within_steps)");
        env.sim.promiseArm(explore.labelHash(name), name, key, bound.within_ns, bound.within_steps);
    }

    /// Fulfils the promise `key` of `name`. Without one outstanding (never
    /// made, fulfilled already, or made in another run) it does nothing, so
    /// the code under test can call it unconditionally: an answer sent
    /// twice is not a failure here.
    pub fn fulfil(env: *Env, comptime name: []const u8, key: u64) void {
        env.sim.orderAll();
        _ = env.sim.promiseFulfil(explore.labelHash(name), key);
    }

    /// Promises of `name` made and not yet fulfilled.
    pub fn promisesOutstanding(env: *const Env, comptime name: []const u8) u32 {
        env.sim.orderAll();
        return env.sim.promisesOutstanding(explore.labelHash(name));
    }

    /// The `std.Io` operations this run has called that the simulator does
    /// not model (the first four distinct names, as `std.Io.VTable` spells
    /// them). Such a call gets the answer `std.Io.failing` gives it (an
    /// error; setting timestamps does nothing and succeeds) and never
    /// reaches the real system; a failure report lists them.
    pub fn refusedCalls(env: *const Env) []const []const u8 {
        env.sim.orderAll();
        return env.sim.refusedCalls();
    }

    /// Cost counters for this run so far.
    pub fn stats(env: *const Env) Sim.Stats {
        env.sim.orderAll();
        return env.sim.stats;
    }

    /// Bytes written to media so far (whole pages flushed by fsync, rename
    /// flushes and crashes), on every node. Compare with
    /// `stats().disk_write_bytes` for write amplification.
    pub fn flushedBytes(env: *const Env) u64 {
        env.sim.orderAll();
        var pages: u64 = 0;
        for (env.sim.nodes) |*n| pages += n.vfs.flushed_pages;
        return pages * vfs.page_bytes;
    }

    /// A coverage point for guided exploration (`Options.explore = .guided`):
    /// each distinct `(name, value)` reached counts as new behaviour, so a
    /// run reaching it is kept and mutated further. Under `.branching` it is
    /// a place that later runs go on from. Use small, meaningful
    /// values (a protocol state, a depth, a phase), not raw data. No effect
    /// under random exploration.
    pub fn cover(env: *Env, comptime name: []const u8, value: u64) void {
        env.sim.coverNamed(decide.mix(explore.labelHash(name), value));
    }

    /// Fails the iteration with `error.AssertionFailed` if `cond` is false.
    pub fn always(env: *Env, comptime name: []const u8, cond: bool) !void {
        if (env.sim.catalog.always(name, cond)) return;
        env.sim.traceOnly(.assertion, 0, 0, 0, name);
        if (env.sim.config.report) std.debug.print("tardis: always(\"{s}\") failed\n", .{name});
        return error.AssertionFailed;
    }

    // --- nodes and network (M2) ---------------------------------------------

    /// Node `node`'s volatile heap (node 0's is `env.allocator`). Give each
    /// daemon its own node's allocator: it is wiped when that node crashes,
    /// and leak-checked when no daemon is left on the node.
    pub fn nodeAllocator(env: *Env, node: NodeId) Allocator {
        return env.sim.nodes[node].heap.allocator();
    }

    /// Bytes now allocated on `node`'s heap.
    pub fn heapLiveBytes(env: *const Env, node: NodeId) u64 {
        env.sim.orderAll();
        return env.sim.nodes[node].heap.live_bytes;
    }

    /// A heap peak watcher: `heapWatch` starts one on a node, `peak` is
    /// the most bytes that node's heap has held since (what a burst cost,
    /// even if it was freed again, and even across a crash of the node),
    /// and `stop` ends it. Watchers are independent of one another; every
    /// allocation on the node counts, whoever made it. All end with the run.
    pub const HeapWatch = struct {
        node: NodeId,
        slot: u3,
        start: u64,

        /// The most bytes the node's heap has held since the watch began.
        pub fn peak(w: HeapWatch, env: *const Env) u64 {
            env.sim.orderAll();
            return env.sim.nodes[w.node].heap.watchPeak(w.slot);
        }

        /// The peak's growth over what the heap held at the start.
        pub fn growth(w: HeapWatch, env: *const Env) u64 {
            return w.peak(env) -| w.start;
        }

        /// Ends the watch, freeing its slot.
        pub fn stop(w: HeapWatch, env: *Env) void {
            env.sim.orderAll();
            env.sim.nodes[w.node].heap.watchStop(w.slot);
        }
    };

    /// Starts a `HeapWatch` on `node`; `error.TooManyHeapWatches` past
    /// eight at once on one node.
    pub fn heapWatch(env: *Env, node: NodeId) error{TooManyHeapWatches}!HeapWatch {
        env.sim.orderAll();
        const h = &env.sim.nodes[node].heap;
        const slot = h.watchStart() orelse return error.TooManyHeapWatches;
        return .{ .node = node, .slot = slot, .start = h.live_bytes };
    }

    /// `Options.nodes`.
    pub fn nodeCount(env: *const Env) u8 {
        return @intCast(env.sim.nodes.len);
    }

    /// The address of `node` (`10.0.0.(node+1)`) at `port`.
    pub fn address(env: *const Env, node: NodeId, port: u16) std.Io.net.IpAddress {
        assert(node < env.sim.nodes.len);
        return .{ .ip4 = .{ .bytes = net.Net.nodeAddress(node), .port = port } };
    }

    /// Its IPv6 address (`fd00::(node+1)`, with `NetOptions.ipv6`).
    /// Experimental (docs/stability.md).
    pub fn address6(env: *const Env, node: NodeId, port: u16) std.Io.net.IpAddress {
        assert(node < env.sim.nodes.len);
        return .{ .ip6 = .{ .bytes = net.Net.nodeAddress6(node), .port = port } };
    }

    /// Runs `function(args...)` as a daemon task on `node`: its `std.Io`
    /// calls use that node's filesystem, address and clock. Daemons are not
    /// awaited; they end when they return, when their node crashes, or at
    /// the end of the iteration. A daemon that returns an error (other than
    /// `error.Canceled`) fails the iteration under `check`.
    pub fn spawnOn(env: *Env, node: NodeId, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !void {
        env.sim.orderAll();
        _ = try env.spawnTaskOn(node, function, args);
    }

    fn spawnTaskOn(env: *Env, node: NodeId, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !Sim.TaskId {
        const Args = @TypeOf(args);
        const Wrapper = struct {
            fn start(context: *const anyopaque) void {
                const a: *const Args = @ptrCast(@alignCast(context));
                const R = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
                switch (@typeInfo(R)) {
                    .error_union => @call(.auto, function, a.*) catch |err| {
                        if (@as(anyerror, err) != error.Canceled) Sim.active().daemonFailed(err);
                    },
                    else => _ = @call(.auto, function, a.*),
                }
            }
        };
        return env.sim.spawnDaemon(node, Wrapper.start, std.mem.asBytes(&args), .of(Args));
    }

    /// Starts `function(args...)` as a new process on `node`, as
    /// `spawnOn` starts a task, and returns its id. In system-call mode the
    /// process has its own descriptor numbers (from 3; 0, 1 and 2 are the
    /// test's, as a new process's are), its own `getpid` (`ProcessId.pid`),
    /// and owns its POSIX record locks, which conflict with every other
    /// process's as on Linux; every thread and task it starts is its own.
    /// It shares the node's file system and page cache, and its network
    /// address, with the node's other processes, and `env.allocator` with
    /// the whole test. Its tasks are daemons, as `spawnOn`'s. A node crash ends
    /// it with the rest of the node; `killProcess` ends it alone. When its last
    /// task returns, it exits: what it left open is closed, its locks with
    /// it, and files, directories, sockets and pipe ends opened through
    /// `env.io` too, in any mode, wherever their handles were kept. A task
    /// it starts with `spawnOn` on another node belongs to that node's own
    /// process, and a program it runs is one of its own. Up to 15 per node in a
    /// run (`error.TooManyProcesses`); ids are not reused.
    /// Experimental (docs/stability.md).
    pub fn spawnProcess(env: *Env, node: NodeId, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !ProcessId {
        env.sim.orderAll();
        const Args = @TypeOf(args);
        const Wrapper = struct {
            fn start(context: *const anyopaque) void {
                const a: *const Args = @ptrCast(@alignCast(context));
                const R = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
                switch (@typeInfo(R)) {
                    .error_union => @call(.auto, function, a.*) catch |err| {
                        if (@as(anyerror, err) != error.Canceled) Sim.active().daemonFailed(err);
                    },
                    else => _ = @call(.auto, function, a.*),
                }
            }
        };
        const number = try env.sim.spawnProcess(node, Wrapper.start, std.mem.asBytes(&args), .of(Args));
        return .{ .node = node, .number = number };
    }

    /// Kills `process` as `SIGKILL` would, from a task of another one
    /// (the body, say): its tasks and threads stop wherever they are,
    /// inside a system call too, and never run again. Then its exit runs,
    /// as a task of its own process: its descriptors are closed one after
    /// another as its own `close` calls would close them, so its POSIX
    /// locks go, the locks of open files it held the last descriptor of go
    /// with them, a priority-inheriting futex a thread of it (one started
    /// with `clone`) held goes to its first waiter, and its peers see its
    /// sockets and pipes close. Until the
    /// exit has run the process is alive (`processAlive`), as a Linux
    /// process is until its exit is done: give it a scheduling point (a
    /// sleep) before counting on its locks being gone. What it wrote is in
    /// the page cache, as it was: nothing is lost, nothing is synced, the
    /// node does not reboot, and the node's other processes run on. What
    /// it had open through `env.io` closes the same way, in any mode.
    /// Programs it spawned run on, with the ends of the pipes it held
    /// closed, and nobody has to wait for them. Memory it allocated stays
    /// allocated, and cannot be told from the rest: a heap it allocated
    /// from (`env.allocator`, say) is not leak-checked for the rest of the
    /// run. A process
    /// already gone is left alone.
    /// Experimental (docs/stability.md).
    pub fn killProcess(env: *Env, process: ProcessId) void {
        env.sim.orderAll();
        env.sim.killProcess(process.node, process.number);
    }

    /// Sends `signal` to `process`, as `kill(2)` does (revision 218). Unless
    /// the process catches it (`catchSignal`, `Process.catchSignal`) or
    /// ignores it, most end it, as `killProcess` does and with the same
    /// left behind; `.STOP` and `.TSTP` stop it where it is until a
    /// `.CONT`: its clock runs on, its connections stay, it answers
    /// nothing, as a program that is paged out or being debugged. Sent to
    /// a node's own process (number 0), one that nothing there catches is
    /// a crash of that node's programs (`crashNode` with
    /// `.process_crash`); to the body's own it is a panic. False if there
    /// is no such process any more. Experimental (docs/stability.md).
    pub fn signalProcess(env: *Env, process: ProcessId, signal: Signal) bool {
        env.sim.orderAll();
        return signal_mod.send(env.sim, process.node, process.number, signal);
    }

    /// The process a `std.process.spawn` started, to signal or to kill it;
    /// null once it was waited for, or its node crashed. Experimental
    /// (docs/stability.md).
    pub fn processOf(env: *Env, child: *const std.process.Child) ?ProcessId {
        env.sim.orderAll();
        const p = env.sim.processOf(child) orelse return null;
        return .{ .node = p.node, .number = p.proc };
    }

    /// As `Process.catchSignal`, for the process of the calling task: one
    /// `spawnProcess` started, or a node's own, which all that `spawnOn`
    /// runs there share. Experimental (docs/stability.md).
    pub fn catchSignal(env: *Env, signal: Signal) void {
        env.sim.orderAll();
        signal_mod.catches(env.sim, signal);
    }

    /// As `Process.ignoreSignal`, for the process of the calling task.
    /// Experimental (docs/stability.md).
    pub fn ignoreSignal(env: *Env, signal: Signal) void {
        env.sim.orderAll();
        signal_mod.ignores(env.sim, signal);
    }

    /// As `Process.waitSignal`, for the process of the calling task.
    /// Experimental (docs/stability.md).
    pub fn waitSignal(env: *Env) std.Io.Cancelable!Signal {
        env.sim.orderAll();
        return signal_mod.wait(env.sim);
    }

    /// As `Process.takeSignal`, for the process of the calling task.
    /// Experimental (docs/stability.md).
    pub fn takeSignal(env: *Env) ?Signal {
        env.sim.orderAll();
        return signal_mod.take(env.sim);
    }

    /// Whether `process` is alive: a task or thread of it still running, or
    /// its exit still to close what it had open.
    pub fn processAlive(env: *const Env, process: ProcessId) bool {
        env.sim.orderAll();
        return env.sim.processAlive(process.node, process.number);
    }

    /// Registers a program for this run (plan3.md D4): a
    /// `std.process.spawn` (or `std.process.run`) whose `argv[0]` is
    /// `name`, or a path ending in `/name`, runs `function` as a process
    /// on the caller's node instead of failing. `function` takes a
    /// `*Process` and returns its exit code (`u8`) or an error, which exits
    /// with 1 and is noted in the trace. Only `argv[0]` is matched
    /// (`SpawnOptions.exe` is not looked at). Pipes block as real ones do
    /// (64 KiB), so a parent that waits before it drains a pipe, or that
    /// never closes the child's standard input, deadlocks here as it would
    /// on a real system. The program is given its working directory and
    /// its environment (`Process.cwd`, `Process.environ`; revision 187).
    /// A name nobody registered fails to spawn with `error.FileNotFound`,
    /// unless a program is registered as `tardis.any_program` ("*"), which
    /// then runs every such command and tells them apart by its `argv`.
    /// `env.calls().fail(.spawn, .{ .path = "git" }, error.AccessDenied,
    /// .{})` makes a spawn fail, and `.expect(.spawn, ...)` counts those
    /// that succeed. Registrations end with the run; registering in
    /// `Options.setup` turns warm starts off.
    pub fn registerProgram(env: *Env, name: []const u8, comptime function: fn (*Process) anyerror!u8) !void {
        env.sim.orderAll();
        try env.sim.registerProgram(.{ .name = name, .start = programStart(function) });
    }

    /// Answers the commands of a program without a function for it
    /// (revision 232): a spawn of `name` (as in `registerProgram`) gets the
    /// first of `answers` whose arguments fit and which is not used up. One
    /// that no answer fits fails the run with `error.UnexpectedCommand`,
    /// and the report names it. What was spawned is in the result's
    /// `commands`; it lives as long as the run. Experimental
    /// (docs/stability.md).
    ///
    /// ```zig
    /// const git = try env.answerProgram("git", &.{
    ///     .{ .args = &.{ "rev-parse", "HEAD" }, .stdout = "1f2e3d\n" },
    ///     .{ .args = &.{ "push", "**" }, .stderr = "rejected\n", .exit_code = 1, .times = 1 },
    ///     .{ .args = &.{ "push", "**" } },
    /// });
    /// ```
    pub fn answerProgram(env: *Env, name: []const u8, answers: []const Answer) !*const Answered {
        env.sim.orderAll();
        const answered: *Answered = try .init(env.sim, name, answers);
        const S = struct {
            fn run(p: *Process) anyerror!u8 {
                return answers_mod.run(p, @ptrCast(@alignCast(p.answer.?)));
            }
        };
        try env.sim.registerProgram(.{ .name = name, .start = programStart(S.run), .answering = .{ .ctx = answered, .pick = Answered.pick, .back = Answered.back } });
        return answered;
    }

    fn programStart(comptime function: fn (*Process) anyerror!u8) *const fn (*const anyopaque, *anyopaque) void {
        const Wrapper = struct {
            fn start(context: *const anyopaque, result: *anyopaque) void {
                const slot: *const u8 = @ptrCast(context);
                const s = Sim.active();
                const view = s.procView(slot.*);
                var p: Process = .{
                    .io = s.io(),
                    .allocator = s.nodes[s.currentNode()].heap.allocator(),
                    .argv = view.argv,
                    .cwd = view.cwd,
                    .environ = view.environ,
                    .stdin = view.stdin,
                    .stdout = view.stdout,
                    .stderr = view.stderr,
                    .answer = view.answer,
                };
                var files: [Sim.proc_given_max]std.Io.File = undefined;
                var dirs: [Sim.proc_given_max]std.Io.Dir = undefined;
                for (view.given[0..view.given_files], files[0..view.given_files]) |v, *f| f.* = Sim.fileOf(v);
                const dir_count = view.given.len - view.given_files;
                for (view.given[view.given_files..], dirs[0..dir_count]) |v, *d| d.* = .{ .handle = Sim.fileOf(v).handle };
                p.inherited_files = files[0..view.given_files];
                p.inherited_dirs = dirs[0..dir_count];
                var failed: ?anyerror = null;
                const code: u8 = function(&p) catch |err| blk: {
                    failed = err;
                    break :blk 1;
                };
                s.procExited(slot.*, code, failed, p.term);
                @as(*u8, @ptrCast(result)).* = code;
            }
        };
        return Wrapper.start;
    }

    /// Crashes and reboots one node (see `Sim.crashNode`). Other nodes keep
    /// running; their connections to `node` reset or time out.
    pub fn crashNode(env: *Env, node: NodeId, mode: CrashMode) void {
        env.sim.orderAll();
        env.sim.crashNode(node, mode);
    }

    /// Times `node` has crashed in this run.
    pub fn nodeCrashCount(env: *const Env, node: NodeId) u32 {
        env.sim.orderAll();
        return env.sim.nodes[node].crash_count;
    }

    /// Cuts the directed link `from -> to` (an asymmetric partition).
    pub fn cutLink(env: *Env, from: NodeId, to: NodeId) void {
        env.sim.orderAll();
        env.sim.setLink(from, to, false);
    }

    /// Restores the directed link `from -> to`.
    pub fn healLink(env: *Env, from: NodeId, to: NodeId) void {
        env.sim.orderAll();
        env.sim.setLink(from, to, true);
    }

    /// IPv6 packets between `a` and `b` are lost, both ways, while IPv4's
    /// flow: a route or a firewall nobody looked after. Until `healIp6` or
    /// `healAll`. Experimental (docs/stability.md).
    pub fn cutIp6(env: *Env, a: NodeId, b: NodeId) void {
        env.sim.orderAll();
        env.sim.setLink6(a, b, false);
        env.sim.setLink6(b, a, false);
    }

    /// Ends `cutIp6`.
    pub fn healIp6(env: *Env, a: NodeId, b: NodeId) void {
        env.sim.orderAll();
        env.sim.setLink6(a, b, true);
        env.sim.setLink6(b, a, true);
    }

    /// Cuts both directions between `a` and `b`.
    pub fn partition(env: *Env, a: NodeId, b: NodeId) void {
        env.sim.orderAll();
        env.sim.setLink(a, b, false);
        env.sim.setLink(b, a, false);
    }

    /// Cuts `node` off from every other node, both directions.
    pub fn isolate(env: *Env, node: NodeId) void {
        env.sim.orderAll();
        for (0..env.sim.nodes.len) |i| {
            const other: NodeId = @intCast(i);
            if (other == node) continue;
            env.partition(node, other);
        }
    }

    /// From now on each read, write and sync of a file on `node` takes
    /// `extra_ns` on top of its latency; 0 ends it. The disk is slow, not
    /// wrong: nothing fails. Experimental (docs/stability.md).
    pub fn slowDisk(env: *Env, node: NodeId, extra_ns: u64) void {
        env.sim.orderAll();
        env.sim.slowDisk(node, extra_ns);
    }

    /// `full`: from now on `node`'s disks have no page to give. A write
    /// that needs one comes back short or fails with `NoSpaceLeft`; one
    /// over pages the file has goes through, and so does a delete, which
    /// makes no room while this holds. False: they have room again.
    /// (`setResourceLimits` gives a disk of a size.) Experimental
    /// (docs/stability.md).
    pub fn fillDisk(env: *Env, node: NodeId, full: bool) void {
        env.sim.orderAll();
        env.sim.fillDisk(node, full);
    }

    /// Ends what `slowDisk` and `fillDisk` did, on every node.
    /// Experimental (docs/stability.md).
    pub fn healDisks(env: *Env) void {
        env.sim.orderAll();
        for (env.sim.nodes, 0..) |*n, i| {
            if (n.disk_extra_ns != 0) env.sim.slowDisk(@intCast(i), 0);
            if (n.vfs.full) env.sim.fillDisk(@intCast(i), false);
        }
    }

    /// From now on each operation of `node`'s tasks (of the `Io`, its
    /// locks and `tardis.yield`) begins `extra_ns` later; 0 ends it: a
    /// machine that is overloaded, or that swaps. What it computes in
    /// between still takes no time. Experimental (docs/stability.md).
    pub fn slowNode(env: *Env, node: NodeId, extra_ns: u64) void {
        env.sim.orderAll();
        env.sim.slowNode(node, extra_ns);
    }

    /// Ends what `slowNode`, `slowDisk` and `fillDisk` did, on every node.
    /// Experimental (docs/stability.md).
    pub fn healNodes(env: *Env) void {
        env.sim.orderAll();
        env.healDisks();
        for (env.sim.nodes, 0..) |*n, i| {
            if (n.op_extra_ns != 0) env.sim.slowNode(@intCast(i), 0);
        }
    }

    /// Gives the directed link `from -> to` (null: every node) a latency or
    /// a speed of its own, for the rest of the run: a satellite link, a
    /// link between two regions. `NetOptions.links` does the same for
    /// every run. What is on its way arrives as it would have; `.{}` makes
    /// the link as `NetOptions` has it. Experimental (docs/stability.md).
    pub fn shapeLink(env: *Env, from: ?NodeId, to: ?NodeId, shape: LinkShape) void {
        env.sim.orderAll();
        env.sim.shapeLink(from, to, shape);
    }

    /// From now on what is sent over the directed link `from -> to` (null:
    /// every node) arrives `extra_ns` later than its latency has it; 0, or
    /// `healAll`, ends it. Experimental (docs/stability.md).
    pub fn slowLink(env: *Env, from: ?NodeId, to: ?NodeId, extra_ns: u64) void {
        env.sim.orderAll();
        env.sim.slowLink(from, to, extra_ns);
    }

    /// Heals every link: none is cut, and none slowed by `slowLink`.
    pub fn healAll(env: *Env) void {
        env.sim.orderAll();
        if (env.sim.net.anySlow()) env.sim.slowLink(null, null, 0);
        if (env.sim.net.anyCut6()) for (0..env.sim.nodes.len) |a| {
            for (0..env.sim.nodes.len) |b| env.sim.setLink6(@intCast(a), @intCast(b), true);
        };
        for (0..env.sim.nodes.len) |a| {
            for (0..env.sim.nodes.len) |b| env.sim.setLink(@intCast(a), @intCast(b), true);
        }
    }

    /// Steps `node`'s real-time clock (an NTP step; monotonic clocks are
    /// unaffected).
    pub fn stepClock(env: *Env, node: NodeId, delta_ns: i64) void {
        env.sim.orderAll();
        env.sim.stepClock(node, delta_ns);
    }

    /// Registers `name` in virtual DNS. `node<N>` and `localhost` always resolve.
    pub fn addHost(env: *Env, name: []const u8, node: NodeId) void {
        env.sim.orderAll();
        env.sim.addHost(name, node);
    }

    /// First error returned by a daemon this iteration, if any. `check`
    /// fails the iteration with it; `sim` users should check it themselves.
    pub fn daemonError(env: *const Env) ?anyerror {
        env.sim.orderAll();
        env.sim.touchGlobal(); // any task's failure sets it
        return env.sim.daemon_error;
    }
};

/// `Options.chaos`: a nemesis that runs from the start of every iteration
/// for a drawn time, then heals.
pub const Chaos = struct {
    nemesis: Nemesis = .{},
    /// Chaos lasts a duration drawn from this range, then heals. The draw is
    /// an ordinary decision: shrinking pulls it to `duration_min_ns`.
    duration_min_ns: u64 = 500 * std.time.ns_per_ms,
    duration_max_ns: u64 = 5 * std.time.ns_per_s,
};

/// Starts `Options.chaos`, if set, and the task that heals it.
fn startAutoChaos(env: *Env) !void {
    const s = env.sim;
    const c = s.auto_chaos orelse return;
    const d = s.decider.range(.fault, c.duration_min_ns, @max(c.duration_min_ns, c.duration_max_ns));
    try env.startChaos(c.nemesis);
    s.heal_at_ns = s.now_ns + d;
    try env.spawnChaos(healer, .{ env, s.chaos_generation, d });
}

fn healer(env: *Env, generation: u32, duration_ns: u64) !void {
    try env.io.sleep(.fromNanoseconds(duration_ns), .awake);
    const s = env.sim;
    if (s.chaos_active and s.chaos_generation == generation) env.heal();
}

/// What a nemesis does and how often (`Env.startChaos`). Between two
/// actions it waits a time drawn from the interval; each kind of action is
/// chosen only if its switch is on.
pub const Nemesis = struct {
    interval_min_ns: u64 = 10 * std.time.ns_per_ms,
    interval_max_ns: u64 = 200 * std.time.ns_per_ms,
    partitions: bool = true,
    crashes: bool = false,
    clock_steps: bool = false,
    /// Called on the nemesis task right after it crashes `node`, to restart
    /// that node's services (for example with `env.spawnOn`). Null: a
    /// `tardis.Cluster` starts its own again.
    restart: ?*const fn (env: *Env, node: NodeId) anyerror!void = null,

    // Revision 208; all experimental (docs/stability.md). A nemesis that
    // names none of these draws what it drew before.

    /// `crashes` may take node 0 too, but for the body and the nemesis,
    /// which live on; what the body had open is closed, and its next use
    /// of it fails. A body that waits for tasks of node 0 should wait
    /// with a `std.Io.Group`, whose `await` returns when they are dropped
    /// (see `Env.crashAt`).
    node_0: bool = false,
    /// After some crashes with `restart` (of nodes but node 0) the node
    /// crashes again within the first 30 file operations of what was
    /// restarted, and is restarted once more: recovery is itself cut off.
    /// Not while a crash of the test's own is armed (`Env.crashAt`).
    recovery_crashes: bool = false,
    /// Cut one direction of a link: the other side hears and cannot answer.
    one_way: bool = false,
    /// Slow the disk of a node (`Env.slowDisk`), by up to `slow_disk_ns`.
    slow_disks: bool = false,
    slow_disk_ns: u64 = 100 * std.time.ns_per_ms,
    /// Fill the disk of a node (`Env.fillDisk`).
    full_disks: bool = false,
    /// Kill a process (`Env.spawnProcess`), on any node.
    process_kills: bool = false,
    /// Called on the nemesis task right after it kills `process`, to start
    /// another in its place. A node starts at most 15 processes in a run;
    /// once it has, none of its processes is killed. Null: as for `restart`.
    process_killed: ?*const fn (env: *Env, process: ProcessId) anyerror!void = null,
    /// The test's own: each is as likely as any other kind of action. It
    /// runs on the nemesis task, on node 0, and can draw with `env.fuzz`.
    actions: []const *const fn (env: *Env) anyerror!void = &.{},

    // Revision 210.

    /// Slow one direction of a link (`Env.slowLink`), by up to
    /// `slow_link_ns`: nothing is lost, and what waits may give up.
    slow_links: bool = false,
    slow_link_ns: u64 = std.time.ns_per_s,
    /// Slow a node (`Env.slowNode`), by up to `slow_node_ns` an operation.
    slow_nodes: bool = false,
    slow_node_ns: u64 = 10 * std.time.ns_per_ms,

    const Extra = enum { one_way, slow_disk, full_disk, process_kill, slow_link, slow_node };
};

fn nemesisLoop(env: *Env, n: Nemesis, generation: u32) !void {
    const s = env.sim;
    // Not the work: an armed crash (`Env.crashAt`) does not count its steps.
    s.tasks[s.current].harness = true;
    const nodes: u64 = s.nodes.len;
    var extra_buf: [std.enums.values(Nemesis.Extra).len]Nemesis.Extra = undefined;
    var extra: std.ArrayList(Nemesis.Extra) = .initBuffer(&extra_buf);
    if (n.one_way) extra.appendAssumeCapacity(.one_way);
    if (n.slow_disks) extra.appendAssumeCapacity(.slow_disk);
    if (n.full_disks) extra.appendAssumeCapacity(.full_disk);
    if (n.process_kills) extra.appendAssumeCapacity(.process_kill);
    if (n.slow_links) extra.appendAssumeCapacity(.slow_link);
    if (n.slow_nodes) extra.appendAssumeCapacity(.slow_node);
    while (true) {
        const d = s.decider.range(.fault, n.interval_min_ns, @max(n.interval_min_ns, n.interval_max_ns));
        try env.io.sleep(.fromNanoseconds(d), .awake);
        if (!s.chaos_active or s.chaos_generation != generation) return;
        // Action 0 (the benign decision) heals.
        const action = s.decider.uniform(.fault, 5 + extra.items.len + n.actions.len);
        switch (action) {
            0 => {
                env.healAll();
                env.healNodes();
            },
            1 => if (n.partitions and nodes >= 2) {
                const a: NodeId = @intCast(s.decider.uniform(.fault, nodes));
                const b: NodeId = @intCast((a + 1 + s.decider.uniform(.fault, nodes - 1)) % nodes);
                env.partition(a, b);
            },
            2 => if (n.partitions and nodes >= 2) env.isolate(@intCast(s.decider.uniform(.fault, nodes))),
            3 => if (n.crashes and (nodes >= 2 or n.node_0)) {
                const node: NodeId = @intCast(if (n.node_0) s.decider.uniform(.fault, nodes) else 1 + s.decider.uniform(.fault, nodes - 1));
                const mode: CrashMode = if (s.decider.boolean(.fault)) .power_loss else .process_crash;
                if (n.restart == null and !canStartAgain(s, node, if (n.recovery_crashes) 2 else 1)) continue;
                if (node == 0) {
                    s.crashNodeSparing(0, mode, s.control);
                } else env.crashNode(node, mode);
                if (n.restart != null or s.services != null) {
                    try startAgain(env, n, node);
                    if (n.recovery_crashes and node != 0) try crashRecovery(env, n, node);
                }
            },
            4 => if (n.clock_steps) {
                const node: NodeId = @intCast(s.decider.uniform(.fault, nodes));
                const step: i64 = @as(i64, @intCast(s.decider.range(.fault, 0, 2 * std.time.ns_per_s))) - std.time.ns_per_s;
                env.stepClock(node, step);
            },
            else => |i| if (i - 5 < extra.items.len) try nemesisExtra(env, n, extra.items[@intCast(i - 5)]) else try n.actions[@intCast(i - 5 - extra.items.len)](env),
        }
    }
}

fn nemesisExtra(env: *Env, n: Nemesis, what: Nemesis.Extra) !void {
    const s = env.sim;
    const nodes: u64 = s.nodes.len;
    switch (what) {
        .one_way => if (nodes >= 2) {
            const a: NodeId = @intCast(s.decider.uniform(.fault, nodes));
            env.cutLink(a, @intCast((a + 1 + s.decider.uniform(.fault, nodes - 1)) % nodes));
        },
        .slow_disk => {
            const node: NodeId = @intCast(s.decider.uniform(.fault, nodes));
            env.slowDisk(node, s.decider.range(.fault, 0, n.slow_disk_ns));
        },
        .slow_link => if (nodes >= 2) {
            const a: NodeId = @intCast(s.decider.uniform(.fault, nodes));
            const b: NodeId = @intCast((a + 1 + s.decider.uniform(.fault, nodes - 1)) % nodes);
            env.slowLink(a, b, s.decider.range(.fault, 0, n.slow_link_ns));
        },
        .slow_node => {
            const node: NodeId = @intCast(s.decider.uniform(.fault, nodes));
            env.slowNode(node, s.decider.range(.fault, 0, n.slow_node_ns));
        },
        .full_disk => env.fillDisk(@intCast(s.decider.uniform(.fault, nodes)), true),
        .process_kill => {
            var alive: [64]ProcessId = undefined;
            var len: usize = 0;
            for (0..s.nodes.len) |node| for (1..16) |number| {
                const p: ProcessId = .{ .node = @intCast(node), .number = @intCast(number) };
                if (len == alive.len or !env.processAlive(p)) continue;
                // It could not be replaced.
                if (if (n.process_killed != null) s.procs_next[node] >= Sim.procs_started_max else !canStartAgain(s, @intCast(node), 1)) continue;
                alive[len] = p;
                len += 1;
            };
            if (len == 0) return;
            const p = alive[@intCast(s.decider.uniform(.fault, len))];
            env.killProcess(p);
            if (n.process_killed) |f| try f(env, p) else if (s.services) |c| try c.f(c.ctx, p.node, p.number);
        },
    }
}

/// `Nemesis.recovery_crashes`: `node` has just been restarted.
fn crashRecovery(env: *Env, n: Nemesis, node: NodeId) !void {
    const s = env.sim;
    if (s.crashArmed() or !s.decider.boolean(.fault)) return;
    const crashes = env.nodeCrashCount(node);
    s.armCrash(node, 0, null, 30, null);
    s.crash_at.?.chaos = true;
    // It looks often, so that the node is not down for long; `heal` takes
    // the crash back if it has not come.
    for (0..200) |_| {
        if (env.nodeCrashCount(node) != crashes or !s.chaosArmed()) break;
        try env.io.sleep(.fromMilliseconds(1), .awake);
    }
    s.disarmChaos();
    if (env.nodeCrashCount(node) != crashes) try startAgain(env, n, node);
}

/// Whether the nemesis may have a `tardis.Cluster`, if there is one, start
/// a service on `node` `times` times more: half of the processes a node may
/// start are left to the test, for its own upgrades.
fn canStartAgain(s: *const Sim, node: NodeId, times: u8) bool {
    return s.services == null or s.procs_next[node] + times <= Sim.procs_started_max / 2 + 1;
}

/// After the nemesis crashed `node`: the test's own way, or its cluster's.
fn startAgain(env: *Env, n: Nemesis, node: NodeId) !void {
    const with = env.sim.withBody();
    defer with.end();
    if (n.restart) |r| try r(env, node) else if (env.sim.services) |c| try c.f(c.ctx, node, null);
}

fn expectNoLeaksExcluding(s: *Sim, exclude: Sim.TaskId) !void {
    const r = s.leaks(exclude);
    if (!r.any()) return;
    if (s.config.report) {
        std.debug.print("tardis: leak check failed: {d} live task(s), {d} open handle(s), {d} live allocation(s)\n", .{
            r.tasks, r.handles, r.allocations,
        });
    }
    // Noted, and printed after the run: this may be on a task's stack,
    // where std cannot print a stack on every system.
    if (s.trackingAllocations() and r.allocations > 0) s.leak_nodes |= r.nodes;
    return error.ResourceLeak;
}

/// Live allocations a leak report prints, per node.
const leaked_shown_max = 8;

/// The live allocations of the nodes in `nodes`, with their sizes and the
/// stacks that made them (recorded by `trackAllocations`).
fn printLiveAllocations(s: *Sim, nodes: u128) void {
    for (s.nodes, 0..) |*n, i| {
        if (nodes & (@as(u128, 1) << @intCast(i)) == 0 or n.heap.live_count == 0) continue;
        var out: [leaked_shown_max]alloc_mod.Live = undefined;
        const shown, const all = n.heap.liveAllocations(&out);
        std.debug.print("tardis: node {d} has {d} live allocation(s) ({d} bytes)", .{ i, n.heap.live_count, n.heap.live_bytes });
        if (all > shown.len) std.debug.print("; the first {d} made:\n", .{shown.len}) else std.debug.print(":\n", .{});
        for (shown, 0..) |l, k| {
            std.debug.print("tardis: live allocation {d}: {d} bytes, made at:\n", .{ k + 1, l.len });
            std.debug.dumpStackTrace(&.{ .return_addresses = @constCast(l.frames()), .skipped = .none });
        }
        if (all > shown.len) std.debug.print("tardis: and {d} more\n", .{all - shown.len});
        if (n.heap.track_lost > 0) std.debug.print("tardis: {d} allocation(s) could not be recorded (no memory for the table)\n", .{n.heap.track_lost});
    }
}

/// Runs a leaking case once more with every allocation's size and stack
/// recorded, and prints the ones still live at the end: which they are,
/// where the leak report's count alone does not say.
fn reportLeakedAllocations(s: *Sim, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, keep: ?[]const u64, forced: []const decide.Forced) void {
    const overlay: decide.Overlay = .{ .keep = keep, .forced = forced };
    s.overlay = if (keep != null or forced.len > 0) &overlay else null;
    defer s.overlay = null;
    const was_rerun = s.rerun;
    s.rerun = true;
    defer s.rerun = was_rerun;
    const was_report = s.config.report;
    s.config.report = false;
    defer s.config.report = was_report;
    s.trackAllocations(true);
    defer s.trackAllocations(false);
    s.leak_nodes = 0;
    _ = runOnce(s, body, seed, persona, null, true);
    // Only a leak with allocations in it: tasks, handles and sockets are
    // counted in the line before.
    var any = false;
    for (s.nodes, 0..) |*n, i| {
        if (s.leak_nodes & (@as(u128, 1) << @intCast(i)) != 0 and n.heap.live_count > 0) any = true;
    }
    if (!any) return;
    std.debug.print("tardis: the run again, recording each allocation:\n", .{});
    printLiveAllocations(s, s.leak_nodes);
    std.debug.print("\n", .{});
}

/// Generates fuzz input from a TARDIS `io`. Panics if `io` is not simulated.
pub fn fuzzInput(comptime T: type, io: std.Io) !T {
    const s = Sim.fromIo(io) orelse @panic("tardis.fuzzInput: io is not a TARDIS io");
    var g = s.generator();
    return g.value(T);
}

/// Campaign-wide reachability assertion; see `Env.sometimes`.
pub fn assertSometimes(io: std.Io, comptime name: []const u8, cond: bool) void {
    const s = Sim.fromIo(io) orelse return;
    s.catalog.sometimes(name, cond);
}

/// A number for the running thread, as `std.Thread.getCurrentId()` gives
/// one, but inside a simulation a number for the running task.
///
/// Every task of a run is a fiber on one real thread, so
/// `std.Thread.getCurrentId()` gives them all the same number, and code
/// that keys anything by it (a re-entrant lock's owner, a per-thread
/// table) takes two tasks for one. Inside a simulation this gives each
/// task its own number: a run's first task has `0x2000_0000` and each task
/// spawned takes the next, so a number is never given twice in a run and
/// a seed gives every task the same number each time it runs. The body of
/// a `check` is the second task (the first waits for it), so it has
/// `0x2000_0001`; in the loop form (`tardis.sim`) the body is the first.
/// Outside a simulation (no simulator on this thread) it is
/// `std.Thread.getCurrentId()`, and so it is in a thread the code under
/// test starts in system-call mode, which has its own (`gettid`'s).
/// `threadlocal` variables stay shared by every task unless
/// `Options.task_locals` names them (docs/threads.md).
pub fn threadId() std.Thread.Id {
    const s = Sim.activeOrNull() orelse return std.Thread.getCurrentId();
    return @intCast(s.threadId());
}

/// A scheduling point: inside a simulation the simulator may switch to
/// another task here, as at any `std.Io` operation that is one. Outside a
/// simulation it does nothing, and so it does in a thread the code under
/// test starts in system-call mode (that thread switches at its system
/// calls). For code that shares memory between tasks with no `std.Io`
/// call between the accesses (docs/threads.md, "Where tasks switch").
pub fn yield() void {
    const s = Sim.activeOrNull() orelse return;
    s.yieldPoint();
}

/// Returns true if `io` is a TARDIS simulated io.
pub fn isSimulated(io: std.Io) bool {
    return Sim.fromIo(io) != null;
}

/// What `cloneFile` can fail with.
pub const CloneError = Sim.CloneError;
/// The name to register a program under for it to run every command no
/// other registration names (`Env.registerProgram`; revision 187).
pub const any_program = Sim.any_program;
/// What a device mounted with `Env.mountDevice` can do.
pub const DeviceOptions = vfs.DeviceOptions;
pub const ResourceLimits = vfs.ResourceLimits;
/// Whose program makes the calls (`Env.setUser`). Experimental
/// (docs/stability.md).
pub const User = vfs.User;
/// A file's owner and permission bits (`Env.fileAttrs`). Experimental
/// (docs/stability.md).
pub const FileAttrs = vfs.Attrs;

/// Clones `src` into `dst`: `src`'s blocks replace the same blocks of
/// `dst`, and the two share them until one is written (a reflink; Linux's
/// `ioctl(dst, FICLONE, src)`). As there, `dst` is never made shorter: one
/// that was longer keeps what it held past `src`'s last block, so truncate
/// it first for an exact copy. An empty `src` changes nothing, and a file
/// is not cloned onto itself (`error.OperationUnsupported`). `src` must be
/// open for reading and `dst` for writing, not appending. Revision 187.
/// Experimental (docs/stability.md).
///
/// `std.Io` has no such operation, so code that wants to clone (and fall
/// back to a copy where it cannot) has nothing to call that a simulated
/// `Io` could answer. This is that call:
///
/// - Under a simulated `Io` the simulated filesystem answers: the clone
///   is made, or refused with `error.OperationUnsupported` where the
///   persona or the device has no reflinks (ext4, NTFS, ZFS on FreeBSD;
///   `Persona.reflinks`, `DeviceOptions.reflinks`) and with
///   `error.CrossDevice` between two devices (`Env.mountDevice`). Rules
///   reach it as `.clone` (`Env.calls`), and it is a scheduling point.
/// - Under any other `Io`, on Linux, it makes the system call itself
///   (blocking, and not cancelable); elsewhere it is
///   `error.OperationUnsupported`, which is the caller's cue to copy.
pub fn cloneFile(io: std.Io, src: std.Io.File, dst: std.Io.File) CloneError!void {
    if (Sim.fromIo(io)) |s| return s.fileClone(src, dst);
    if (builtin.os.tag != .linux) return error.OperationUnsupported;
    const linux = std.os.linux;
    const ficlone = 0x40049409;
    while (true) {
        const rc = linux.ioctl(dst.handle, ficlone, @as(usize, @intCast(src.handle)));
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            .XDEV => return error.CrossDevice,
            .OPNOTSUPP, .NOTTY, .NOSYS, .INVAL => return error.OperationUnsupported,
            .ISDIR => return error.IsDir,
            .BADF => return error.NotOpenForWriting,
            .PERM, .ACCES, .TXTBSY => return error.AccessDenied,
            .NOSPC, .DQUOT => return error.NoSpaceLeft,
            .IO => return error.InputOutput,
            else => return error.Unexpected,
        }
    }
}

// ===========================================================================
// check

const Replay = struct { seed: ?u64, persona: ?Persona };

/// Long campaigns without editing tests (plan3.md I1), in tests only:
/// `TARDIS_PRESET` sizes the checks that chose no size (`Preset`),
/// `TARDIS_CAMPAIGN_SALT=<number>` gives every `check` other seeds than
/// its usual ones (a nightly job passes a new number each night), and
/// `TARDIS_ITERATIONS_SCALE=<n>` multiplies its iterations. A failure's
/// replay lines name the seed itself, so they work without either.
fn campaignFromEnv(gpa: Allocator, o: *Options) void {
    if (!builtin.is_test) return;
    if (std.testing.environ.getAlloc(gpa, "TARDIS_CAMPAIGN_SALT")) |text| {
        defer gpa.free(text);
        if (std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 0)) |salt| {
            o.campaign_seed = decide.mix(o.campaign_seed, salt);
        } else |_| std.debug.print("tardis: ignoring unparsable TARDIS_CAMPAIGN_SALT=\"{s}\"\n", .{text});
    } else |_| {}
    if (std.testing.environ.getAlloc(gpa, "TARDIS_PRESET")) |text| {
        defer gpa.free(text);
        if (std.meta.stringToEnum(Preset, std.mem.trim(u8, text, " \t\r\n"))) |p| {
            p.apply(o);
        } else std.debug.print("tardis: ignoring TARDIS_PRESET=\"{s}\" (quick, thorough or nightly)\n", .{text});
    } else |_| {}
    if (std.testing.environ.getAlloc(gpa, "TARDIS_ITERATIONS_SCALE")) |text| {
        defer gpa.free(text);
        if (std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 0)) |scale| {
            o.iterations *|= @max(scale, 1);
        } else |_| std.debug.print("tardis: ignoring unparsable TARDIS_ITERATIONS_SCALE=\"{s}\"\n", .{text});
    } else |_| {}
    shrinkFromEnv(gpa, o);
    if (std.testing.environ.getAlloc(gpa, "TARDIS_RESUME")) |text| {
        defer gpa.free(text);
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.eql(u8, t, "1")) o.resume_campaign = true else if (std.mem.eql(u8, t, "0") or t.len == 0) o.resume_campaign = false else std.debug.print("tardis: ignoring TARDIS_RESUME=\"{s}\" (1 or 0)\n", .{text});
    } else |_| {}
    if (std.testing.environ.getAlloc(gpa, "TARDIS_EXPLORE")) |text| {
        defer gpa.free(text);
        if (std.meta.stringToEnum(Explore, std.mem.trim(u8, text, " \t\r\n"))) |e| {
            o.explore = e;
        } else std.debug.print("tardis: ignoring TARDIS_EXPLORE=\"{s}\" (random, guided, directed or branching)\n", .{text});
    } else |_| {}
}

/// `TARDIS_SHRINK_RUNS` and `TARDIS_SHRINK_SECONDS` (test builds only).
fn shrinkFromEnv(gpa: Allocator, o: *Options) void {
    if (!builtin.is_test) return;
    if (std.testing.environ.getAlloc(gpa, "TARDIS_SHRINK_RUNS")) |text| {
        defer gpa.free(text);
        if (std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 0)) |runs| {
            if (runs == 0) o.shrink = false else o.shrink_runs_max = runs;
        } else |_| std.debug.print("tardis: ignoring unparsable TARDIS_SHRINK_RUNS=\"{s}\"\n", .{text});
    } else |_| {}
    if (std.testing.environ.getAlloc(gpa, "TARDIS_SHRINK_SECONDS")) |text| {
        defer gpa.free(text);
        if (std.fmt.parseInt(u32, std.mem.trim(u8, text, " \t\r\n"), 0)) |seconds| {
            o.shrink_seconds_max = seconds;
        } else |_| std.debug.print("tardis: ignoring unparsable TARDIS_SHRINK_SECONDS=\"{s}\"\n", .{text});
    } else |_| {}
}

fn replayFromEnv(gpa: Allocator) Replay {
    var r: Replay = .{ .seed = null, .persona = null };
    if (!builtin.is_test) return r;
    if (std.testing.environ.getAlloc(gpa, "TARDIS_SEED")) |text| {
        defer gpa.free(text);
        r.seed = std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 0) catch blk: {
            std.debug.print("tardis: ignoring unparsable TARDIS_SEED=\"{s}\"\n", .{text});
            break :blk null;
        };
    } else |_| {}
    if (std.testing.environ.getAlloc(gpa, "TARDIS_PERSONA")) |text| {
        defer gpa.free(text);
        r.persona = std.meta.stringToEnum(Persona, std.mem.trim(u8, text, " \t\r\n"));
    } else |_| {}
    return r;
}

const RunOutcome = struct {
    result: anyerror!void,
    trace_hash: u64,
    /// For `error.SecurityViolation`: the security layer's key for the
    /// run's first finding (seam 4), 0 otherwise.
    finding: u64 = 0,
};

/// `Options.setup`: runs before each iteration's body, always with the same
/// seed.
pub const SetupFn = *const fn (env: *Env) anyerror!void;

/// Runs `Options.setup` (if any) and switches to the iteration's seed.
fn applySetup(s: *Sim, options: Options) void {
    s.auto_chaos = options.chaos;
    const f = options.setup orelse return;
    s.setup_fn = f;
    s.setup_seed = decide.mix(options.campaign_seed, 0x5E70_5E70_5E70_5E70);
    // A snapshot does not hold the body's copies of `task_locals`, which
    // setup may have set.
    s.warm.enabled = options.warm_restore and options.task_locals.len == 0;
}

fn runSetup(env: *Env) !void {
    const p = env.sim.setup_fn orelse return;
    const setup: SetupFn = @ptrCast(@alignCast(p));
    // Later iterations start from a snapshot of what setup left, when
    // that is all it left (`Sim.Warm`).
    if (!env.sim.warmRestore()) {
        try setup(env);
        env.sim.warmCapture();
    }
    env.sim.reseed(env.seed);
}

fn BodyThunk(comptime body: fn (*Env) anyerror!void) type {
    return struct {
        fn call(ctx: *anyopaque) anyerror!void {
            const env: *Env = @ptrCast(@alignCast(ctx));
            try runSetup(env);
            try startAutoChaos(env);
            // What TARDIS draws after the body is nothing to go on from.
            defer if (env.sim.reached) |r| {
                r.drawn = env.sim.decider.keyed_draws;
            };
            return body(env);
        }
    };
}

/// `Options.prime`: one run that does the body's once-only work and is
/// thrown away, before this simulator's first run. Marked as a rerun, as
/// the shrinker's runs are, so that a security layer does not tally it.
fn primeRun(s: *Sim, comptime body: fn (*Env) anyerror!void, persona: Persona) void {
    s.config.prime = false; // once for this simulator
    const print = s.config.report;
    s.config.report = false;
    defer s.config.report = print;
    const was_rerun = s.rerun;
    s.rerun = true;
    defer s.rerun = was_rerun;
    // Nor is what it does the first run's (directed exploration).
    const logs = .{ s.domain_log, s.op_log, s.edge_watch };
    s.domain_log = null;
    s.op_log = null;
    s.edge_watch = null;
    defer s.domain_log, s.op_log, s.edge_watch = logs;
    const out = runOnce(s, body, 0, persona, null, false);
    out.result catch {};
    // What it reached with `sometimes` is not the campaign's.
    s.catalog.resetCounts();
}

/// `iteration`: the campaign's, or null for a run that is not one (a shrink
/// candidate, a replay, a run of the kept corpus, setup's priming).
fn runOnce(s: *Sim, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, campaign_iteration: ?u32, leak_check: bool) RunOutcome {
    const iteration = campaign_iteration orelse 0;
    if (s.config.prime) primeRun(s, body, persona);
    if (s.config.emulate_syscalls) startOneThread();
    if (s.call_recorder) |rec| rec.live = !rec.stopped or rec.directed;
    s.beginRun(s.setup_seed orelse seed, persona);
    if (s.edge_watch) |w| w.begin();
    s.iteration = iteration;
    var env = Env.init(s, iteration);
    env.seed = seed;
    // The counter first and last: arming it is a system call.
    // Before the vDSO is trapped: the unwinder's first use reads it.
    if (s.config.trap_syscalls) syscalls.warmUnwinder();
    const virtual_counter = s.config.virtual_tsc and tsc.begin(&s.now_ns);
    const emulator: ?syscalls.Emulator = if (syscalls.supported and s.config.emulate_syscalls) &sysemu.emulate else null;
    // In system-call mode the vDSO's clocks are answered too (`vdso.zig`).
    const vdso_trapped = emulator != null and tsc.install() and vdso.begin();
    // There is a vDSO and it is not protected: C code's clock reads would
    // be the host's, and nothing else would say so.
    const vdso_open = emulator != null and !vdso_trapped and vdso.present();
    if (emulator != null) sysemu.resetRun();
    const trapping = s.config.trap_syscalls and syscalls.begin(emulator);
    if (syscalls.supported and trapping and emulator != null) syscalls.stray_answerer = &sysemu.strayRule;
    if (s.config.emulate_syscalls and !trapping) {
        // No trap, no system-call mode: the body's calls would reach the
        // real kernel and the real disk, so it is not run.
        if (vdso_trapped) _ = vdso.end();
        if (virtual_counter) _ = tsc.end();
        s.endRunChecks();
        s.endRun();
        if (s.call_recorder) |rec| rec.live = false;
        return .{ .result = error.SyscallModeUnsupported, .trace_hash = 0, .finding = 0 };
    }
    // A forked child's crash is reported by its parent.
    const marked = s.child_abort == null;
    if (marked) crash.enter(.{ .iteration = campaign_iteration, .persona = @tagName(persona), .seed = seed, .overlay = s.overlay });
    const r = s.drive(BodyThunk(body).call, &env);
    if (marked) crash.leave();
    // What ran since its last draw, before the end's checks run.
    if (s.edge_watch) |w| w.end(@intCast(s.domain_log.?.len));
    const stray = if (trapping) syscalls.end() else null;
    if (syscalls.supported and emulator != null) {
        sysstep.reset();
        syssignal.restoreActions();
    }
    const vdso_lifted = vdso_trapped and vdso.end();
    if (virtual_counter) _ = tsc.end();
    s.endRunChecks();
    var result = withExpectations(s, r.outcome);
    if (vdso_lifted) {
        if (s.config.report) std.debug.print("tardis: the vDSO could not stay trapped (a thread was inside it when the run began, the code read its image, or it called a vDSO function tardis does not answer): the run's later clock reads may have been the host's\n", .{});
        result = error.StraySyscall;
    }
    if (vdso_open) {
        if (s.config.report) std.debug.print("tardis: the vDSO could not be trapped (its image was found and its functions were not, or it could not be protected): clock reads through it may have been the host's\n", .{});
        result = error.StraySyscall;
    }
    if (stray) |call| {
        if (s.config.report) std.debug.print("tardis: the code under test tried {d} real system call(s), the first one {s} (number {d}): it left the simulation, so the run does not depend on its seed alone\n", .{ call.count, syscalls.name(call.number), call.number });
        if (s.config.report and call.path.len > 0) std.debug.print("tardis: that call named \"{s}\"\n", .{call.path});
        if (s.config.report) if (call.args) |args| std.debug.print("tardis: its first three arguments were 0x{x}, 0x{x}, 0x{x}\n", .{ args[0], args[1], args[2] });
        if (s.config.report and call.trace.len > 0) {
            std.debug.print("tardis: it was made from:\n", .{});
            std.debug.dumpStackTrace(&.{ .return_addresses = @constCast(call.trace), .skipped = if (call.trace_cut) .unknown else .none });
        }
        if (s.config.report and call.refused != 0) std.debug.print("tardis: {d} of them would have started a thread or a process, which the simulation cannot hold: refused, not made (docs/threads.md)\n", .{call.refused});
        // A run that left the simulation proves nothing, whether it passed
        // or failed: its outcome does not follow from its seed.
        result = error.StraySyscall;
    }
    if (result) |_| {
        if (s.daemon_error) |err| {
            // These two said what they were where they were found.
            if (s.config.report and err != error.SecurityViolation and err != error.WriteAfterFree) std.debug.print("tardis: a daemon task failed with error.{s}\n", .{@errorName(err)});
            result = err;
        }
    } else |_| {}
    if (result) |_| {
        if (leak_check) result = expectNoLeaksExcluding(s, r.control);
    } else |err| if (err == error.SecurityViolation and s.config.report) for (&s.security_places) |*place| {
        if (place.address == 0) continue;
        std.debug.print("tardis: {s}, at:\n", .{place.what});
        std.debug.dumpStackTrace(&.{ .return_addresses = @as(*[1]usize, &place.address), .skipped = .none });
    };
    const hash = s.trace.hash;
    // Fold the outcome in so a different error is a different trace.
    const outcome_word: u64 = if (result) |_| 0 else |err| @intFromError(err);
    const finding: u64 = if (result) |_| 0 else |err| if (err == error.SecurityViolation) s.secFindingKey() else if (err == error.ExpectationFailed) s.expectFindingKey() else 0;
    if (!s.rerun) s.countConcurrency();
    s.endRun();
    if (s.call_recorder) |rec| if (rec.live) {
        // A run made again (to compare, or to warm up) is not counted
        // twice; a run that failed is not counted, and ends the recording.
        const passed = if (result) |_| true else |_| false;
        rec.endRun(passed and !s.rerun and !rec.stopped);
        if (!passed and !s.rerun) rec.stopped = true;
        rec.live = false;
    };
    return .{ .result = result, .trace_hash = decide.mix(hash, outcome_word), .finding = finding };
}

/// A run's outcome with its expectations (revision 182): one broken
/// while it ran fails it, whatever the body then returned, since it came
/// first; one counted too few times fails a run that passed.
fn withExpectations(s: *Sim, result: anyerror!void) anyerror!void {
    // A failed daemon task or a security finding is the run's error, not
    // the count it left short.
    if (result) |_| {
        if (s.daemon_error == null) s.expectEnd();
    } else |_| {}
    if (s.expect_broken != null) return error.ExpectationFailed;
    return result;
}

fn reportFailure(s: *Sim, err: anyerror, iteration: u32, iterations: u32, seed: u64, persona: Persona, forced: []const decide.Forced) void {
    if (s.reported_len < s.reported.len and forced.len <= explore.forced_max) {
        var r: persist.Failed = .{ .persona = persona, .seed = seed, .forced_len = @intCast(forced.len) };
        @memcpy(r.forced[0..forced.len], forced);
        s.reported[s.reported_len] = r;
        s.reported_len += 1;
    }
    var token_buf: [ShrinkReport.token_bytes_max]u8 = undefined;
    var failed: FailedRun = .{ .err = err, .token = if (forced.len == 0) "" else shrink.formatToken(&token_buf, @tagName(persona), seed, null, forced) orelse "" };
    failed.token_too_long = forced.len > 0 and failed.token.len == 0;
    if (!s.config.report) return writeFailureTrace(s, persona, seed, failed, false);
    std.debug.print(
        \\
        \\tardis: FAILED  iteration {d}/{d}  persona={s}  seed=0x{x:0>16}
        \\tardis: error.{s}
        \\
    , .{ iteration + 1, iterations, @tagName(persona), seed, @errorName(err) });
    s.trace.dump(16);
    writeFailureTrace(s, persona, seed, failed, true);
    s.printLimitsHit();
    s.printRefused();
    if (syscalls.droppedInCallSeed()) |earlier| if (earlier != seed) std.debug.print(
        "tardis: an earlier run (seed=0x{x}) dropped a task inside a system call, and a C library's state outlives a run: if this failure does not come back on replay, that run's leftovers are the likely cause\n",
        .{earlier},
    );
    if (forced.len == 0) {
        std.debug.print("tardis: replay with:  TARDIS_SEED=0x{x:0>16} TARDIS_PERSONA={s} {s}\n\n", .{ seed, @tagName(persona), replayCommand() });
        return;
    }
    if (failed.token.len > 0) {
        std.debug.print("tardis: replay with:  TARDIS_REPLAY={s} {s}\n\n", .{ failed.token, replayCommand() });
    } else {
        std.debug.print("tardis: the replay token is too long to print, and the seed alone may not bring the failure back\n\n", .{});
    }
}

// ===========================================================================
// Shrinking and replay tokens (M3)

/// Filled by `check` when it shrinks a failure (for tests and tooling).
pub const ShrinkReport = struct {
    /// Decisions with their natural (or forced) value in the failing run.
    before: usize = 0,
    /// ... and after shrinking.
    after: usize = 0,
    runs: u32 = 0,
    /// Kept decisions whose value was lowered (`shrink.minimizeValues`).
    values: usize = 0,
    /// False if shrinking was skipped (failure did not reproduce, too many
    /// decisions, or shrinking disabled).
    shrunk: bool = false,
    /// The shrink was ended by `Options.shrink_seconds_max`: the result is
    /// the smallest failing run it had found.
    timed_out: bool = false,
    /// What the shrunk run needs (`Options.explain`); null if not looked
    /// at. Experimental (docs/stability.md).
    explanation: ?explain.Explanation = null,
    token_buf: [token_bytes_max]u8 = undefined,
    token_len: usize = 0,

    /// The longest replay token a report holds.
    pub const token_bytes_max = 16 * 1024;

    /// The replay token of the shrunk run (of the run as found when `shrunk`
    /// is false); empty when it did not fit.
    pub fn token(r: *const ShrinkReport) []const u8 {
        return r.token_buf[0..r.token_len];
    }
};

/// Runs `body` once with a shrink candidate's overlay and recorder installed.
/// Returns true if it failed with `target` and, for a security violation,
/// with the same finding (`finding`, seam 4): a candidate that trades one
/// CWE for another is a different bug, not a smaller one.
fn runCandidate(s: *Sim, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, c: shrink.Candidate, target: anyerror, finding: u64, leak_check: bool) bool {
    const overlay: decide.Overlay = .{ .keep = c.keep, .forced = c.forced };
    s.overlay = &overlay;
    s.recorder = c.recorder;
    defer {
        s.overlay = null;
        s.recorder = null;
    }
    const out = runOnce(s, body, seed, persona, null, leak_check);
    if (out.result) |_| return false else |err| return err == target and out.finding == finding;
}

/// Fills `report` from a finished shrinker and prints it (the shrunk run
/// must have just been re-run, so the trace ring shows it).
fn reportShrunk(s: *Sim, sh: *shrink.Shrinker, persona: Persona, seed: u64, target: anyerror, report: *ShrinkReport, print: bool, why: ?*const Explained) void {
    report.before = sh.before;
    report.after = sh.keep().len;
    report.values = sh.lowered;
    report.runs = sh.runs;
    report.shrunk = true;
    if (shrink.formatToken(&report.token_buf, @tagName(persona), seed, sh.keep(), sh.forcedResult())) |t| report.token_len = t.len;
    const failed: FailedRun = .{ .err = target, .token = report.token(), .token_too_long = report.token_len == 0, .shrunk = .{ .before = report.before, .after = report.after, .runs = report.runs }, .why = why };
    if (!print) return writeFailureTrace(s, persona, seed, failed, false);
    std.debug.print("tardis: shrunk {d} -> {d} decisions and lowered {d} values in {d} runs (every other decision is benign: no fault, no preemption, nothing lost in a crash, minimal input)\n", .{ report.before, report.after, report.values, report.runs });
    s.trace.dump(16);
    writeFailureTrace(s, persona, seed, failed, true);
    if (why) |w| explain.print(&w.what, &w.failing, if (w.what.told_apart != null) &w.passing else null, w.err);
    if (report.token_len > 0) {
        std.debug.print("tardis: replay the shrunk run with:  TARDIS_REPLAY={s} {s}\n\n", .{ report.token(), replayCommand() });
    } else {
        std.debug.print("tardis: the shrunk replay token is too long to print\n\n", .{});
    }
}

/// Shrinks the failure `target` of `(seed, persona, forced)` and prints it.
fn shrinkAndReport(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, forced: []const decide.Forced, target: anyerror, options: Options) void {
    var report: ShrinkReport = .{};
    defer if (options.shrink_report) |r| {
        r.* = report;
    };
    const leaked = target == error.ResourceLeak and s.config.report;
    if (!options.shrink) {
        if (leaked) reportLeakedAllocations(s, body, seed, persona, null, forced);
        return;
    }
    const was_rerun = s.rerun;
    s.rerun = true;
    defer s.rerun = was_rerun;
    const print = s.config.report;
    s.config.report = false;
    defer s.config.report = print;

    // Record every decision of the failing run.
    const rec_buf = gpa.alloc(u64, options.shrink_decisions_max) catch return;
    defer gpa.free(rec_buf);
    var rec = decide.Recorder.init(rec_buf);
    const as_found: decide.Overlay = .{ .forced = forced };
    s.overlay = if (forced.len > 0) &as_found else null;
    s.recorder = &rec;
    const natural = runOnce(s, body, seed, persona, null, options.leak_check);
    s.overlay = null;
    s.recorder = null;
    const ok = if (natural.result) |_| false else |err| err == target;
    if (!ok or rec.overflowed) {
        if (print) std.debug.print("tardis: not shrinking ({s})\n\n", .{if (rec.overflowed) "too many decisions; raise shrink_decisions_max" else "the failure did not reproduce"});
        if (leaked and ok) {
            s.config.report = print;
            reportLeakedAllocations(s, body, seed, persona, null, forced);
        }
        return;
    }

    var sh = shrink.Shrinker.init(gpa, rec.keys[0..rec.len], forced, options.shrink_runs_max, options.shrink_decisions_max) catch return;
    defer sh.deinit();
    const scratch = gpa.alloc(u64, @max(rec.len, 1)) catch return;
    defer gpa.free(scratch);
    const scratch_forced = gpa.alloc(decide.Forced, forced.len + rec.len + 1) catch return;
    defer gpa.free(scratch_forced);
    var budget: ShrinkBudget = .start(options.shrink_seconds_max, print);
    defer budget.end();
    budget.best(&sh, scratch, scratch_forced, persona, seed);
    // The finding of the run as found: candidates must reproduce it.
    const finding = natural.finding;
    while (sh.next()) |c| {
        const failed = runCandidate(s, body, seed, persona, c, target, finding, options.leak_check);
        sh.result(failed);
        if (failed) budget.best(&sh, scratch, scratch_forced, persona, seed);
        budget.tick(&sh);
    }
    budget.say(&sh);

    rec = decide.Recorder.init(rec_buf);
    var why: Explained = undefined;
    const explained = (options.explain orelse (print or s.config.trace_always)) and !budget.cut and
        why.find(gpa, s, body, seed, persona, &sh, target, finding, options.leak_check, &rec, budget.deadline);
    defer if (explained) why.deinit(gpa);
    if (explained) report.explanation = why.what;

    // Re-run the shrunk case so the trace ring shows it.
    rec = decide.Recorder.init(rec_buf);
    s.shrunk_shown = print;
    _ = runCandidate(s, body, seed, persona, .{ .keep = sh.keep(), .forced = sh.forcedResult(), .recorder = &rec }, target, finding, options.leak_check);
    s.shrunk_shown = false;
    reportShrunk(s, &sh, persona, seed, target, &report, print, if (explained) &why else null);
    report.timed_out = budget.cut;
    // Shrinking is over: an interrupt in the leak report's run is not one
    // of it.
    budget.end();
    if (leaked) {
        s.config.report = print;
        reportLeakedAllocations(s, body, seed, persona, sh.keep(), sh.forcedResult());
    }
}

/// `Options.explain`: what a shrunk failure needs, and the traces of it and
/// of the nearest run that passes.
const Explained = struct {
    what: explain.Explanation,
    failing: trace.Trace,
    /// Only with `what.told_apart`.
    passing: trace.Trace,
    err: anyerror,

    /// Longer than the run's own ring usually is: the runs may part long
    /// before they end.
    const ring_len_max = 1 << 14;

    fn deinit(x: *Explained, gpa: Allocator) void {
        gpa.free(x.failing.ring);
        gpa.free(x.passing.ring);
    }

    /// False: nothing to say (no memory, or the run did not fail again).
    fn find(x: *Explained, gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, sh: *shrink.Shrinker, target: anyerror, finding: u64, leak_check: bool, rec: *decide.Recorder, deadline: ?i96) bool {
        const keep = sh.keep();
        var rings: [3][]trace.Event = @splat(&.{});
        var given = false;
        defer if (!given) for (rings) |r| gpa.free(r);
        for (&rings) |*r| r.* = gpa.alloc(trace.Event, ring_len_max) catch return false;
        const less = gpa.alloc(u64, keep.len) catch return false;
        defer gpa.free(less);
        const own = s.trace.ring;
        defer {
            s.trace.ring = own;
            s.trace.reset();
        }

        // Where each is made, and what it decides.
        var marks: explain.Marks = .{ .keep = keep };
        const domains = gpa.alloc(decide.Domain, keep.len) catch return false;
        defer gpa.free(domains);
        var log: decide.DomainLog = .init(domains);
        log.only = keep;
        s.marks = &marks;
        s.domain_log = &log;
        s.trace.ring = rings[0];
        const fails = runCandidate(s, body, seed, persona, .{ .keep = keep, .forced = sh.forcedResult(), .recorder = rec }, target, finding, leak_check);
        s.marks = null;
        s.domain_log = null;
        if (!fails) return false;
        x.failing = s.trace;
        x.err = target;
        marks.into(&x.what);
        for (x.what.decisions[0..x.what.len]) |*d| {
            for (log.slice()) |*l| if (l.key == d.key) {
                d.class = l.class;
                if (l.class == .swarm) d.swarm = @fromBackingInt(@intCast(l.detail));
            };
            var i = d.events_before;
            while (explain.nextShown(&x.failing, &i)) |v| if (v.task == d.task) {
                d.next = v.*;
                break;
            };
        }

        // Without each, the last first: the first that passes is the
        // nearest.
        var scratch: usize = 1;
        x.passing = .init(rings[2]);
        var i: usize = x.what.len;
        while (i > 0) {
            i -= 1;
            if (deadline) |t| if (ShrinkBudget.now() >= t) break;
            const d = &x.what.decisions[i];
            var n: usize = 0;
            for (keep) |k| if (k != d.key) {
                less[n] = k;
                n += 1;
            };
            const overlay: decide.Overlay = .{ .keep = less[0..n], .forced = sh.forcedResult() };
            s.overlay = &overlay;
            s.trace.ring = rings[scratch];
            const out = runOnce(s, body, seed, persona, null, leak_check);
            s.overlay = null;
            d.without = if (out.result) |_| .passes else |err| if (err == target and out.finding == finding) .fails else .other;
            if (d.without != .passes) continue;
            if (x.what.told_apart) |best| {
                if (!explain.setting(x.what.decisions[best].class) or explain.setting(d.class)) continue;
            }
            x.what.told_apart = @intCast(i);
            x.passing = s.trace;
            scratch = if (scratch == 1) 2 else 1;
        }
        // Of the three, the one not in a result.
        if (x.what.told_apart == null) x.passing = .init(rings[2]);
        gpa.free(if (x.passing.ring.ptr == rings[1].ptr) rings[2] else rings[1]);
        given = true;
        return true;
    }
};

/// How long a shrink may run (`Options.shrink_seconds_max`), a line on its
/// progress every `progress_s` seconds, and the replay line of the
/// smallest failing run so far for an interrupt to print (`crash.zig`).
const ShrinkBudget = struct {
    print: bool,
    started: i96,
    deadline: ?i96,
    next_progress: i96,
    cut: bool = false,

    const progress_s = 10;

    fn now() i96 {
        return std.Io.Clock.awake.now(std.Options.debug_io).nanoseconds;
    }

    fn start(seconds_max: u32, print: bool) ShrinkBudget {
        const t = now();
        if (print) crash.installInterrupt();
        return .{
            .print = print,
            .started = t,
            .deadline = if (seconds_max == 0) null else t + @as(i96, seconds_max) * std.time.ns_per_s,
            .next_progress = t + progress_s * std.time.ns_per_s,
        };
    }

    fn end(_: *ShrinkBudget) void {
        crash.shrinkDone();
    }

    /// After a candidate: a progress line when one is due; the end of the
    /// shrink when the time is up.
    fn tick(b: *ShrinkBudget, sh: *shrink.Shrinker) void {
        const t = now();
        if (b.deadline) |d| if (t >= d and !b.cut) {
            b.cut = true;
            sh.stop();
        };
        if (b.print and t >= b.next_progress) {
            b.next_progress = t + progress_s * std.time.ns_per_s;
            std.debug.print("tardis: shrinking: {d} runs in {d} s, {d} of {d} decisions kept so far\n", .{ sh.runs, @divTrunc(t - b.started, std.time.ns_per_s), sh.len, sh.before });
        }
    }

    /// The shrink's smallest failing run is what an interrupt prints.
    fn best(b: *const ShrinkBudget, sh: *const shrink.Shrinker, scratch: []u64, scratch_forced: []decide.Forced, persona: Persona, seed: u64) void {
        if (!b.print) return;
        const keep, const forced = sh.best(scratch, scratch_forced);
        var token: [ShrinkReport.token_bytes_max]u8 = undefined;
        var line: [ShrinkReport.token_bytes_max + 256]u8 = undefined;
        const text = if (shrink.formatToken(&token, @tagName(persona), seed, keep, forced)) |t|
            std.fmt.bufPrint(&line, "tardis: replay with:  TARDIS_REPLAY={s} {s}\n\n", .{ t, replayCommand() }) catch return
        else
            std.fmt.bufPrint(&line, "tardis: it keeps {d} decisions, too many for a token; the replay line of the run as found is above\n\n", .{keep.len}) catch return;
        crash.shrinkBest(text);
    }

    /// Before the shrunk run's report: whether the time ran out.
    fn say(b: *const ShrinkBudget, sh: *const shrink.Shrinker) void {
        if (b.print and b.cut) std.debug.print("tardis: shrinking stopped after {d} s (Options.shrink_seconds_max, TARDIS_SHRINK_SECONDS), {d} runs in: the run below is the smallest failing one it had found\n", .{ @divTrunc(now() - b.started, std.time.ns_per_s), sh.runs });
    }
};

/// What warm starts did on the calling thread's simulator
/// (`Options.warm_report`): nothing, with several `workers`, each of which
/// has its own.
pub const WarmReport = struct {
    /// Iterations started from the snapshot instead of running setup.
    restores: u64 = 0,
    /// Setups re-run to compare their result with the snapshot.
    checks: u64 = 0,
    /// Comparisons that differed (warm starts then stop).
    mismatches: u64 = 0,
    /// A snapshot was in use when the campaign ended.
    active: bool = false,
};

/// The runs of a check with several tasks, and whether those tasks came
/// between one another (`Options.interleave_report`). Forked
/// iterations are not counted.
pub const InterleaveReport = struct {
    /// Runs in which the body and at least two other tasks ran (daemons,
    /// `Env.spawnOn`'s and chaos's, are not counted).
    several: u32 = 0,
    /// Those of them in which a task other than the body and the daemons
    /// stopped before its end (it waited, or the simulator switched to another task at
    /// one of its scheduling points) while another ran. When it is 0 and
    /// `several` is not, a check that passes prints a warning.
    interleaved: u32 = 0,
};

/// What a token replay did (`Options.replay_report`).
pub const ReplayReport = struct {
    /// The token failed only with decisions moved (fuzzy replay).
    fuzzy: bool = false,
    /// Decisions moved, and by how many draws.
    moved: u32 = 0,
    shift: i16 = 0,
    /// Runs made, the first one included.
    runs: u32 = 0,
    /// The token that fails on the current code, when one was found.
    token_buf: [ShrinkReport.token_bytes_max]u8 = undefined,
    token_len: usize = 0,

    /// The token that fails on the current code; empty when none was found.
    pub fn token(r: *const ReplayReport) []const u8 {
        return r.token_buf[0..r.token_len];
    }
};

const fuzzy_runs_max = 256;

/// The token passed as written. Resolves each kept key to its task, stream
/// and counter, and re-runs with keys moved by `-delta..delta` draws: all
/// of them, then those of one (stream, task), then that pair's keys from
/// one counter on (an edit in the middle of a task). Returns the error of
/// the first run that fails.
fn fuzzyReplay(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, tok: *const shrink.Token, persona: Persona, anchors: *const decide.Anchors, options: Options, delta: u8, report: *ReplayReport) !void {
    const keys = tok.keep orelse return;
    if (keys.len == 0) return;
    const resolved = try gpa.alloc(?decide.Anchors.Resolved, keys.len);
    defer gpa.free(resolved);
    var any = false;
    for (keys, resolved) |k, *r| {
        r.* = anchors.resolve(k, @as(u32, delta) + 64);
        any = any or r.* != null;
    }
    if (!any) return;
    const keep = try gpa.alloc(u64, keys.len);
    defer gpa.free(keep);
    const forced = try gpa.alloc(decide.Forced, tok.forced.len + keys.len);
    defer gpa.free(forced);
    const base: decide.Overlay = .{ .forced = tok.forced };

    // scope: 0 all keys; 1 one anchor; 2 one anchor from a counter on.
    var scope: u2 = 0;
    while (scope < 3) : (scope += 1) {
        var target: usize = 0;
        const targets = if (scope == 0) 1 else keys.len;
        while (target < targets) : (target += 1) {
            const at = resolved[target] orelse continue;
            if (scope == 1) {
                // Once per anchor: at its first key.
                const first = for (resolved[0..target]) |r| {
                    if (r != null and r.?.anchor == at.anchor) break false;
                } else true;
                if (!first) continue;
            }
            var step: i16 = 1;
            while (step <= delta) : (step += 1) {
                for ([_]i16{ step, -step }) |d| {
                    var forced_len: usize = 0;
                    var moved: u32 = 0;
                    var ok = true;
                    for (keys, resolved, 0..) |k, r, i| {
                        keep[i] = k;
                        const value = base.forcedValue(k);
                        const selected = if (r) |x| switch (scope) {
                            0 => true,
                            1 => x.anchor == at.anchor,
                            else => x.anchor == at.anchor and x.counter >= at.counter,
                        } else false;
                        if (selected) {
                            const x = r.?;
                            const counter = @as(i64, x.counter) + d;
                            if (counter < 0) {
                                ok = false;
                                break;
                            }
                            const a = anchors.slice()[x.anchor];
                            keep[i] = decide.decisionKey(a.stream, a.path, @intCast(counter));
                            // The decision keeps the value it had.
                            forced[forced_len] = .{ .key = keep[i], .value = value orelse decide.splitmix64(a.state ^ k) };
                            forced_len += 1;
                            moved += 1;
                        } else if (value) |v| {
                            forced[forced_len] = .{ .key = k, .value = v };
                            forced_len += 1;
                        }
                    }
                    if (!ok or moved == 0) continue;
                    if (shrink.sortUnique(keep) != keys.len) continue; // a moved key met another
                    std.mem.sort(decide.Forced, forced[0..forced_len], {}, shrink.forcedLess);
                    if (report.runs >= fuzzy_runs_max) return;
                    report.runs += 1;
                    const overlay: decide.Overlay = .{ .keep = keep, .forced = forced[0..forced_len] };
                    s.overlay = &overlay;
                    const out = runOnce(s, body, tok.seed, persona, null, options.leak_check);
                    s.overlay = null;
                    out.result catch |err| {
                        report.fuzzy = true;
                        report.moved = moved;
                        report.shift = d;
                        if (shrink.formatToken(&report.token_buf, tok.persona, tok.seed, keep, forced[0..forced_len])) |t| report.token_len = t.len;
                        if (s.config.report) {
                            std.debug.print("\ntardis: FAILED  replay token, with {d} of its {d} decisions moved by {d} draws (the code draws differently than when the token was made)\ntardis: error.{s}\n", .{ moved, keys.len, d, @errorName(err) });
                            s.trace.dump(32);
                            if (report.token_len > 0) std.debug.print("tardis: the token for this code:  TARDIS_REPLAY={s} {s}\n\n", .{ report.token(), replayCommand() });
                        }
                        return err;
                    };
                }
            }
        }
    }
}

fn replayFuzzyFromEnv(gpa: Allocator) u8 {
    if (!builtin.is_test) return 0;
    const text = std.testing.environ.getAlloc(gpa, "TARDIS_REPLAY_FUZZY") catch return 0;
    defer gpa.free(text);
    return std.fmt.parseInt(u8, std.mem.trim(u8, text, " \t\r\n"), 10) catch 0;
}

/// Runs a replay token (`TARDIS_REPLAY` or `Options.replay`) once.
fn runToken(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, text: []const u8, options: Options) !void {
    var tok = shrink.parseToken(gpa, text) catch {
        if (s.config.report) std.debug.print("tardis: unparsable replay token \"{s}\"\n", .{text});
        return error.BadReplayToken;
    };
    defer tok.deinit(gpa);
    const persona = std.meta.stringToEnum(Persona, tok.persona) orelse return error.BadReplayToken;
    var local_report: ReplayReport = .{};
    const report = options.replay_report orelse &local_report;
    report.* = .{ .runs = 1 };
    const delta = if (options.replay_fuzzy != 0) options.replay_fuzzy else replayFuzzyFromEnv(gpa);
    var anchor_buf: [512]decide.Anchors.Anchor = undefined;
    var anchors = decide.Anchors.init(&anchor_buf);
    const overlay = tok.overlay();
    s.overlay = &overlay;
    s.anchors = if (delta != 0) &anchors else null;
    const out = runOnce(s, body, tok.seed, persona, null, options.leak_check);
    s.overlay = null;
    s.anchors = null;
    out.result catch |err| {
        if (s.config.report) {
            std.debug.print("\ntardis: FAILED  replay token  persona={s}  seed=0x{x:0>16}\ntardis: error.{s}\n", .{ tok.persona, tok.seed, @errorName(err) });
            s.trace.dump(32);
        }
        writeFailureTrace(s, persona, tok.seed, .{ .err = err, .token = text }, s.config.report);
        return err;
    };
    if (delta != 0) try fuzzyReplay(gpa, s, body, &tok, persona, &anchors, options, delta, report);
}

/// `TARDIS_ONLY`: a check called from a test whose name does not contain
/// this text is skipped (`error.SkipZigTest`), so a replay (`TARDIS_SEED`,
/// `TARDIS_REPLAY`) reaches only the check it was made for. Test builds
/// only. The test is found by walking the stack and naming its frames from
/// the debug information; where that cannot be done the check runs, and a
/// line says so once.
fn skippedByOnly(gpa: Allocator) bool {
    if (!builtin.is_test) return false;
    const text = std.testing.environ.getAlloc(gpa, "TARDIS_ONLY") catch return false;
    defer gpa.free(text);
    return skippedFor(std.mem.trim(u8, text, " \t\r\n"));
}

/// Whether a check called here is skipped for `TARDIS_ONLY=want`.
fn skippedFor(want: []const u8) bool {
    if (want.len == 0) return false;
    const name = callingTest() orelse {
        if (!only_warned.swap(true, .monotonic)) std.debug.print("tardis: TARDIS_ONLY is set, and a check was called where no test's frame could be found on the stack (no debug information to name the frames, or a thread the test started): it runs, and so does any other such check\n", .{});
        return false;
    };
    return std.mem.indexOf(u8, name, want) == null;
}

test "TARDIS_ONLY: the calling test is found by name, and only a check of a test whose name holds the text runs" {
    const name = callingTest() orelse return error.SkipZigTest;
    try std.testing.expect(std.mem.endsWith(u8, name, "test.TARDIS_ONLY: the calling test is found by name, and only a check of a test whose name holds the text runs"));
    try std.testing.expect(!skippedFor("the calling test is found"));
    try std.testing.expect(!skippedFor(""));
    try std.testing.expect(skippedFor("a name no test has"));
    // From a helper the test calls, too.
    try std.testing.expect(!onlyHelper("TARDIS_ONLY: the calling"));
}

noinline fn onlyHelper(want: []const u8) bool {
    return skippedFor(want);
}

// Two tests of one short name (`test.TARDIS_ONLY twin`), as two files may
// have, and one whose short name ends another's (`test.only-probe` ends
// `test.TARDIS_ONLY latest.only-probe`): each is told for itself.
test "TARDIS_ONLY twin" {
    const name = callingTest() orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings("root.test.TARDIS_ONLY twin", name);
}

const OnlyTwin = struct {
    test "TARDIS_ONLY twin" {
        const name = callingTest() orelse return error.SkipZigTest;
        try std.testing.expectEqualStrings("root.OnlyTwin.test.TARDIS_ONLY twin", name);
    }
};

comptime {
    if (builtin.is_test) _ = OnlyTwin;
}

test "TARDIS_ONLY latest.only-probe" {
    const name = callingTest() orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings("root.test.TARDIS_ONLY latest.only-probe", name);
}

test "only-probe" {
    const name = callingTest() orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings("root.test.only-probe", name);
}

var only_warned: std.atomic.Value(bool) = .init(false);

/// The full name (`builtin.test_functions`) of the test whose code is on
/// the stack, the innermost one; null where none is found.
///
/// A frame is a test's when the test whose code begins nearest below the
/// frame's address is the function the debug information names there. The
/// name alone would not do: it is the test's short name (`test.<name>`),
/// which tests of two files may share, and which may end another's
/// (`test.latest.foo` and `test.foo`); the address alone would not either,
/// since any function placed after a test's code is nearest to that test.
fn callingTest() ?[]const u8 {
    if (!builtin.is_test or std.debug.SelfInfo == void) return null;
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing) return null;
    var addresses: [64]usize = undefined;
    const stack = std.debug.captureCurrentStackTrace(.{}, &addresses);
    const info = std.debug.getSelfDebugInfo() catch return null;
    // As `callerName` symbolizes.
    const dio = std.Options.debug_io;
    const prev = dio.swapCancelProtection(.blocked);
    defer _ = dio.swapCancelProtection(prev);
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const symbol_allocator = std.debug.getDebugInfoAllocator();
    for (stack.return_addresses) |address| {
        if (address == 0) continue;
        const at = address - 1;
        var nearest: ?[]const u8 = null;
        var nearest_entry: usize = 0;
        for (builtin.test_functions) |t| {
            const entry = @intFromPtr(t.func);
            if (entry <= at and entry >= nearest_entry) {
                nearest = t.name;
                nearest_entry = entry;
            }
        }
        const full = nearest orelse continue;
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        defer symbols.deinit(symbol_allocator);
        info.getSymbols(dio, symbol_allocator, arena.allocator(), at, false, &symbols) catch continue;
        for (symbols.items) |sym| {
            const n = sym.name orelse continue;
            if (n.len == 0) continue;
            // `test.<name>` (or `decltest.<name>`) at the end of the full
            // name, after its namespace.
            if (std.mem.eql(u8, full, n)) return full;
            if (std.mem.endsWith(u8, full, n) and full[full.len - n.len - 1] == '.') return full;
        }
    }
    return null;
}

fn replayTokenFromEnv(gpa: Allocator) ?[]u8 {
    if (!builtin.is_test) return null;
    return std.testing.environ.getAlloc(gpa, "TARDIS_REPLAY") catch null;
}

// ===========================================================================
// What a campaign keeps for the next one (plan3.md E4)

/// A check's corpus file (`Options.corpus_dir`, `search/persist.zig`).
const Keeping = struct {
    kept: persist.Kept,
    io: std.Io,
    dir: []u8,
    /// `dir` and the file's name.
    path: []u8,
    report: bool,
    /// `Options.resume_campaign`: this campaign's `progressKey`, the
    /// iteration it is at, and when it last saved its progress.
    resuming: bool = false,
    key: u64 = 0,
    at: u32 = 0,
    end: u32 = 0,
    saved_ns: i96 = 0,

    /// Null when nothing is to be kept (no directory, or no `std.Io` for
    /// it outside tests). A file that cannot be read or decoded gives an
    /// empty corpus, and is replaced at the end.
    fn open(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, caller: usize) ?Keeping {
        const io = options.corpus_io orelse (if (builtin.is_test) std.testing.io else return null);
        const dir: []u8 = if (options.corpus_dir) |d| (gpa.dupe(u8, d) catch return null) else blk: {
            if (!builtin.is_test) return null;
            const text = std.testing.environ.getAlloc(gpa, "TARDIS_CORPUS_DIR") catch return null;
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            if (trimmed.len == 0) {
                gpa.free(text);
                return null;
            }
            const d = gpa.dupe(u8, trimmed) catch {
                gpa.free(text);
                return null;
            };
            gpa.free(text);
            break :blk d;
        };
        const name = corpusName(gpa, body, options, caller) catch {
            gpa.free(dir);
            return null;
        };
        defer gpa.free(name);
        const path = std.fs.path.join(gpa, &.{ dir, name }) catch {
            gpa.free(dir);
            return null;
        };
        var k: Keeping = .{ .kept = .{}, .io = io, .dir = dir, .path = path, .report = options.report, .resuming = options.resume_campaign, .key = progressKey(options), .end = options.iterations };
        if (std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 << 20))) |bytes| {
            defer gpa.free(bytes);
            if (persist.decode(gpa, bytes)) |kept| {
                k.kept = kept;
                if (k.report) std.debug.print("tardis: corpus {s}: {d} entries and {d} failed runs kept from earlier campaigns\n", .{ path, kept.entries.items.len, kept.failures_len });
            } else |err| if (err == error.OutOfMemory) {
                return k.unread(gpa);
            } else if (k.report) std.debug.print("tardis: corpus {s} does not decode (another version, or damaged): starting empty\n", .{path});
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory => return k.unread(gpa),
            else => if (k.report) std.debug.print("tardis: cannot read corpus {s} ({s}): starting empty\n", .{ path, @errorName(err) }),
        }
        return k;
    }

    /// There may be a good file, which an empty one must not replace: this
    /// campaign keeps nothing.
    fn unread(k: *Keeping, gpa: Allocator) ?Keeping {
        std.debug.print("tardis: out of memory reading corpus {s}: this campaign neither uses nor changes it\n", .{k.path});
        k.close(gpa);
        return null;
    }

    /// Where this campaign begins: the kept progress of the same campaign,
    /// or 0.
    fn start(k: *Keeping, options: Options) u32 {
        if (!k.resuming) return 0;
        k.saved_ns = std.Io.Clock.awake.now(k.io).nanoseconds;
        const p = k.kept.progress orelse return 0;
        if (p.key != k.key or p.next == 0) return 0;
        if (p.next >= options.iterations) {
            if (k.report) std.debug.print("tardis: the campaign kept in {s} ran to its end before: nothing left to resume (another salt, or resume_campaign off, runs it again)\n", .{k.path});
            return options.iterations;
        }
        if (k.report) std.debug.print("tardis: resuming the campaign kept in {s} at iteration {d} of {d}\n", .{ k.path, p.next, options.iterations });
        return p.next;
    }

    /// Iteration `next` is the first not yet run: saved if the last save
    /// was `resume_save_ns` ago, with the guided corpus as it is and the
    /// failures `keep_going` has found so far (which a campaign resumed
    /// past them would not run again).
    fn tick(k: *Keeping, gpa: Allocator, s: *const Sim, next: u32, guided: ?*Guided, options: Options) void {
        k.at = next;
        if (!k.resuming) return;
        const now = std.Io.Clock.awake.now(k.io).nanoseconds;
        if (now - k.saved_ns < options.resume_save_ns) return;
        k.saved_ns = now;
        k.kept.progress = .{ .key = k.key, .next = next };
        for (s.reported[0..s.reported_len]) |r| k.kept.addFailure(r);
        if (guided) |g| k.kept.fromCorpus(gpa, &g.corpus, g.seen, options.personas) catch {};
        k.save(gpa);
    }

    /// The campaign has stopped: at its end (`ok`: nothing is left of it
    /// to resume), or before it, at `k.at`.
    fn finish(k: *Keeping, ok: bool) void {
        if (!k.resuming) return;
        k.kept.progress = .{ .key = k.key, .next = if (ok) k.end else @min(k.at, k.end) };
    }

    fn close(k: *Keeping, gpa: Allocator) void {
        k.kept.deinit(gpa);
        gpa.free(k.path);
        gpa.free(k.dir);
        k.* = undefined;
    }

    /// Writes the file whole beside its final name, then renames it into
    /// place, so a campaign stopped while saving leaves the last version.
    fn save(k: *Keeping, gpa: Allocator) void {
        const bytes = persist.encode(gpa, &k.kept) catch {
            std.debug.print("tardis: out of memory saving corpus {s}\n", .{k.path});
            return;
        };
        defer gpa.free(bytes);
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(k.io, k.dir) catch |err| {
            std.debug.print("tardis: cannot create corpus directory {s} ({s})\n", .{ k.dir, @errorName(err) });
            return;
        };
        // Unique to this process and save: test binaries run at once.
        // Two processes saving different contents cannot pick the same
        // name; the same contents may, harmlessly.
        const tmp = std.fmt.allocPrint(gpa, "{s}.{x}.tmp", .{ k.path, std.hash.Wyhash.hash(@intFromPtr(bytes.ptr) ^ @intFromPtr(k), bytes) }) catch return;
        defer gpa.free(tmp);
        cwd.writeFile(k.io, .{ .sub_path = tmp, .data = bytes }) catch |err| {
            std.debug.print("tardis: cannot write corpus {s} ({s})\n", .{ tmp, @errorName(err) });
            cwd.deleteFile(k.io, tmp) catch {};
            return;
        };
        std.Io.Dir.rename(cwd, tmp, cwd, k.path, k.io) catch |err| {
            std.debug.print("tardis: cannot replace corpus {s} ({s})\n", .{ k.path, @errorName(err) });
            cwd.deleteFile(k.io, tmp) catch {};
        };
    }
};

/// What makes two campaigns the same one for `resume_campaign`: their
/// seeds (salt included), iterations (scale included), personas and
/// exploration.
fn progressKey(options: Options) u64 {
    var h = std.hash.Wyhash.init(0x7E5E_5E5E);
    h.update(std.mem.asBytes(&options.campaign_seed));
    h.update(std.mem.asBytes(&options.iterations));
    h.update(@tagName(options.explore));
    for (options.personas) |p| {
        h.update(@tagName(p));
        h.update(&.{0});
    }
    return h.final();
}

test "a corpus file that memory was too short to read is not taken for an empty one" {
    const T = struct {
        fn body(_: *Env) !void {}
    };
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [64]u8 = undefined;
    const o: Options = .{ .corpus_dir = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}", .{tmp.sub_path}), .corpus_name = "k", .report = false };
    {
        var k = Keeping.open(gpa, T.body, o, 0).?;
        defer k.close(gpa);
        k.kept.directed = .{ .program = 7, .fresh = 11 };
        try k.kept.directed.?.runs.append(gpa, .{ .persona = .linux_ext4, .seed = 5, .iteration = 2 });
        try k.kept.directed.?.ran.append(gpa, 3);
        k.save(gpa);
    }
    var short: u32 = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        var k = Keeping.open(failing.allocator(), T.body, o, 0) orelse {
            short += 1;
            continue;
        };
        defer k.close(failing.allocator());
        try std.testing.expectEqual(11, k.kept.directed.?.fresh);
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(short >= 4);
}

fn BodyName(comptime body: fn (*Env) anyerror!void) type {
    return struct {
        const f = body;
    };
}

/// The name of `body` as the compiler gives it ("body", not its namespace).
fn bodyName(comptime body: fn (*Env) anyerror!void) []const u8 {
    const full = @typeName(BodyName(body));
    const start = comptime if (std.mem.indexOf(u8, full, "function '")) |i| i + "function '".len else 0;
    const end = comptime std.mem.indexOfScalarPos(u8, full, start, '\'') orelse full.len;
    return full[start..end];
}

/// The name of the function that contains `address`, from the program's
/// own debug info; null without it.
fn callerName(address: usize, buf: []u8) ?[]const u8 {
    if (std.debug.SelfInfo == void or address == 0) return null else {
        const si = std.debug.getSelfDebugInfo() catch return null;
        // Symbolized as `sec/edges.zig` does, the way `std.debug` symbolizes
        // a stack trace: with the caller's I/O and allocator `getSymbols`
        // hangs on Linux (Zig 0.17; found in WSL, revision 82).
        const dio = std.Options.debug_io;
        const prev = dio.swapCancelProtection(.blocked);
        defer _ = dio.swapCancelProtection(prev);
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const symbol_allocator = std.debug.getDebugInfoAllocator();
        var symbols: std.ArrayList(std.debug.Symbol) = .empty;
        defer symbols.deinit(symbol_allocator);
        si.getSymbols(dio, symbol_allocator, arena.allocator(), address - 1, false, &symbols) catch return null;
        for (symbols.items) |sym| {
            const n = sym.name orelse continue;
            if (n.len == 0) continue;
            const len = @min(n.len, buf.len);
            @memcpy(buf[0..len], n[0..len]);
            return buf[0..len];
        }
        return null;
    }
}

/// `Options.corpus_name`, or the test's (else the body's) name and a hash
/// of the options that shape the runs.
fn corpusName(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, caller: usize) ![]u8 {
    if (options.corpus_name) |n| return gpa.dupe(u8, n);
    var buf: [256]u8 = undefined;
    const who = callerName(caller, &buf) orelse bodyName(body);
    var h: std.hash.Wyhash = .init(0x7A2D_C0);
    h.update(who);
    h.update(bodyName(body));
    for (options.personas) |p| {
        h.update(&.{0});
        h.update(@tagName(p));
    }
    h.update(&.{ 1, options.nodes });
    h.update(@tagName(options.mode));
    h.update(std.mem.asBytes(&options.workers));
    var safe: [64]u8 = undefined;
    const n = @min(who.len, safe.len);
    for (who[0..n], safe[0..n]) |c, *out| out.* = if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.') c else '_';
    return std.fmt.allocPrint(gpa, "{s}-{x:0>8}.corpus", .{ safe[0..n], @as(u32, @truncate(h.final())) });
}

/// Runs the failed runs the corpus kept, before the campaign's own: one
/// that fails again fails the check as a campaign failure does; one that
/// passes now is dropped.
fn runKept(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, k: *Keeping) !void {
    var i: usize = 0;
    while (i < k.kept.failures_len) {
        const f = k.kept.failures[i];
        if (std.mem.indexOfScalar(Persona, options.personas, f.persona) == null) {
            i += 1;
            continue;
        }
        const forced = f.forcedSlice();
        const overlay: decide.Overlay = .{ .forced = forced };
        s.overlay = if (forced.len > 0) &overlay else null;
        const out = runOnce(s, body, f.seed, f.persona, null, options.leak_check);
        s.overlay = null;
        out.result catch |err| {
            if (options.keep_going) |log| {
                logFailure(gpa, s, body, log, 0, f.seed, f.persona, forced, err, options);
                i += 1;
                continue;
            }
            if (s.config.report) std.debug.print("\ntardis: a run that failed in an earlier campaign (kept in {s}) fails again\n", .{k.path});
            reportFailure(s, err, 0, 1, f.seed, f.persona, forced);
            shrinkAndReport(gpa, s, body, f.seed, f.persona, forced, err, options);
            return err;
        };
        if (s.config.report) std.debug.print("tardis: a run that failed in an earlier campaign passes now; dropped from {s}\n", .{k.path});
        k.kept.removeFailure(i);
    }
}

// ===========================================================================
// Guided exploration (M3)

/// `Options.explore`: where an iteration's decisions come from.
pub const Explore = enum {
    /// Every iteration uses a fresh seed.
    random,
    /// Runs that reach new coverage join a corpus; half the iterations
    /// mutate a corpus entry instead of using a fresh seed (see explore.zig).
    guided,
    /// Each operation's site (its kind, node, and path, or peer node or
    /// port for a network operation) with each outcome is a target. A fault the simulator drew inside an operation
    /// and did not take is an open target, and a later iteration replays
    /// that run with the fault taken; the faults the code then meets while
    /// it handles that one are targets too, a level deeper each time. An
    /// iteration with no open target left starts from a fresh seed; a run
    /// that failed offers no targets; a run forces at most 16 keys. Where
    /// an armed crash (`Env.crashAt`) that draws when it comes could have
    /// come is a target too, with each thing it can leave
    /// (`CrashSurvival`; revision 200), and so are the edges of the code in
    /// `Options.edge_scope` (revision 202). One
    /// worker, no fork, no warm start. With a corpus directory
    /// (`Options.corpus_dir`) the runs that brought something new are kept
    /// and made first by the next campaign, beside its iterations, which
    /// then goes on from there (revision 222): its fresh runs have the
    /// iterations after the last campaign's, so `env.iteration` can be
    /// past `Options.iterations`. The targets
    /// are printed at the end, and given in `Options.targets_report`
    /// (revision 197). Only what the fault rates in `Options.faults` and
    /// the test's own rules can draw is reached this way: a rate of 0
    /// draws nothing. Experimental (docs/stability.md).
    directed,
    /// When a run is the first to reach something, later runs go on from
    /// there: they make the same draws up to that moment and fresh ones
    /// after it, so that what is rare to reach is reached once (revision
    /// 224; `search/branch.zig`). Places are the points the test names
    /// (`Env.cover`, and a `sometimes` that holds) and, for an eighth of
    /// the runs, any new pair of events. An eighth starts from fresh
    /// seeds; half do when the test names none. At most 16 branches lead
    /// to a place. `env.iteration` and `env.seed` are those of the run it
    /// branched from, and a failure is reported under that iteration. A
    /// place nothing is drawn after, or in `setup`, is none. One worker, no
    /// fork, hardly ever a warm start; nothing but failures is kept in a
    /// corpus directory, so `resume_campaign` begins anew. Experimental
    /// (docs/stability.md).
    branching,
};

/// What else `explore = .directed` goes for (`Options.directed`, revision
/// 222). Experimental (docs/stability.md).
pub const DirectedOptions = struct {
    /// Two faults in one run, a crash and a fault before or after it, and a
    /// fault near each edge of the code in `Options.edge_scope`: also where
    /// each was reached alone. There are many more of these: give the check
    /// some thousand iterations.
    pairs: bool = false,
    /// A site is also told by the line of the code under test that made the
    /// call, so that two calls which do the same to the same file are two,
    /// and the report names it. Needs debug info; the stack of every
    /// operation is walked.
    lines: bool = false,
};

/// Filled by `check` when `explore` is `.guided` or `.branching` (for tests
/// and tooling).
pub const ExploreReport = struct {
    corpus: usize = 0,
    /// Coverage bits set by the whole campaign.
    features: u32 = 0,
    mutated_runs: u32 = 0,
    /// `.branching`: the places known, those of them the test named, and the
    /// runs that went on from one.
    places: u32 = 0,
    places_named: u32 = 0,
    branched_runs: u32 = 0,
    /// Comparison constants the security layer reported (§7.1 of plan2.md).
    tokens: u32 = 0,
    /// Iteration (0-based) at which the campaign failed, if it did.
    failed_at: ?u32 = null,
};

/// `Options.explore = .directed`: the targets, with the logs a run fills.
const Targets = struct {
    directed: directed.Directed,
    draws: []decide.Domain,
    ops: []directed.Op,
    crashes: []directed.CrashPoint,
    edges: ?*edges_mod.Edges,
    measured: edges_mod.Measured,
    places: ?*places_mod.Places,
    /// The iteration the campaign's first is, and the first it did not
    /// come to: a campaign goes on where the one before stopped.
    fresh: u32 = 0,
    fresh_next: u32 = 0,
    program: u64 = 0,

    const draws_max = 1 << 16;
    const ops_max = 1 << 14;
    const crashes_max = 1 << 12;

    fn init(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, keep: ?*Keeping) !Targets {
        var d: directed.Directed = try .init(gpa, options.personas.len);
        var given = false;
        errdefer if (!given) d.deinit();
        d.pairs = options.directed.pairs;
        var places: ?*places_mod.Places = null;
        if (options.directed.lines) {
            places = try gpa.create(places_mod.Places);
            errdefer gpa.destroy(places.?);
            places.?.* = try .init(gpa);
        }
        errdefer if (places) |p| {
            p.deinit();
            gpa.destroy(p);
        };
        d.places = places;
        const draws = try gpa.alloc(decide.Domain, draws_max);
        errdefer gpa.free(draws);
        const ops = try gpa.alloc(directed.Op, ops_max);
        errdefer gpa.free(ops);
        const crashes = try gpa.alloc(directed.CrashPoint, crashes_max);
        errdefer gpa.free(crashes);
        var measured: edges_mod.Measured = undefined;
        var found = try edges_mod.Edges.init(gpa, options.edge_scope, options.personas.len, &measured);
        var edges: ?*edges_mod.Edges = null;
        if (found) |*f| {
            errdefer f.deinit(gpa);
            // Where the counters' watch and the flips are does not change.
            edges = try gpa.create(edges_mod.Edges);
            edges.?.* = f.*;
            d.frontier = &edges.?.frontier;
        }
        errdefer if (edges) |e| {
            e.deinit(gpa);
            gpa.destroy(e);
        };
        var t: Targets = .{ .directed = d, .draws = draws, .ops = ops, .crashes = crashes, .edges = edges, .measured = measured, .places = places };
        given = true;
        errdefer t.directed.deinit();
        t.directed.setPersonas(options.personas);
        if (keep) |k| {
            t.program = stateKey(programHash(k.io), body, options);
            if (k.kept.directed) |*x| t.fresh = try t.directed.load(x, options.personas, t.program, options.campaign_seed);
            t.fresh_next = t.fresh;
        }
        return t;
    }

    /// Hands what it found to `keep` (saved by `checkOn`).
    fn handOver(t: *Targets, gpa: Allocator, options: Options, keep: ?*Keeping) void {
        const k = keep orelse return;
        const old: ?*const persist.Directed = if (k.kept.directed) |*x| x else null;
        const now = t.directed.store(old, options.personas, t.program, options.campaign_seed, t.fresh_next) catch {
            std.debug.print("tardis: out of memory keeping the targets; the corpus file keeps the last ones\n", .{});
            return;
        };
        if (k.kept.directed) |*x| x.deinit(gpa);
        k.kept.directed = now;
    }

    fn deinit(t: *Targets, gpa: Allocator) void {
        if (t.places) |p| {
            p.deinit();
            gpa.destroy(p);
        }
        if (t.edges) |e| {
            e.deinit(gpa);
            gpa.destroy(e);
        }
        gpa.free(t.crashes);
        gpa.free(t.ops);
        gpa.free(t.draws);
        t.directed.deinit();
    }

    fn report(t: *const Targets, s: *Sim, options: Options) void {
        if (options.targets_report == null and !s.config.report) return;
        var local: TargetsReport = undefined;
        const r = options.targets_report orelse &local;
        t.directed.fill(r, s.call_recorder.?, options.personas);
        r.edges.measured = t.measured;
        if (t.edges) |e| e.fill(&r.edges);
        if (!s.config.report) return;
        var out: std.Io.Writer.Allocating = .init(s.gpa);
        defer out.deinit();
        r.write(&out.writer) catch return;
        std.debug.print("{s}", .{out.written()});
    }
};

/// What makes the state of two directed campaigns the same: the program,
/// the check's body, and every option that shapes a run or says what is a
/// target. Not the personas: a run is told by its own. 0 when the program's file cannot be read.
fn stateKey(program: u64, comptime body: fn (*Env) anyerror!void, options: Options) u64 {
    if (program == 0) return 0;
    var h: std.hash.Wyhash = .init(program);
    h.update(@typeName(BodyName(body)));
    // Which runs a campaign makes, and what it says and keeps of them, not
    // what a run does; and memory the runs themselves change.
    const besides = [_][]const u8{
        "seed",                    "campaign_seed",        "iterations",         "report",               "shrink",
        "shrink_runs_max",         "explain",              "shrink_seconds_max", "shrink_decisions_max", "replay_fuzzy",
        "corpus_max",              "resume_campaign",      "resume_save_ns",     "workers",              "epoch_iterations",
        "determinism_check_every", "targets_report",       "shrink_report",      "explore_report",       "replay_report",
        "warm_report",             "interleave_report",    "keep_going",         "record_calls",         "regressions",
        "trace_dir",               "corpus_dir",           "corpus_name",        "corpus_io",            "replay",
        "task_locals",             "task_locals_resolved", "personas",           "security",
    };
    @setEvalBranchQuota(100_000);
    inline for (@typeInfo(Options).@"struct".field_names) |name| {
        const skip = comptime for (besides) |x| {
            if (std.mem.eql(u8, x, name)) break true;
        } else false;
        if (!skip) hashOption(&h, @field(options, name));
    }
    // What `setup` draws.
    if (options.setup != null) hashOption(&h, options.campaign_seed);
    if (options.security) |x| for (x.params, 0..) |p, i| {
        if (x.addresses >> @intCast(i) & 1 == 0) hashOption(&h, p);
    };
    return @max(h.final(), 1);
}

/// An option's values: plain ones, those of slices, and which function a
/// pointer to one is, by its place in the program. What a pointer to data
/// leads to is not looked at.
fn hashOption(h: *std.hash.Wyhash, v: anytype) void {
    switch (@typeInfo(@TypeOf(v))) {
        .int, .bool, .float, .@"enum" => h.update(std.mem.asBytes(&v)),
        .optional => if (v) |x| {
            h.update(&.{1});
            hashOption(h, x);
        } else h.update(&.{0}),
        .array => for (v) |x| hashOption(h, x),
        .@"struct" => |s| inline for (s.field_names) |name| hashOption(h, @field(v, name)),
        .@"union" => |u| if (u.tag_type != null) switch (v) {
            inline else => |x, tag| {
                h.update(@tagName(tag));
                hashOption(h, x);
            },
        },
        .pointer => |p| if (p.size == .slice) {
            h.update(std.mem.asBytes(&v.len));
            for (v) |x| hashOption(h, x);
        } else if (@typeInfo(p.child) == .@"fn") {
            h.update(std.mem.asBytes(&(@intFromPtr(v) -% @intFromPtr(&programHash))));
        },
        else => {},
    }
}

test "the state of a directed campaign is of one program, body and options" {
    const T = struct {
        fn a(_: *Env) !void {}
        fn b(_: *Env) !void {
            return error.B;
        }
        fn setup(_: *Env) !void {}
    };
    const o: Options = .{ .faults = .{ .io_error_ppm = 5 }, .net = .{ .links = &.{.{ .shape = .{ .bytes_per_s = 100 } }} } };
    const key = stateKey(1, T.a, o);
    try std.testing.expectEqual(0, stateKey(0, T.a, o));
    try std.testing.expect(key != stateKey(2, T.a, o));
    try std.testing.expect(key != stateKey(1, T.b, o));
    // What shapes a run, a slice's contents and functions included.
    var other: [12]Options = @splat(o);
    other[0].faults.io_error_ppm = 6;
    other[1].net.links = &.{.{ .shape = .{ .bytes_per_s = 200 } }};
    other[2].setup = T.setup;
    other[3].directed.pairs = true;
    other[4].trap_syscalls = false;
    other[5].trap_syscalls = true;
    other[6].limits.fiber_stack_bytes += 4096;
    other[7].swarm = !o.swarm;
    other[8].edge_scope = &.{.{ .file = "a" }};
    other[9].chaos = .{};
    other[10].setup = T.setup;
    other[10].campaign_seed = 1;
    other[11].security = .{ .provider = undefined, .params = @splat(1), .addresses = 2 };
    for (other, 0..) |x, i| {
        const k = stateKey(1, T.a, x);
        try std.testing.expect(k != key);
        for (other[0..i]) |y| try std.testing.expect(k != stateKey(1, T.a, y));
    }
    // What does not.
    var same = o;
    var report: TargetsReport = .{};
    var log: FailureLog = .{};
    same.targets_report = &report;
    same.keep_going = &log;
    same.iterations = 9;
    same.corpus_dir = "x";
    same.personas = &.{.macos_apfs};
    try std.testing.expectEqual(key, stateKey(1, T.a, same));
    // Where the security layer's report is, is not either.
    var at = other[11];
    at.security.?.params[1] = 77;
    try std.testing.expectEqual(stateKey(1, T.a, other[11]), stateKey(1, T.a, at));
    try std.testing.expect(programHash(std.testing.io) != 0);
    // The file is read once: what is known is what the next one gets.
    const real = program_hash.swap(4711, .monotonic);
    defer program_hash.store(real, .monotonic);
    try std.testing.expectEqual(hashProgram(std.testing.io), real);
    try std.testing.expectEqual(4711, programHash(std.testing.io));
}

var program_hash: std.atomic.Value(u64) = .init(0);

/// A hash of this program's file; 0 when it cannot be read. The file is
/// read once in a process: with its debug information it can be hundreds of
/// megabytes, and a test may make many campaigns.
fn programHash(io: std.Io) u64 {
    const known = program_hash.load(.monotonic);
    if (known != 0) return known;
    const h = hashProgram(io);
    program_hash.store(h, .monotonic);
    return h;
}

fn hashProgram(io: std.Io) u64 {
    const file = std.process.openExecutable(io, .{}) catch return 0;
    defer file.close(io);
    var h: std.hash.Wyhash = .init(0x7E5E_0222);
    const buf = std.heap.page_allocator.alloc(u8, 1 << 20) catch return 0;
    defer std.heap.page_allocator.free(buf);
    var at: u64 = 0;
    while (true) {
        const n = file.readPositionalAll(io, buf, at) catch return 0;
        h.update(buf[0..n]);
        at += n;
        if (n < buf.len) break;
    }
    return h.final() | 1;
}

const Guided = struct {
    corpus: explore.Corpus,
    seen: *[explore.map_words]u64,
    run: *[explore.map_words]u64,
    rec_buf: []u64,
    mutated: u32,

    fn init(gpa: Allocator, options: Options, keep: ?*Keeping) !Guided {
        var corpus = try explore.Corpus.init(gpa, options.corpus_max, options.campaign_seed);
        errdefer corpus.deinit(gpa);
        const seen = try gpa.create([explore.map_words]u64);
        errdefer gpa.destroy(seen);
        const run = try gpa.create([explore.map_words]u64);
        errdefer gpa.destroy(run);
        @memset(seen, 0);
        if (keep) |k| k.kept.intoCorpus(&corpus, seen, options.personas);
        return .{ .corpus = corpus, .seen = seen, .run = run, .rec_buf = try gpa.alloc(u64, 4096), .mutated = 0 };
    }

    /// Hands the corpus to `keep` (saved by `checkOn`), then frees it.
    fn deinit(g: *Guided, gpa: Allocator, options: Options, keep: ?*Keeping) void {
        if (keep) |k| k.kept.fromCorpus(gpa, &g.corpus, g.seen, options.personas) catch
            std.debug.print("tardis: out of memory keeping the corpus; its file keeps the last one\n", .{});
        gpa.free(g.rec_buf);
        gpa.destroy(g.run);
        gpa.destroy(g.seen);
        g.corpus.deinit(gpa);
    }

    fn report(g: *const Guided, options: Options, failed_at: ?u32) void {
        const r = options.explore_report orelse return;
        r.* = .{
            .corpus = g.corpus.len,
            .features = (explore.Map{ .words = g.seen }).count(),
            .mutated_runs = g.mutated,
            .tokens = g.corpus.tokens_len,
            .failed_at = failed_at,
        };
    }
};

/// Runs `body` across `options.iterations` seeds for each persona.
pub fn check(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options) !void {
    const caller = @returnAddress();
    if (skippedByOnly(gpa)) return error.SkipZigTest;
    var o = options;
    campaignFromEnv(gpa, &o);
    if (o.full_speed or fullSpeedFromEnv()) _ = hostspeed.ask();
    // Found here, on the thread that named them, for every worker.
    var task_local_ranges: [tasktls.ranges_max]tasktls.Range = undefined;
    const tl_ranges = try tasktls.ranges(o.task_locals, &task_local_ranges);
    const tl_home = try gpa.alloc(u8, tasktls.length(tl_ranges));
    defer gpa.free(tl_home);
    tasktls.snapshot(tl_ranges, tl_home);
    o.task_locals_resolved = .{ .ranges = tl_ranges, .home = tl_home };
    if (o.mode == .syscalls) {
        if (!syscalls.available()) return error.SyscallModeUnsupported;
        // A forked child is not trapped.
        o.fork = false;
    }
    // Recorded on one simulator, every run from its start.
    const record_path = o.record_calls orelse recordCallsFromEnv();
    // Directed exploration's sites are the recorder's groups.
    const recorder: ?*rules.Recorder = if (record_path != null or o.explore == .directed) try gpa.create(rules.Recorder) else null;
    defer if (recorder) |r| gpa.destroy(r);
    if (recorder) |r| {
        r.* = .{ .directed = o.explore == .directed };
        o.workers = 1;
        o.fork = false;
        o.warm_restore = false;
    }
    var config = simConfig(o);
    config.trace_caller = caller;
    const s = try Sim.create(gpa, config);
    defer s.destroy();
    s.call_recorder = recorder;
    applySetup(s, o);
    // The shrunk token, for a security layer's emitter (seam 4).
    var shrunk: ShrinkReport = .{};
    if (o.shrink_report == null) o.shrink_report = &shrunk;
    const result = checkOn(gpa, s, body, o, caller);
    if (record_path) |p| writeRecordedCalls(gpa, s, recorder.?, p);
    if (options.interleave_report) |r| r.* = .{ .several = s.runs_several, .interleaved = s.runs_interleaved };
    if (options.warm_report) |r| r.* = .{
        .restores = s.warm.restores,
        .checks = s.warm.checks,
        .mismatches = s.warm.mismatches,
        .active = s.warm.active(),
    };
    if (s.sec != null) {
        const failed = if (result) |_| false else |_| true;
        const token: []const u8 = if (!failed) "" else if (options.keep_going) |log|
            (if (log.len > 0) log.entries[0].token() else "")
        else if (o.shrink_report.?.shrunk) o.shrink_report.?.token() else "";
        s.secCampaignEnd(&.{
            .err = if (result) |_| null else |err| err,
            .caller = caller,
            .token = token,
            .iterations = options.iterations,
        });
    }
    return result;
}

/// What `strength` leaves out. Experimental (docs/stability.md).
pub const OmitKind = omit.Kind;
/// A place `strength` found. Experimental (docs/stability.md).
pub const OmitSite = omit.Site;

/// Experimental (docs/stability.md).
pub const StrengthOptions = struct {
    /// What is left out. Two have to be asked for, since without them
    /// programs often end the process: `.write` (what was never written is
    /// read back) and `.mutex` (a lock of `tardis.sync`; a
    /// `std.Io.Condition` given the inner mutex of one its task does not
    /// hold fails an assertion).
    kinds: std.EnumSet(OmitKind) = .initMany(&.{ .sync, .set_length, .delete, .rename, .file_lock }),
    /// Omissions that make the code under test end the process, as the
    /// message of such an end names them ("the sync of /db"): not tried,
    /// and counted as noticed (`error.EndsTheProcess`).
    ends_process: []const []const u8 = &.{},
    /// A place called more than once in a run, whose loss altogether is
    /// noticed, is also left out one call at a time: the first so many.
    nth_max: u32 = 4,
    /// Print what was not noticed.
    report: bool = true,
};

/// What `strength` found; `deinit` frees it. Experimental
/// (docs/stability.md).
pub const Strength = struct {
    gpa: Allocator,
    entries: []Entry,
    /// Calls that had no place in the table (it holds 256), or no path.
    dropped: u64,

    /// One thing left out, and what came of it.
    pub const Entry = struct {
        site: OmitSite,
        /// Which call of it in a run was left out, from 0; null: all.
        nth: ?u32,
        /// How the check failed without it; null: it passed.
        err: ?anyerror,

        /// Whether some run failed without it.
        pub fn noticed(e: *const Entry) bool {
            return e.err != null;
        }

        /// "the sync of /db", "call 2 of the sync of /db".
        pub fn describe(e: *const Entry, buf: []u8) []const u8 {
            var w: std.Io.Writer = .fixed(buf);
            e.write(&w) catch {};
            return w.buffered();
        }

        fn write(e: *const Entry, w: *std.Io.Writer) !void {
            if (e.nth) |n| try w.print("call {d} of ", .{n + 1});
            switch (e.site.kind) {
                .mutex => {
                    var name: [256]u8 = undefined;
                    try w.print("the lock taken in {s}", .{callerName(e.site.address, &name) orelse "?"});
                },
                .rename => try w.print("the rename to {s}", .{e.site.path()}),
                else => |k| try w.print("the {s} of {s}", .{ switch (k) {
                    .set_length => "set-length",
                    .file_lock => "file lock",
                    else => @tagName(k),
                }, e.site.path() }),
            }
        }
    };

    /// Frees the entries.
    pub fn deinit(r: *Strength) void {
        r.gpa.free(r.entries);
        r.* = undefined;
    }

    /// How many omissions the check did not notice.
    pub fn unnoticed(r: *const Strength) usize {
        var n: usize = 0;
        for (r.entries) |*e| n += @intFromBool(!e.noticed());
        return n;
    }

    /// The entry of every call of `kind` on `path` (a rename: to it).
    pub fn find(r: *const Strength, kind: OmitKind, path: []const u8) ?*const Entry {
        for (r.entries) |*e| {
            if (e.nth == null and e.site.kind == kind and std.mem.eql(u8, e.site.path(), path)) return e;
        }
        return null;
    }
};

/// Asks what `check` with these options would not notice: runs the campaign
/// once as it is, noting each sync, set-length, delete, rename and file
/// lock the runs make (writes and mutexes when asked), then once for each of them with that operation
/// left out: it does nothing and says it succeeded, as if the line were
/// missing, or its error ignored. An omission after which the campaign
/// still passes is one the test does not notice: the operation is not
/// needed, or the test does not test it.
///
/// Takes a campaign for each omission, so give it fewer iterations than a
/// check. The campaigns explore at random, and neither shrink, print, keep
/// a corpus nor replay. A run that takes a hundred times the steps of the
/// longest one with nothing left out (and 100,000) is ended and counts as
/// noticed (`error.Livelock`); a loop that makes no operation is not seen.
/// Fails with the check's own error if it fails with
/// nothing left out. Code that ends the process without an operation (a
/// failed assertion) ends it here too: the message names the omission, for
/// `StrengthOptions.ends_process`. Experimental
/// (docs/stability.md).
pub fn strength(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, x: StrengthOptions) !Strength {
    if (skippedByOnly(gpa)) return error.SkipZigTest;
    var o = options;
    campaignFromEnv(gpa, &o);
    o.explore = .random;
    o.report = false;
    o.shrink = false;
    o.shrink_report = null;
    o.keep_going = null;
    o.trace_dir = null;
    // A state restored would keep counts of an earlier run's calls.
    o.fork = false;
    o.warm_restore = false;
    if (o.mode == .syscalls and !syscalls.available()) return error.SyscallModeUnsupported;
    // As in `check`: found on this thread, for every worker.
    var task_local_ranges: [tasktls.ranges_max]tasktls.Range = undefined;
    const tl_ranges = try tasktls.ranges(o.task_locals, &task_local_ranges);
    const tl_home = try gpa.alloc(u8, tasktls.length(tl_ranges));
    defer gpa.free(tl_home);
    tasktls.snapshot(tl_ranges, tl_home);
    o.task_locals_resolved = .{ .ranges = tl_ranges, .home = tl_home };
    crash.install();

    const sites = try gpa.create(omit.Sites);
    defer gpa.destroy(sites);
    sites.* = .{};
    {
        var first = o;
        first.workers = 1;
        first.omit = .{ .collect = sites };
        omissionCampaign(gpa, body, first) catch |err| {
            if (x.report) std.debug.print("tardis: strength: the check fails with nothing left out: {s}\n", .{@errorName(err)});
            return err;
        };
    }
    // The seeds were seen to repeat; without an operation they are others,
    // but no less the simulator's.
    o.determinism_check_every = 0;

    var entries: std.ArrayList(Strength.Entry) = .empty;
    errdefer entries.deinit(gpa);
    for (sites.sites[0..sites.len]) |*site| {
        if (!x.kinds.contains(site.kind)) continue;
        try entries.append(gpa, try leaveOut(gpa, body, o, x, sites.steps, site, null));
        if (site.most < 2 or !entries.items[entries.items.len - 1].noticed()) continue;
        for (0..@min(site.most, x.nth_max)) |n| try entries.append(gpa, try leaveOut(gpa, body, o, x, sites.steps, site, @intCast(n)));
    }
    const r: Strength = .{ .gpa = gpa, .entries = try entries.toOwnedSlice(gpa), .dropped = sites.dropped };
    if (x.report) {
        const n = r.unnoticed();
        std.debug.print("tardis: strength: {d} of {d} omissions noticed\n", .{ r.entries.len - n, r.entries.len });
        var buf: [768]u8 = undefined;
        for (r.entries) |*e| if (!e.noticed()) std.debug.print("tardis: strength: not noticed without {s}\n", .{e.describe(&buf)});
        if (r.dropped > 0) std.debug.print("tardis: strength: {d} calls not tried: more than {d} places, or a path unknown or over {d} bytes\n", .{ r.dropped, omit.sites_max, omit.path_max });
    }
    return r;
}

fn leaveOut(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, x: StrengthOptions, steps: u64, site: *const omit.Site, nth: ?u32) !Strength.Entry {
    var o = options;
    // Room for a run that goes on for longer without it, and an end for
    // one that never would.
    o.omit = .{ .leave_out = .{ .site = site, .nth = nth, .steps_max = 100 * steps + 100_000 } };
    var e: Strength.Entry = .{ .site = site.*, .nth = nth, .err = null };
    var buf: [768]u8 = undefined;
    const what = e.describe(&buf);
    for (x.ends_process) |named| if (std.mem.eql(u8, named, what)) {
        e.err = error.EndsTheProcess;
        return e;
    };
    crash.left_out = what;
    defer crash.left_out = "";
    // `OutOfMemory` too is how the check failed: code that allocates by a
    // length it read back asks for any amount without the write of it.
    omissionCampaign(gpa, body, o) catch |err| {
        e.err = err;
    };
    return e;
}

fn omissionCampaign(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options) !void {
    var o = options;
    var ignored: ShrinkReport = .{};
    o.shrink_report = &ignored;
    const s = try Sim.create(gpa, simConfig(o));
    defer s.destroy();
    applySetup(s, o);
    return campaign(gpa, s, body, o, null);
}

/// Whether the process has started its one real thread (`startOneThread`).
var one_thread_started: std.atomic.Value(bool) = .init(false);

fn noThreadBody() void {}

/// In system-call mode, with a C library linked: starts one real thread
/// and joins it, once in the life of the process, before the first run.
///
/// glibc keeps a note of whether the process ever had a second thread,
/// and while it has not, its locks do no atomic work and its unlock wakes
/// nobody. Simulated tasks are fibers on one real thread, so two of them
/// that meet at a `pthread_mutex` (SQLite's, between two connections)
/// looked like one thread to glibc: the second waited, in the simulation,
/// for a wake the first never sent, and the run ended in a deadlock that
/// no real program has. One real thread, once, and glibc does the work.
/// It also has glibc do what it does once at a process's first thread
/// (eight random bytes drawn, probably its allocator's key for the new
/// thread's cache, and two signal handlers installed), which otherwise
/// made the first run of a seed differ from its replay.
///
/// Called by every run in system-call mode, before its calls are trapped,
/// so that `traceHash`, `traceJson` and `exhaustive` have it too. A spawn
/// that fails is tried again by the next run. musl needs none of this for
/// a `pthread_mutex`; its own internal locks (the time zone's, `random`'s)
/// go back to doing nothing when the process is back to one thread, so
/// two tasks that yield inside one of those are not kept apart.
fn startOneThread() void {
    if (!builtin.link_libc or builtin.os.tag != .linux) return;
    if (one_thread_started.swap(true, .acq_rel)) return;
    const t = std.Thread.spawn(.{}, noThreadBody, .{}) catch {
        one_thread_started.store(false, .release);
        return;
    };
    t.join();
}

fn checkOn(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, caller: usize) anyerror!void {
    // A run that crashes says which it was (`sim/crash.zig`).
    crash.replay_command = replayCommand();
    crash.install();
    // Notes on C state left behind are about this check's own runs.
    syscalls.droppedInCallClear();
    if (options.replay) |text| return runToken(gpa, s, body, text, options);
    if (replayTokenFromEnv(gpa)) |text| {
        defer gpa.free(text);
        return runToken(gpa, s, body, text, options);
    }

    const env_replay = replayFromEnv(gpa);
    const replay_seed = options.seed orelse env_replay.seed;
    if (options.keep_going) |log| log.* = .{};

    if (replay_seed) |seed| {
        for (options.personas) |persona| {
            if (env_replay.persona) |p| if (p != persona) continue;
            const out = runOnce(s, body, seed, persona, null, options.leak_check);
            out.result catch |err| {
                reportFailure(s, err, 0, 1, seed, persona, &.{});
                shrinkAndReport(gpa, s, body, seed, persona, &.{}, err, options);
                return err;
            };
        }
        return;
    }

    const regress = Regressions.open(options);
    if (regress) |r| {
        try r.run(gpa, s, body, options);
        // What `keep` reads is this campaign's, not an earlier check's.
        if (options.shrink_report) |rep| rep.* = .{};
    }

    var keeping = Keeping.open(gpa, body, options, caller);
    defer if (keeping) |*k| k.close(gpa);
    const keep: ?*Keeping = if (keeping) |*k| k else null;
    s.reported_len = 0;
    const result = campaign(gpa, s, body, options, keep);
    if (keep) |k| {
        if (result) |_| {} else |_| for (s.reported[0..s.reported_len]) |r| k.kept.addFailure(r);
        k.save(gpa);
    }
    if (regress) |r| if (result) |_| {} else |err| r.keep(gpa, s, options, err);
    return result;
}

/// `Options.regressions`: the text file of replay tokens a check runs
/// first and adds its failures to.
const Regressions = struct {
    io: std.Io,
    path: []const u8,
    report: bool,

    const header =
        \\# tardis regressions: replay tokens of runs that failed, one a line.
        \\# The check that names this file runs them before its campaign.
        \\# Commit this file; delete a line to retire it.
        \\
    ;
    const bytes_max = 4 << 20;

    fn open(options: Options) ?Regressions {
        const path = options.regressions orelse return null;
        const io = options.corpus_io orelse (if (builtin.is_test) std.testing.io else {
            if (options.report) std.debug.print("tardis: Options.regressions is set but there is no Io to read {s} with (Options.corpus_io)\n", .{path});
            return null;
        });
        return .{ .io = io, .path = path, .report = options.report };
    }

    /// The file's contents; null when there is no file. A file that is
    /// there and cannot be read is an error: it is neither run nor
    /// replaced.
    fn read(r: Regressions, gpa: Allocator) error{Unreadable}!?[]u8 {
        return std.Io.Dir.cwd().readFileAlloc(r.io, r.path, gpa, .limited(bytes_max)) catch |err| {
            if (err == error.FileNotFound) return null;
            std.debug.print("tardis: cannot read regressions {s} ({s}): its runs are not run, and nothing is added to it\n", .{ r.path, @errorName(err) });
            return error.Unreadable;
        };
    }

    /// The token of a line, or null for a comment or an empty line.
    fn tokenOf(line: []const u8) ?[]const u8 {
        const text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0 or text[0] == '#') return null;
        const end = std.mem.indexOfAny(u8, text, " \t#") orelse text.len;
        return text[0..end];
    }

    /// Runs every token of the file; the first that fails fails the check.
    fn run(r: Regressions, gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options) !void {
        const bytes = (r.read(gpa) catch return) orelse return;
        defer gpa.free(bytes);
        var o = options;
        o.replay_report = null;
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        var number: u32 = 0;
        while (lines.next()) |line| {
            number += 1;
            const text = tokenOf(line) orelse continue;
            var tok = shrink.parseToken(gpa, text) catch {
                if (r.report) std.debug.print("tardis: {s}:{d}: not a replay token; passed over\n", .{ r.path, number });
                continue;
            };
            const persona = std.meta.stringToEnum(Persona, tok.persona);
            tok.deinit(gpa);
            if (persona == null) {
                if (r.report) std.debug.print("tardis: {s}:{d}: no such persona; passed over\n", .{ r.path, number });
                continue;
            }
            if (std.mem.indexOfScalar(Persona, options.personas, persona.?) == null) continue;
            runToken(gpa, s, body, text, o) catch |err| {
                if (r.report) std.debug.print("tardis: that run is a regression kept in {s}:{d}; replay it with:  TARDIS_REPLAY={s} {s}\n\n", .{ r.path, number, text, replayCommand() });
                return err;
            };
        }
    }

    /// The check failed with `err`: its tokens are added to the file.
    fn keep(r: Regressions, gpa: Allocator, s: *const Sim, options: Options, err: anyerror) void {
        var lines: std.ArrayList(u8) = .empty;
        defer lines.deinit(gpa);
        if (options.keep_going) |log| {
            for (log.slice()) |*e| lineFor(gpa, &lines, e.token(), e.persona, e.seed, &.{}, e.err);
        } else if (s.reported_len > 0) {
            // The first failure is the one the check reported and shrank.
            const f = &s.reported[0];
            const shrunk: []const u8 = if (options.shrink_report) |rep| rep.token() else "";
            lineFor(gpa, &lines, shrunk, f.persona, f.seed, f.forcedSlice(), err);
        }
        if (lines.items.len == 0) return;
        if (r.merge(gpa, lines.items) and r.report) std.debug.print("tardis: kept in {s}: every later check runs it first (commit the file)\n", .{r.path});
    }

    /// A line for `token`. A token that is empty (the failure was not
    /// shrunk, or its token did not fit) or is of another run gives way
    /// to the run as found: its seed with the decisions it was given
    /// (`forced`: a guided run's).
    fn lineFor(gpa: Allocator, lines: *std.ArrayList(u8), token: []const u8, persona: Persona, seed: u64, forced: []const decide.Forced, err: anyerror) void {
        var prefix_buf: [96]u8 = undefined;
        const prefix = std.fmt.bufPrint(&prefix_buf, "{s}:0x{x:0>16}:", .{ @tagName(persona), seed }) catch return;
        var found_buf: [FailureLog.token_bytes_max]u8 = undefined;
        const text = if (token.len > 0 and std.mem.startsWith(u8, token, prefix)) token else (shrink.formatToken(&found_buf, @tagName(persona), seed, null, forced) orelse return);
        lines.print(gpa, "{s}  # error.{s}\n", .{ text, @errorName(err) }) catch return;
    }

    const lock_wait_ms = 5;
    const lock_tries = 1000;

    /// Takes the file's lock, `<path>.lock`, made as only one program
    /// can make it: two test programs that fail at once add their lines
    /// one after the other, and neither's is lost. The holder writes a
    /// number of its own into it. False: the lock could not be made, and
    /// the caller goes on without one, as checks did before there was
    /// one.
    ///
    /// A lock whose number has not changed for five seconds was left by
    /// a check that was killed: it is given up (`breakLock`) and the
    /// wait goes on, twice at most. One that changes hands is in use,
    /// however long the queue.
    fn lock(r: Regressions, path: []const u8) bool {
        const cwd = std.Io.Dir.cwd();
        var raw: [8]u8 = undefined;
        r.io.random(&raw);
        const mine = std.fmt.bytesToHex(raw, .lower);
        var seen: [16]u8 = @splat(0);
        var tries: u32 = 0;
        var denied: u32 = 0;
        var gave_up: u32 = 0;
        var breaker: ?[16]u8 = null;
        while (true) {
            if (cwd.createFile(r.io, path, .{ .exclusive = true })) |f| {
                f.writePositionalAll(r.io, &mine, 0) catch {};
                f.close(r.io);
                return true;
            } else |err| switch (err) {
                error.PathAlreadyExists => {},
                // Windows, while the last holder's delete is pending;
                // or a directory that cannot be written, which is not
                // waited for long.
                error.AccessDenied => {
                    denied += 1;
                    if (denied > 40) return false;
                },
                else => return false,
            }
            const holder = r.lockHolder(path);
            if (tries == 0 or !std.mem.eql(u8, &seen, &holder)) {
                // Another holder: the lock is in use, and given up anew.
                if (tries != 0) gave_up = 0;
                seen = holder;
                tries = 0;
            }
            tries += 1;
            if (tries >= lock_tries) {
                gave_up += 1;
                if (gave_up > 2) return false;
                if (r.breakLock(path, seen, &mine, &breaker)) return true;
                tries = 0;
                continue;
            }
            r.io.sleep(.fromMilliseconds(lock_wait_ms), .awake) catch return false;
        }
    }

    /// Gives up a lock whose holder, `seen`, has not changed for five
    /// seconds, and takes it: true when it is now `mine`. Only the maker
    /// of `<lock>.break` (made as the lock is) may, so two waiters that
    /// give the same dead holder up at once cannot both go on, the second
    /// removing the first's new lock. Under it the number is read again,
    /// twice 50 ms apart (a lock just made has no number for the moment
    /// its maker takes to write it), and the new lock is made before it
    /// is let go.
    ///
    /// A `.break` left by a check killed while it held one has the same
    /// number at the next attempt, five seconds on (`breaker`): it is
    /// removed and the lock given up at once. (Two waiters that remove the same dead `.break` at once
    /// can still both go on: that needs two killed checks.)
    fn breakLock(r: Regressions, path: []const u8, seen: [16]u8, mine: *const [16]u8, breaker: *?[16]u8) bool {
        const cwd = std.Io.Dir.cwd();
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const brk = std.fmt.bufPrint(&buf, "{s}.break", .{path}) catch return false;
        const f = cwd.createFile(r.io, brk, .{ .exclusive = true }) catch |err| {
            if (err != error.PathAlreadyExists) return false;
            const other = r.lockHolder(brk);
            if (breaker.*) |b| if (std.mem.eql(u8, &b, &other)) {
                cwd.deleteFile(r.io, brk) catch {};
                breaker.* = null;
                // Tried again at once: a `.break` there now is somebody's.
                return r.breakLock(path, seen, mine, breaker);
            };
            breaker.* = other;
            return false;
        };
        f.writePositionalAll(r.io, mine, 0) catch {};
        f.close(r.io);
        defer cwd.deleteFile(r.io, brk) catch {};
        if (!std.mem.eql(u8, &r.lockHolder(path), &seen)) return false;
        r.io.sleep(.fromMilliseconds(50), .awake) catch return false;
        if (!std.mem.eql(u8, &r.lockHolder(path), &seen)) return false;
        cwd.deleteFile(r.io, path) catch {};
        const l = cwd.createFile(r.io, path, .{ .exclusive = true }) catch return false;
        l.writePositionalAll(r.io, mine, 0) catch {};
        l.close(r.io);
        return true;
    }

    /// The number in the lock file; zeroes when it has none yet or
    /// cannot be read.
    fn lockHolder(r: Regressions, path: []const u8) [16]u8 {
        var buf: [16]u8 = @splat(0);
        _ = std.Io.Dir.cwd().readFile(r.io, path, &buf) catch {};
        return buf;
    }

    /// Adds each of `lines` whose token the file does not have. True
    /// when the file was written.
    fn merge(r: Regressions, gpa: Allocator, lines: []const u8) bool {
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(r.path)) |dir| cwd.createDirPath(r.io, dir) catch |e| {
            std.debug.print("tardis: cannot create the directory of regressions {s} ({s})\n", .{ r.path, @errorName(e) });
            return false;
        };
        const lock_path = std.fmt.allocPrint(gpa, "{s}.lock", .{r.path}) catch return false;
        defer gpa.free(lock_path);
        const locked = r.lock(lock_path);
        defer if (locked) cwd.deleteFile(r.io, lock_path) catch {};

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        // A file that cannot be read is left as it is.
        const old = r.read(gpa) catch return false;
        defer if (old) |b| gpa.free(b);
        out.appendSlice(gpa, old orelse header) catch return false;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') out.append(gpa, '\n') catch return false;
        const before = out.items.len;
        var it = std.mem.splitScalar(u8, lines, '\n');
        next: while (it.next()) |l| {
            const text = tokenOf(l) orelse continue;
            var have = std.mem.splitScalar(u8, out.items, '\n');
            while (have.next()) |h| {
                if (tokenOf(h)) |t| if (std.mem.eql(u8, t, text)) continue :next;
            }
            out.print(gpa, "{s}\n", .{l}) catch return false;
        }
        if (out.items.len == before) return false;

        // Written whole beside it and renamed into place: a check killed
        // here leaves the file as it was.
        const tmp = std.fmt.allocPrint(gpa, "{s}.{x}.tmp", .{ r.path, std.hash.Wyhash.hash(@intFromPtr(out.items.ptr), out.items) }) catch return false;
        defer gpa.free(tmp);
        cwd.writeFile(r.io, .{ .sub_path = tmp, .data = out.items }) catch |e| {
            std.debug.print("tardis: cannot write regressions {s} ({s})\n", .{ tmp, @errorName(e) });
            cwd.deleteFile(r.io, tmp) catch {};
            return false;
        };
        std.Io.Dir.rename(cwd, tmp, cwd, r.path, r.io) catch |e| {
            std.debug.print("tardis: cannot replace regressions {s} ({s})\n", .{ r.path, @errorName(e) });
            cwd.deleteFile(r.io, tmp) catch {};
            return false;
        };
        return true;
    }
};

/// The threads a campaign runs on in this process. In system-call mode
/// with libc, one: a C library keeps its locks, its list of threads and its
/// statics once for the process. A lock that a task of one simulator holds
/// would make a task of another wait for a wake it cannot get, and each
/// simulator numbers its threads alike, so that musl's `__tl_lock` takes
/// two holders for one and its list of threads breaks (revision 199:
/// `NonDeterministic` from a body that starts threads).
fn campaignThreads(options: Options) u32 {
    if (builtin.link_libc and options.mode == .syscalls) return 1;
    return options.workers;
}

fn campaign(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, keep: ?*Keeping) anyerror!void {
    if (keep) |k| try runKept(gpa, s, body, options, k);
    var resumed = false;
    var progress: ?*Keeping = null;
    const fork_server = options.fork and forkserver.supported and options.setup != null;
    const threads = campaignThreads(options);
    if (options.explore == .random and processWorkers(s, options) and canFork(options)) {
        if (try runProcesses(gpa, s, body, options)) |failed_at| {
            try campaignRange(gpa, s, body, options, null, failed_at, failed_at + 1, null);
            return error.NonDeterministic; // it passed here: not reproducible
        }
        if (options.keep_going) |log| if (log.len > 0) return log.entries[0].err;
    } else if (threads > 1 and options.explore == .random and !fork_server) {
        if (try runParallel(gpa, s, body, options)) |failed_at| {
            // Re-run the lowest failing iteration on this thread to report
            // and shrink it exactly as a one-thread campaign would.
            try campaignRange(gpa, s, body, options, null, failed_at, failed_at + 1, null);
            return error.NonDeterministic; // it passed here: not reproducible
        }
        if (options.keep_going) |log| if (log.len > 0) return log.entries[0].err;
    } else if (options.workers > 1 and options.explore == .guided) {
        try runGuidedParallel(gpa, s, body, options, keep);
    } else {
        var guided: ?Guided = if (options.explore == .guided) try Guided.init(gpa, options, keep) else null;
        defer if (guided) |*g| g.deinit(gpa, options, keep);
        var targets: ?Targets = if (options.explore == .directed and s.call_recorder != null) try .init(gpa, body, options, keep) else null;
        if (options.explore != .directed and (options.directed.pairs or options.directed.lines) and s.config.report)
            std.debug.print("tardis: Options.directed does nothing without explore = .directed\n", .{});
        defer if (targets) |*t| {
            t.handOver(gpa, options, keep);
            t.deinit(gpa);
        };
        s.targets = if (targets) |*t| &t.directed else null;
        defer {
            s.targets = null;
            if (targets) |*t| t.report(s, options);
        }
        // On one worker, in this process, and not under the security layer
        // (whose evidence counts the runs of this process as the whole
        // campaign's): a campaign kept may go on where it stopped.
        const one = threads <= 1 and !fork_server and s.sec == null and options.explore != .directed and options.explore != .branching;
        var branching: ?Branching = if (options.explore == .branching) try .init(gpa, options.campaign_seed) else null;
        s.branching = if (branching) |*b| b else null;
        if (branching != null) if (options.explore_report) |r| {
            r.failed_at = null;
        };
        defer if (branching) |*b| {
            s.branching = null;
            if (options.explore_report) |r| {
                r.* = .{
                    .places = @intCast(b.places.count()),
                    .places_named = b.named,
                    .branched_runs = b.branched,
                    .failed_at = r.failed_at,
                };
            }
            b.deinit();
        };
        const first: u32 = if (keep) |k| (if (one) k.start(options) else 0) else 0;
        resumed = first > 0;
        if (keep) |k| k.at = first;
        progress = if (one) keep else null;
        campaignRange(gpa, s, body, options, if (guided) |*g| g else null, first, options.iterations, progress) catch |err| {
            if (progress) |k| k.finish(false);
            return err;
        };
        if (progress) |k| k.finish(true);
        if (guided) |*g| g.report(options, null);
    }
    // A resumed campaign ran only its rest: a `sometimes` its earlier part
    // saw true is not seen again, nor are its runs counted for the note.
    if (resumed) return;
    if (s.catalog.reportUnsatisfied(s.config.report) > 0) {
        // Not a campaign that ran to its end: the next runs it all again.
        if (progress) |k| k.kept.progress = null;
        return error.SometimesNeverTrue;
    }
    reportNeverInterleaved(s);
}

/// After a campaign that passed: says so when its tasks always ran one
/// after another (docs/threads.md, "Where tasks switch"). A run counts
/// when the body and at least two other tasks ran in it (daemons aside);
/// its tasks came between one another when one of them (not the body, not
/// a daemon) stopped before its end, waiting or switched away from, while
/// another ran. Forked iterations are not counted.
fn reportNeverInterleaved(s: *const Sim) void {
    if (!s.config.report or s.runs_several == 0 or s.runs_interleaved > 0) return;
    std.debug.print(
        \\tardis: warning: in {d} run{s} with the body and two or more other tasks, no task besides the body was switched away from before its end: each ran from its start to its end with no other task in between
        \\tardis: if the tasks share memory with no std.Io call between, a tardis.yield() where a switch could matter gives the simulator the choice (docs/threads.md, "Where tasks switch")
        \\
    , .{ s.runs_several, if (s.runs_several == 1) "" else "s" });
}

/// Runs iterations `[first, end)` on `s`, reporting and shrinking the first failure.
fn campaignRange(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, guided: ?*Guided, first: u32, end: u32, progress: ?*Keeping) anyerror!void {
    if (options.fork and forkserver.supported and guided == null and s.branching == null and s.setup_fn != null) {
        var in_process = options;
        in_process.fork = false;
        var runs: FoundRuns = .{};
        const keep: ?*FoundRuns = if (options.keep_going != null) &runs else null;
        const found = if (options.workers > 1)
            try forkWorkers(gpa, s, body, options, first, end, keep)
        else
            try forkRange(gpa, s, body, options, first, end, 1, keep, null);
        if (options.keep_going) |log| {
            // A worker that could not run: the whole range here instead.
            if (found != null) return campaignRange(gpa, s, body, in_process, null, first, end, progress);
            logFound(gpa, s, body, log, &runs, in_process);
            if (log.len > 0) return log.entries[0].err;
            return;
        }
        if (found) |failed_at| {
            if (progress) |k| k.at = failed_at;
            try campaignRange(gpa, s, body, in_process, null, failed_at, failed_at + 1, null);
            return error.NonDeterministic; // failed in a child, passed here
        }
        return;
    }
    // The ring the determinism check's second run records into.
    var rerun_ring: []trace.Event = &.{};
    defer if (rerun_ring.len > 0) s.gpa.free(rerun_ring);
    const aim: ?*Targets = if (s.targets) |d| @fieldParentPtr("directed", d) else null;
    // Rounds of runs an earlier campaign kept, before the campaign's own.
    var suite: u32 = 0;
    var iteration: u32 = first;
    while (iteration - suite < end) : (iteration += 1) {
        const kept_round = if (aim) |a| !a.directed.suiteOver() else false;
        if (kept_round) suite += 1;
        // Stopped in this iteration: it is the one to resume at.
        if (progress) |k| k.at = iteration;
        for (options.personas, 0..) |persona, pi| {
            const own_iteration = if (aim) |a| (if (kept_round) 0 else a.fresh +| (iteration - suite)) else iteration;
            if (aim) |a| if (!kept_round) {
                a.fresh_next = own_iteration +| 1;
            };
            var seed = runSeed(options.campaign_seed, own_iteration, pi);
            var child: explore.Entry = undefined;
            var forced: []const decide.Forced = &.{};
            var rec = decide.Recorder.init(&.{});
            var run_iteration = own_iteration;
            var draw_log: decide.DomainLog = undefined;
            var op_log: directed.OpLog = undefined;
            if (aim) |a| {
                if (kept_round and !a.directed.hasSuite(@intCast(pi))) continue;
                if (try a.directed.next(@intCast(pi))) |plan| {
                    seed = plan.seed;
                    forced = plan.forced;
                    // The parent's iteration, as the parent ran.
                    run_iteration = plan.iteration;
                }
                draw_log = .init(a.draws);
                if (a.edges) |e| draw_log.on_draw = .{ .ctx = &e.watch, .f = edges_mod.Watch.onDraw };
                s.edge_watch = if (a.edges) |e| &e.watch else null;
                op_log = .init(a.ops, a.crashes);
                op_log.places = a.places;
                s.domain_log = &draw_log;
                s.op_log = &op_log;
            }
            if (guided) |g| {
                if (g.corpus.pickParent(@intCast(pi))) |parent| {
                    g.corpus.mutate(parent, &child);
                    seed = child.seed;
                    forced = child.forcedSlice();
                    g.mutated += 1;
                }
                rec = decide.Recorder.init(g.rec_buf);
                s.coverage = .{ .words = g.run };
                s.recorder = &rec;
            }
            if (s.branching) |b| {
                if (b.next(@intCast(pi))) |plan| {
                    seed = plan.seed;
                    forced = plan.forced;
                    run_iteration = plan.iteration;
                }
                s.reached = b.reached;
            }
            const overlay: decide.Overlay = .{ .forced = forced };
            s.overlay = if (forced.len > 0) &overlay else null;
            const out = runOnce(s, body, seed, persona, run_iteration, options.leak_check);
            s.coverage = null;
            s.recorder = null;
            s.reached = null;
            if (aim) |a| {
                s.domain_log = null;
                s.op_log = null;
                s.edge_watch = null;
                const failed = if (out.result) |_| false else |_| true;
                if (a.places) |p| try p.resolve();
                try a.directed.observe(@intCast(pi), seed, run_iteration, forced, op_log.slice(), draw_log.slice(), op_log.overflowed, failed);
                try a.directed.observeCrashes(@intCast(pi), seed, run_iteration, forced, op_log.points(), failed);
                try a.directed.observePairs(@intCast(pi), seed, run_iteration, forced, if (a.edges) |e| &e.watch else null, if (draw_log.overflowed) @intCast(draw_log.slice().len) else null);
                a.directed.settle();
                if (a.edges) |e| try e.frontier.observe(&e.watch, @intCast(pi), seed, run_iteration, forced, draw_log.slice(), draw_log.overflowed, failed);
                try a.directed.keep(@intCast(pi), seed, run_iteration, forced, failed);
            }
            out.result catch |err| {
                s.overlay = null;
                if (options.keep_going) |log| {
                    logFailure(gpa, s, body, log, run_iteration, seed, persona, forced, err, options);
                    continue;
                }
                reportFailure(s, err, run_iteration, @max(options.iterations, run_iteration +| 1), seed, persona, forced);
                shrinkAndReport(gpa, s, body, seed, persona, forced, err, options);
                if (guided) |g| g.report(options, iteration);
                if (s.branching != null) if (options.explore_report) |r| {
                    r.failed_at = iteration;
                };
                return err;
            };
            if (s.branching) |b| try b.observe(@intCast(pi), seed, run_iteration, forced);
            if (guided) |g| {
                const seen: explore.Map = .{ .words = g.seen };
                if (seen.merge(.{ .words = g.run }) > 0) g.corpus.add(@intCast(pi), seed, forced, rec.keys[0..rec.len]);
                g.corpus.addTokens(s.secTokens());
            }
            const every = options.determinism_check_every;
            if (every != 0 and iteration % every == 0) {
                // The second run records into a ring of its own, so that
                // the two can be compared event by event if they differ.
                const first_trace = s.trace;
                if (rerun_ring.len == 0 and first_trace.ring.len > 0) {
                    rerun_ring = s.gpa.alloc(trace.Event, first_trace.ring.len) catch rerun_ring;
                }
                if (rerun_ring.len > 0) s.trace.ring = rerun_ring;
                s.rerun = true;
                const again = runOnce(s, body, seed, persona, run_iteration, options.leak_check);
                s.rerun = false;
                const second_trace = s.trace;
                s.trace = first_trace;
                if (again.trace_hash != out.trace_hash) {
                    if (options.report) {
                        std.debug.print(
                            "tardis: NON-DETERMINISM: seed=0x{x:0>16} persona={s} produced trace 0x{x} then 0x{x}\n" ++
                                "tardis: the code under test reads state that does not come from env.io/env.allocator\n",
                            .{ seed, @tagName(persona), out.trace_hash, again.trace_hash },
                        );
                        if (rerun_ring.len > 0) first_trace.dumpDivergence(&second_trace);
                    }
                    s.overlay = null;
                    return error.NonDeterministic;
                }
            }
            s.overlay = null;
        }
        if (progress) |k| k.tick(gpa, s, iteration + 1, guided, options);
    }
    // Run to its end, failures or not (`keep_going`).
    if (progress) |k| k.at = end;
    if (options.keep_going) |log| if (log.len > 0) return log.entries[0].err;
}

/// `Options.keep_going`: reports, shrinks and logs one failure; the
/// campaign continues.
fn logFailure(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, log: *FailureLog, iteration: u32, seed: u64, persona: Persona, forced: []const decide.Forced, err: anyerror, options: Options) void {
    if (log.len == FailureLog.entries_max) {
        log.dropped += 1;
        return;
    }
    reportFailure(s, err, iteration, @max(options.iterations, iteration +| 1), seed, persona, forced);
    var shrunk: ShrinkReport = .{};
    var o = options;
    o.shrink_report = &shrunk;
    shrinkAndReport(gpa, s, body, seed, persona, forced, err, o);
    const e = &log.entries[log.len];
    e.* = .{ .iteration = iteration, .persona = persona, .seed = seed, .err = err, .shrunk = false, .token_buf = undefined, .token_len = 0 };
    if (shrunk.shrunk and shrunk.token_len > 0 and shrunk.token_len <= FailureLog.token_bytes_max) {
        @memcpy(e.token_buf[0..shrunk.token_len], shrunk.token());
        e.token_len = @intCast(shrunk.token_len);
        e.shrunk = true;
    } else if (shrink.formatToken(&e.token_buf, @tagName(persona), seed, null, forced)) |t| {
        e.token_len = @intCast(t.len);
    }
    log.len += 1;
}

/// `Options.keep_going` on several workers or in forked children: the
/// failing runs a phase found. The lowest `FailureLog.entries_max` are kept
/// in (iteration, persona) order whatever order they arrive in, so the
/// result does not depend on which worker ran what.
const FoundRuns = struct {
    const Run = extern struct { iteration: u32, persona_index: u32 };

    runs: [FailureLog.entries_max]Run = undefined,
    len: u32 = 0,
    /// Every failing run, kept or not.
    total: u32 = 0,

    fn lessThan(a: Run, b: Run) bool {
        return a.iteration < b.iteration or (a.iteration == b.iteration and a.persona_index < b.persona_index);
    }

    fn add(f: *FoundRuns, r: Run) void {
        f.total += 1;
        var i: u32 = f.len;
        while (i > 0 and lessThan(r, f.runs[i - 1])) i -= 1;
        if (i == FailureLog.entries_max) return;
        const n = @min(f.len + 1, FailureLog.entries_max);
        var j = n - 1;
        while (j > i) : (j -= 1) f.runs[j] = f.runs[j - 1];
        f.runs[i] = r;
        f.len = n;
    }

    fn merge(f: *FoundRuns, other: *const FoundRuns) void {
        for (other.runs[0..other.len]) |r| f.add(r);
        f.total += other.total - other.len;
    }
};

/// Logs the runs another thread or process found failing, lowest first:
/// each is re-run here (as a rerun: layers that tally runs counted it where
/// it ran) for its error, then reported, shrunk and logged as a one-thread
/// campaign would. A run that passes here is logged as non-deterministic.
fn logFound(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, log: *FailureLog, found: *const FoundRuns, options: Options) void {
    for (found.runs[0..found.len]) |r| {
        const persona = options.personas[r.persona_index];
        const seed = runSeed(options.campaign_seed, r.iteration, r.persona_index);
        s.rerun = true;
        const out = runOnce(s, body, seed, persona, r.iteration, options.leak_check);
        s.rerun = false;
        const err = if (out.result) |_| error.NonDeterministic else |e| e;
        logFailure(gpa, s, body, log, r.iteration, seed, persona, &.{}, err, options);
    }
    log.dropped += found.total - found.len;
}

test "regressions: programs that add to one file at once lose no line, and a lock left behind is taken over" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var path_buf: [200]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/shared.txt", .{&tmp.sub_path});
    const r: Regressions = .{ .io = io, .path = path, .report = false };

    const writers = 4;
    const each = 12;
    const Writer = struct {
        fn run(reg: Regressions, id: usize) void {
            for (0..each) |n| {
                var buf: [96]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "linux_ext4:0x{x:0>16}:*  # error.Writer{d}\n", .{ id * 1000 + n, id }) catch unreachable;
                _ = reg.merge(std.heap.page_allocator, text);
            }
        }
    };
    var threads: [writers]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Writer.run, .{ r, id });
    for (threads) |t| t.join();

    const bytes = (try r.read(gpa)).?;
    defer gpa.free(bytes);
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |l| count += @intFromBool(Regressions.tokenOf(l) != null);
    try std.testing.expectEqual(@as(usize, writers * each), count);
    try std.testing.expect(std.mem.startsWith(u8, bytes, "# tardis regressions"));
    // No lock is left.
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "shared.txt.lock", .{}));

    // A line the file has is not added again.
    try std.testing.expect(!r.merge(gpa, "linux_ext4:0x0000000000000001:*  # error.Other\n"));

    // A lock that is there is somebody's: a writer waits for it. (The
    // five seconds after which one left by a killed check is taken over
    // are not waited for here.)
    var lock_buf: [220]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&lock_buf, "{s}.lock", .{path});
    try std.testing.expect(r.lock(lock_path));
    {
        const Late = struct {
            fn run(reg: Regressions) void {
                _ = reg.merge(std.heap.page_allocator, "linux_ext4:0x00000000000f0000:*  # error.Late\n");
            }
        };
        const late = try std.Thread.spawn(.{}, Late.run, .{r});
        // Whatever happens below, the lock goes and the writer ends
        // before the directory does.
        defer late.join();
        defer std.Io.Dir.cwd().deleteFile(io, lock_path) catch {};
        try io.sleep(.fromMilliseconds(60), .awake);
        const held = (try r.read(gpa)).?;
        defer gpa.free(held);
        try std.testing.expect(std.mem.indexOf(u8, held, "error.Late") == null);
    }
    const after = (try r.read(gpa)).?;
    defer gpa.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "error.Late") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "shared.txt.lock", .{}));
}

test "regressions: a dead lock is given up by one waiter only, and a dead break is removed" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var path_buf: [200]u8 = undefined;
    const lock_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/r.txt.lock", .{&tmp.sub_path});
    const r: Regressions = .{ .io = io, .path = "unused", .report = false };
    const dead: [16]u8 = "0123456789abcdef".*;

    // Two waiters give the same dead holder up at once: one takes the
    // lock, and the other does not remove it.
    for (0..20) |_| {
        try tmp.dir.writeFile(io, .{ .sub_path = "r.txt.lock", .data = &dead });
        const Breaker = struct {
            fn run(reg: Regressions, path: []const u8, id: u8, won: *std.atomic.Value(u32)) void {
                var mine: [16]u8 = @splat('a' + id);
                var breaker: ?[16]u8 = null;
                if (reg.breakLock(path, dead, &mine, &breaker)) _ = won.fetchAdd(1, .seq_cst);
            }
        };
        var won: std.atomic.Value(u32) = .init(0);
        var threads: [2]std.Thread = undefined;
        for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, Breaker.run, .{ r, lock_path, @as(u8, @intCast(id)), &won });
        for (threads) |t| t.join();
        // A waiter that found the break taken leaves it to the other.
        try std.testing.expectEqual(@as(u32, 1), won.load(.seq_cst));
        const holder = r.lockHolder(lock_path);
        try std.testing.expect(std.mem.eql(u8, &holder, &@as([16]u8, @splat('a'))) or std.mem.eql(u8, &holder, &@as([16]u8, @splat('b'))));
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "r.txt.lock.break", .{}));
        try tmp.dir.deleteFile(io, "r.txt.lock");
    }

    // A lock that changed hands meanwhile is left as it is.
    try tmp.dir.writeFile(io, .{ .sub_path = "r.txt.lock", .data = "fedcba9876543210" });
    var mine: [16]u8 = @splat('m');
    var breaker: ?[16]u8 = null;
    try std.testing.expect(!r.breakLock(lock_path, dead, &mine, &breaker));
    try std.testing.expect(std.mem.eql(u8, &r.lockHolder(lock_path), "fedcba9876543210"));

    // A break left by a killed check: seen once, then, the same at the
    // next attempt, removed, and the lock taken.
    try tmp.dir.writeFile(io, .{ .sub_path = "r.txt.lock", .data = &dead });
    try tmp.dir.writeFile(io, .{ .sub_path = "r.txt.lock.break", .data = "9999999999999999" });
    try std.testing.expect(!r.breakLock(lock_path, dead, &mine, &breaker));
    _ = try tmp.dir.statFile(io, "r.txt.lock.break", .{});
    try std.testing.expect(r.breakLock(lock_path, dead, &mine, &breaker));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "r.txt.lock.break", .{}));
    try std.testing.expect(std.mem.eql(u8, &r.lockHolder(lock_path), &mine));
}

test "FoundRuns keeps the lowest runs in order, whatever the arrival order" {
    var a: FoundRuns = .{};
    var b: FoundRuns = .{};
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        a.add(.{ .iteration = i, .persona_index = i % 2 });
        b.add(.{ .iteration = 99 - i, .persona_index = (99 - i) % 2 });
    }
    try std.testing.expectEqual(@as(u32, FailureLog.entries_max), a.len);
    try std.testing.expectEqual(@as(u32, 100), b.total);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(a.runs[0..a.len]), std.mem.sliceAsBytes(b.runs[0..b.len]));
    for (a.runs[0..a.len], 0..) |r, k| try std.testing.expectEqual(@as(u32, @intCast(k)), r.iteration);
    var m: FoundRuns = .{};
    var odd: FoundRuns = .{};
    var even: FoundRuns = .{};
    for (0..100) |k| (if (k % 2 == 0) &even else &odd).add(.{ .iteration = @intCast(k), .persona_index = 0 });
    m.merge(&odd);
    m.merge(&even);
    try std.testing.expectEqual(@as(u32, 100), m.total);
    for (m.runs[0..m.len], 0..) |r, k| try std.testing.expectEqual(@as(u32, @intCast(k)), r.iteration);
}

// ===========================================================================
// Multi-core campaigns (M5)

const ParallelShared = struct {
    /// Lowest failing iteration so far (maxInt: none).
    best: std.atomic.Value(u32) = .init(std.math.maxInt(u32)),
    setup_failed: std.atomic.Value(bool) = .init(false),
    /// The next iteration nobody has taken. On a line of its own: every
    /// worker writes it, and `best` is read before every run.
    next: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),

    /// Takes the next few iterations, or null when there are none left.
    /// Workers are not equally fast (a processor's cores are not, a run's
    /// length is not): with a fixed share each, all waited for the slowest.
    /// They are handed out in order, so that every iteration below a
    /// failing one is some worker's.
    fn take(p: *ParallelShared, options: Options) ?struct { u32, u32 } {
        const few = std.math.clamp(options.iterations / (options.workers * 16), 1, 16);
        var at = p.next.load(.monotonic);
        while (at < options.iterations) {
            const end = at + @min(few, options.iterations - at);
            at = p.next.cmpxchgWeak(at, end, .monotonic, .monotonic) orelse return .{ at, end };
        }
        return null;
    }

    fn offer(p: *ParallelShared, iteration: u32) void {
        var cur = p.best.load(.acquire);
        while (iteration < cur) {
            cur = p.best.cmpxchgWeak(cur, iteration, .acq_rel, .acquire) orelse return;
        }
    }
};

fn ParallelWorker(comptime body: fn (*Env) anyerror!void) type {
    return struct {
        /// A worker takes iterations (`ParallelShared.take`) and runs them on
        /// its own `Sim`, stopping once it passes the lowest failure any worker has seen.
        /// Every iteration below that failure is still run by someone, so
        /// the lowest failing iteration is the same whatever the timing.
        fn run(gpa: Allocator, options: Options, shared: *ParallelShared, out: []oracle.Entry, out_len: *usize, found: *FoundRuns, runs: *[3]u32) void {
            var config = simConfig(options);
            config.report = false;
            const ws = Sim.create(gpa, config) catch {
                shared.setup_failed.store(true, .release);
                return;
            };
            defer ws.destroy();
            applySetup(ws, options);
            range(ws, options, shared, found, null);
            const n = ws.catalog.len;
            @memcpy(out[0..n], ws.catalog.entries[0..n]);
            out_len.* = n;
            runs.* = .{ ws.runs_several, ws.runs_interleaved, ws.limits_reached };
        }

        /// `at`: the iteration being run, for one that ends this process.
        fn range(ws: *Sim, options: Options, shared: *ParallelShared, found: *FoundRuns, at: ?*std.atomic.Value(u32)) void {
            outer: while (shared.take(options)) |few| for (few[0]..few[1]) |i| {
                const it: u32 = @intCast(i);
                if (it > shared.best.load(.acquire)) break :outer;
                if (at) |a| a.store(it, .release);
                for (options.personas, 0..) |persona, pi| {
                    const seed = runSeed(options.campaign_seed, it, pi);
                    const first = runOnce(ws, body, seed, persona, it, options.leak_check);
                    var failed = if (first.result) |_| false else |_| true;
                    const every = options.determinism_check_every;
                    if (!failed and every != 0 and it % every == 0) {
                        ws.rerun = true;
                        failed = runOnce(ws, body, seed, persona, it, options.leak_check).trace_hash != first.trace_hash;
                        ws.rerun = false;
                    }
                    if (failed) {
                        if (options.keep_going != null) {
                            found.add(.{ .iteration = it, .persona_index = @intCast(pi) });
                            continue;
                        }
                        shared.offer(it);
                        break :outer;
                    }
                }
            };
        }
    };
}

/// Runs the campaign on `options.workers` threads. Returns the lowest
/// failing iteration, or null after merging the workers' assertion catalogs
/// into `s`.
/// System-call mode on several worker threads: the vDSO is protected from
/// before the helper threads exist until after they are joined (revision
/// 169). Each run protects it when no other run has (`vdso.begin`), which
/// the process's other threads see at once; a worker's thread that was
/// inside a vDSO function at that moment (its harness reading the clock
/// between runs) faulted in the middle of it, the protection was lifted,
/// and every run that ended meanwhile failed with `StraySyscall` (a guided
/// campaign then reported `NonDeterministic`: the run passed when it was
/// run again). Held for the whole campaign, it is first taken while this
/// is the campaign's only thread. A lift that does happen (a run's own
/// read of the image) is undone at the next run that starts while no other
/// is going (`vdso.begin`). True if it must be given back (`vdso.unhold`).
fn holdVdso(options: Options) bool {
    if (!syscalls.supported or options.mode != .syscalls) return false;
    // The unwinder's first use reads the vDSO's headers (as in `runOnce`).
    syscalls.warmUnwinder();
    return tsc.install() and vdso.hold();
}

fn runParallel(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options) !?u32 {
    const workers = options.workers;
    const vdso_held = holdVdso(options);
    defer if (vdso_held) vdso.unhold();
    var shared: ParallelShared = .{};
    const catalogs = try gpa.alloc(oracle.Entry, @as(usize, workers) * options.limits.assertions_max);
    defer gpa.free(catalogs);
    const lens = try gpa.alloc(usize, workers);
    defer gpa.free(lens);
    @memset(lens, 0);
    const founds = try gpa.alloc(FoundRuns, workers);
    defer gpa.free(founds);
    @memset(founds, .{});
    const runs = try gpa.alloc([3]u32, workers);
    defer gpa.free(runs);
    @memset(runs, .{ 0, 0, 0 });
    const threads = try gpa.alloc(std.Thread, workers);
    defer gpa.free(threads);
    var spawned: usize = 0;
    defer for (threads[0..spawned]) |t| t.join();
    for (0..workers) |w| {
        const out = catalogs[w * options.limits.assertions_max ..][0..options.limits.assertions_max];
        threads[w] = try std.Thread.spawn(.{}, ParallelWorker(body).run, .{ gpa, options, &shared, out, &lens[w], &founds[w], &runs[w] });
        spawned += 1;
    }
    for (threads[0..spawned]) |t| t.join();
    spawned = 0;
    if (shared.setup_failed.load(.acquire)) return error.OutOfMemory;
    const best = shared.best.load(.acquire);
    if (best != std.math.maxInt(u32)) return best;
    for (0..workers) |w| {
        const entries = catalogs[w * options.limits.assertions_max ..][0..lens[w]];
        for (entries) |e| s.catalog.merge(e);
        s.runs_several += runs[w][0];
        s.runs_interleaved += runs[w][1];
        s.noteLimits(runs[w][2]);
    }
    if (options.keep_going) |log| {
        var all: FoundRuns = .{};
        for (founds) |*f| all.merge(f);
        logFound(gpa, s, body, log, &all, options);
    }
    return null;
}

/// `Options.workers` is several processes (revision 225): in system-call
/// mode, for a program whose C library there is one of in each process
/// (`campaignThreads`). The security layer keeps its tallies in this one.
fn processWorkers(s: *const Sim, options: Options) bool {
    if (comptime !forkserver.supported or !syscalls.supported) return false;
    return options.workers > 1 and campaignThreads(options) == 1 and s.sec == null and !options.resume_campaign;
}

/// False, said once a campaign, if this process has threads besides this
/// one. A fork has none of them, but it has the locks they held, the
/// allocator's or the C library's, for ever: a worker would wait for one
/// that nobody gives back.
fn canFork(options: Options) bool {
    if (comptime !forkserver.supported or !syscalls.supported) return false;
    const threads = syscalls.threadCount();
    if (threads == 1) return true;
    if (options.report) std.debug.print("tardis: Options.workers is {d}, and the campaign runs on one: the process has {d} threads, and a worker process forked now could wait for ever for a lock that another of them holds\n", .{ options.workers, threads });
    return false;
}

/// Everything a worker process needs of this one before it is forked.
fn beforeWorkers() void {
    // Once here, instead of in each.
    syscalls.warmUnwinder();
    // Or each would print it again.
    forkserver.flushStdout();
}

const no_run = std.math.maxInt(u32);

/// In a process just forked to run a part of the campaign.
fn becomeWorker(s: *Sim, parent: i32) void {
    // One that outlived the campaign would wait, or run, for nobody.
    syscalls.endWithParent(parent);
    syscalls.forked();
    s.config.report = false;
    s.catalog.resetCounts();
    s.runs_several = 0;
    s.runs_interleaved = 0;
}

const WorkMessage = extern struct { catalog_len: u32, runs: [3]u32 };

/// What a worker process counted, sent as it ends (`receiveWork`).
fn sendWork(s: *Sim, fd: forkserver.Fd) noreturn {
    const msg: WorkMessage = .{ .catalog_len = @intCast(s.catalog.len), .runs = .{ s.runs_several, s.runs_interleaved, s.limits_reached } };
    forkserver.writeAll(fd, std.mem.asBytes(&msg));
    for (s.catalog.entries[0..s.catalog.len]) |e| {
        const wire: WireEntry = .{ .name_ptr = @intFromPtr(e.name.ptr), .name_len = e.name.len, .kind = @backingInt(e.kind), .reached = e.reached_count, .true_count = e.true_count };
        forkserver.writeAll(fd, std.mem.asBytes(&wire));
    }
    forkserver.flushStdout();
    forkserver.exitNow(0);
}

fn workBytes(options: Options) usize {
    return @sizeOf(WorkMessage) + @as(usize, options.limits.assertions_max) * @sizeOf(WireEntry);
}

/// Waits for a worker's end and adds what it counted to `s`. Null, or how
/// it ended (`forkserver.wait`) if it did not come to its own end.
fn receiveWork(s: *Sim, pid: i32, fd: forkserver.Fd, buf: []u8) ?u32 {
    const n = forkserver.readAll(fd, buf);
    forkserver.close(fd);
    const status = forkserver.wait(pid);
    if (n < @sizeOf(WorkMessage)) return status;
    const msg = std.mem.bytesToValue(WorkMessage, buf[0..@sizeOf(WorkMessage)]);
    var off: usize = @sizeOf(WorkMessage);
    if (n != off + @as(usize, msg.catalog_len) * @sizeOf(WireEntry)) return status;
    s.runs_several += msg.runs[0];
    s.runs_interleaved += msg.runs[1];
    s.noteLimits(msg.runs[2]);
    for (0..msg.catalog_len) |_| {
        const wire = std.mem.bytesToValue(WireEntry, buf[off..][0..@sizeOf(WireEntry)]);
        off += @sizeOf(WireEntry);
        // A string literal: at the same address in both.
        const name: [*]const u8 = @ptrFromInt(wire.name_ptr);
        s.catalog.merge(.{ .name = name[0..wire.name_len], .kind = @fromBackingInt(@intCast(wire.kind)), .reached_count = wire.reached, .true_count = wire.true_count });
    }
    return null;
}

/// Says that a worker process ended in the middle of `iteration`.
fn sayLost(options: Options, status: u32, iteration: ?u32) void {
    if (!options.report) return;
    const signal = status & 0x7f;
    const what: []const u8 = if (signal != 0) "was ended by signal" else "exited with code";
    const which = if (signal != 0) signal else (status >> 8) & 0xff;
    if (iteration) |it| {
        std.debug.print("tardis: a worker process {s} {d} in iteration {d}, which now runs in this one. If it passes here (NonDeterministic), the run did not do it: something else ended the worker (the system, out of memory), or what earlier runs left in it did\n", .{ what, which, it });
    } else std.debug.print("tardis: a worker process {s} {d} between its runs, and what it had counted is lost\n", .{ what, which });
}

/// `runParallel` on processes. They share memory: the lowest failing
/// iteration, and where each worker is and what it found, so that one the
/// code under test takes down (a C library's own fault, which no error
/// tells of) is known by its iteration. That one is then run here, as a
/// failure is, and ends this process as it would with one worker.
fn runProcesses(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options) !?u32 {
    if (comptime !forkserver.supported or !syscalls.supported) return null;
    const workers = options.workers;
    const Place = struct { at: std.atomic.Value(u32), found: FoundRuns };
    const bytes = try forkserver.sharedMemory(@sizeOf(ParallelShared) + @alignOf(Place) + @as(usize, workers) * @sizeOf(Place));
    defer forkserver.unshare(bytes);
    var fixed: std.heap.FixedBufferAllocator = .init(bytes);
    const shared = try fixed.allocator().create(ParallelShared);
    shared.* = .{};
    const places = try fixed.allocator().alloc(Place, workers);
    for (places) |*p| p.* = .{ .at = .init(no_run), .found = .{} };

    const pids = try gpa.alloc(i32, workers);
    defer gpa.free(pids);
    const fds = try gpa.alloc(forkserver.Fd, workers);
    defer gpa.free(fds);
    const buf = try gpa.alloc(u8, workBytes(options));
    defer gpa.free(buf);
    beforeWorkers();
    const here = syscalls.processId();
    var started: usize = 0;
    // Whatever happens, no worker is left behind.
    errdefer for (pids[0..started], fds[0..started]) |pid, fd| {
        shared.offer(0);
        forkserver.close(fd);
        _ = forkserver.wait(pid);
    };
    while (started < workers) : (started += 1) switch (try forkserver.fork()) {
        .child => |fd| {
            for (fds[0..started]) |other| forkserver.close(other);
            becomeWorker(s, here);
            const mine = &places[started];
            ParallelWorker(body).range(s, options, shared, &mine.found, &mine.at);
            sendWork(s, fd);
        },
        .parent => |p| {
            pids[started] = p.pid;
            fds[started] = p.fd;
        },
    };
    var lost: u32 = no_run;
    // As they end: the others stop when one is lost.
    for (0..workers) |_| {
        const w = forkserver.firstReady(fds);
        const fd = fds[w];
        fds[w] = -1;
        const status = receiveWork(s, pids[w], fd, buf) orelse continue;
        // The code under test ended it, in its first run at the earliest.
        const at = places[w].at.load(.acquire);
        const it = if (at == no_run) 0 else at;
        sayLost(options, status, it);
        lost = @min(lost, it);
        shared.offer(lost);
    }
    if (options.keep_going) |log| {
        var all: FoundRuns = .{};
        for (places) |*p| all.merge(&p.found);
        logFound(gpa, s, body, log, &all, options);
        return if (lost == no_run) null else lost;
    }
    const best = shared.best.load(.acquire);
    return if (best == no_run) null else best;
}

// ===========================================================================
// Guided exploration on several threads (M5)
//
// Epochs of `Options.epoch_iterations` iterations. Before an epoch, the
// main thread plans every run of it (fresh seed or a mutation of a corpus
// entry) from the corpus as it stood at the end of the previous epoch.
// Workers run the planned jobs on their own simulators, each writing its
// coverage map and decision-key sample into the job's slot. The main thread
// then merges the slots in job order, adding runs with new coverage to the
// corpus. Planning and merging never look at which thread ran what, so the
// campaign (corpus, failure, shrunk token) is the same for any number of
// workers; only one-thread guided exploration, which updates the corpus
// after every run, differs.

const GuidedJob = struct {
    iteration: u32,
    persona_index: u8,
    seed: u64,
    /// In: the forced decisions. Out: the run's sampled decision keys.
    entry: explore.Entry,
    /// Out: the constants the run compared against (the first
    /// `job_tokens_max`).
    tokens: [job_tokens_max]u64,
    tokens_len: u8,
};

const job_tokens_max = 16;

const guided_rec_len = 4096;

/// State shared by the threads of a parallel guided campaign. Threads are
/// started once; each epoch is released by bumping `generation` and ends
/// when every helper has bumped `done` (spin-and-yield barriers: `check` has
/// no host `Io` to block on, and the waits are short).
const EpochCtx = struct {
    options: Options,
    sims: []*Sim,
    jobs: []GuidedJob,
    /// Jobs in the current epoch.
    len: u32 = 0,
    maps: []u64,
    rec_bufs: []u64,
    /// Next job to claim.
    next: std.atomic.Value(u32) = .init(0),
    /// Lowest failing job of the epoch.
    shared: ParallelShared = .{},
    generation: std.atomic.Value(u32) = .init(0),
    done: std.atomic.Value(u32) = .init(0),
    stop: std.atomic.Value(bool) = .init(false),
    /// Helper processes: the job each is on (`no_run`: none).
    at: []std.atomic.Value(u32) = &.{},
};

fn waitYield() void {
    std.Thread.yield() catch {};
}

fn GuidedWorker(comptime body: fn (*Env) anyerror!void) type {
    return struct {
        /// Helper thread `w` (1..workers-1): one epoch per generation.
        fn helper(ctx: *EpochCtx, w: u32) void {
            var seen: u32 = 0;
            while (true) {
                var g = ctx.generation.load(.acquire);
                while (g == seen) : (g = ctx.generation.load(.acquire)) waitYield();
                seen = g;
                if (ctx.stop.load(.acquire)) return;
                runJobs(ctx, w);
                _ = ctx.done.fetchAdd(1, .acq_rel);
            }
        }

        /// Claims and runs jobs until none are left. Which thread runs which
        /// job does not matter: results go into the job's own slot.
        fn runJobs(ctx: *EpochCtx, w: u32) void {
            const options = ctx.options;
            // A process has its copy of the one.
            const ws = ctx.sims[if (ctx.at.len > 0) 0 else w];
            const rec_buf = ctx.rec_bufs[w * guided_rec_len ..][0..guided_rec_len];
            while (true) {
                const j = ctx.next.fetchAdd(1, .acq_rel);
                if (ctx.at.len > 0) ctx.at[w].store(if (j < ctx.len) j else no_run, .release);
                if (j >= ctx.len) return;
                // Jobs after the lowest failure are never merged.
                if (j > ctx.shared.best.load(.acquire)) continue;
                const job = &ctx.jobs[j];
                const map: *[explore.map_words]u64 = ctx.maps[@as(usize, j) * explore.map_words ..][0..explore.map_words];
                var rec = decide.Recorder.init(rec_buf);
                const overlay: decide.Overlay = .{ .forced = job.entry.forcedSlice() };
                ws.overlay = if (job.entry.forced_len > 0) &overlay else null;
                ws.coverage = .{ .words = map };
                ws.recorder = &rec;
                const persona = options.personas[job.persona_index];
                const out = runOnce(ws, body, job.seed, persona, job.iteration, options.leak_check);
                ws.coverage = null;
                ws.recorder = null;
                const tokens = ws.secTokens();
                job.tokens_len = @intCast(@min(tokens.len, job_tokens_max));
                @memcpy(job.tokens[0..job.tokens_len], tokens[0..job.tokens_len]);
                var failed = if (out.result) |_| false else |_| true;
                const every = options.determinism_check_every;
                if (!failed and every != 0 and job.iteration % every == 0) {
                    ws.rerun = true;
                    failed = runOnce(ws, body, job.seed, persona, job.iteration, options.leak_check).trace_hash != out.trace_hash;
                    ws.rerun = false;
                }
                ws.overlay = null;
                if (failed) {
                    ctx.shared.offer(j);
                    continue;
                }
                // The same evenly spaced sample `Corpus.add` takes.
                const drawn = rec.keys[0..rec.len];
                const n = @min(drawn.len, explore.sample_max);
                job.entry.keys_len = @intCast(n);
                for (0..n) |i| job.entry.keys[i] = drawn[i * drawn.len / n];
            }
        }
    };
}

fn sharedIf(yes: bool, len: usize) ![]align(std.heap.page_size_min) u8 {
    if (comptime !forkserver.supported) return &.{};
    return if (yes) forkserver.sharedMemory(len) else &.{};
}

/// The helpers of a parallel guided campaign, when they are processes.
const Helpers = struct {
    pids: []i32,
    fds: []forkserver.Fd = &.{},
    len: usize = 0,

    fn start(h: *Helpers, ws: *Sim, comptime body: fn (*Env) anyerror!void, ctx: *EpochCtx) !void {
        if (comptime !forkserver.supported or !syscalls.supported) return;
        beforeWorkers();
        const here = syscalls.processId();
        while (h.len < h.pids.len) : (h.len += 1) switch (try forkserver.fork()) {
            .child => |fd| {
                for (h.fds[0..h.len]) |other| forkserver.close(other);
                becomeWorker(ws, here);
                GuidedWorker(body).helper(ctx, @intCast(h.len));
                sendWork(ws, fd);
            },
            .parent => |p| {
                h.pids[h.len] = p.pid;
                h.fds[h.len] = p.fd;
            },
        };
    }

    /// One that the code under test ended does not come back: its job
    /// failed, and the epoch goes on without it. (The campaign ends with
    /// the epoch.)
    fn lookForLost(h: *Helpers, ctx: *EpochCtx) void {
        if (comptime !forkserver.supported or !syscalls.supported) return;
        for (h.pids[0..h.len], 0..) |*pid, w| {
            if (pid.* == 0) continue;
            const status = forkserver.ended(pid.*) orelse continue;
            pid.* = 0;
            const at = ctx.at[w].load(.acquire);
            const j = if (at == no_run) 0 else at;
            sayLost(ctx.options, status, ctx.jobs[j].iteration);
            ctx.shared.offer(j);
            _ = ctx.done.fetchAdd(1, .acq_rel);
        }
    }

    /// After `EpochCtx.stop`: what they counted goes to `s`. False if what
    /// one counted is lost.
    fn end(h: *Helpers, s: ?*Sim, options: Options, buf: []u8) bool {
        var whole = true;
        if (comptime !forkserver.supported or !syscalls.supported) return whole;
        for (h.pids[0..h.len], h.fds[0..h.len]) |pid, fd| {
            if (pid != 0 and s != null) {
                if (receiveWork(s.?, pid, fd, buf)) |status| {
                    sayLost(options, status, null);
                    whole = false;
                }
                continue;
            }
            forkserver.close(fd);
            if (pid != 0) _ = forkserver.wait(pid);
        }
        h.len = 0;
        return whole;
    }
};

fn runGuidedParallel(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, keep: ?*Keeping) !void {
    // One is an epoch's worth at a time all the same: the results are those
    // of any number of workers above one.
    const processes = processWorkers(s, options) and canFork(options);
    const workers = if (processes) options.workers else campaignThreads(options);
    // Before the helpers are spawned, given back after they are joined
    // (defers run last to first).
    const vdso_held = holdVdso(options);
    defer if (vdso_held) vdso.unhold();
    const epoch: u32 = @max(options.epoch_iterations, 1);
    var g = try Guided.init(gpa, options, keep);
    defer g.deinit(gpa, options, keep);
    const jobs_max = @as(usize, epoch) * options.personas.len;
    // What the workers write for this thread to read.
    const shared_bytes = try sharedIf(processes, @sizeOf(EpochCtx) + jobs_max * (@sizeOf(GuidedJob) + explore.map_words * @sizeOf(u64)) + @as(usize, workers) * @sizeOf(u32) + 256);
    defer if (processes) forkserver.unshare(shared_bytes);
    var fixed: std.heap.FixedBufferAllocator = .init(shared_bytes);
    const common = if (processes) fixed.allocator() else gpa;
    const jobs = try common.alloc(GuidedJob, jobs_max);
    defer common.free(jobs);
    const maps = try common.alloc(u64, jobs_max * explore.map_words);
    defer common.free(maps);
    const ctx = try common.create(EpochCtx);
    defer common.destroy(ctx);
    const at = try common.alloc(std.atomic.Value(u32), if (processes) workers else 0);
    defer common.free(at);
    for (at) |*a| a.* = .init(no_run);
    const rec_bufs = try gpa.alloc(u64, @as(usize, workers) * guided_rec_len);
    defer gpa.free(rec_bufs);

    // Processes have a copy each of the one.
    const sims = try gpa.alloc(*Sim, if (processes) 1 else workers);
    defer gpa.free(sims);
    var created: usize = 0;
    defer for (sims[0..created]) |ws| ws.destroy();
    var config = simConfig(options);
    config.report = false;
    for (sims) |*ws| {
        ws.* = try Sim.create(gpa, config);
        created += 1;
        applySetup(ws.*, options);
    }

    ctx.* = .{ .options = options, .sims = sims, .jobs = jobs, .maps = maps, .rec_bufs = rec_bufs, .at = at };
    const Worker = GuidedWorker(body);
    // This thread is worker 0, and the helpers 1..workers-1. Processes are
    // all helpers: a run that takes its process down may not be the lowest
    // that does, and this one is to end with the lowest.
    const threads = try gpa.alloc(std.Thread, if (processes) 0 else workers - 1);
    defer gpa.free(threads);
    var helpers: Helpers = .{ .pids = try gpa.alloc(i32, if (processes) workers else 0) };
    defer gpa.free(helpers.pids);
    helpers.fds = try gpa.alloc(forkserver.Fd, helpers.pids.len);
    defer gpa.free(helpers.fds);
    const buf = try gpa.alloc(u8, if (processes) workBytes(options) else 0);
    defer gpa.free(buf);
    var spawned: usize = 0;
    defer {
        ctx.stop.store(true, .release);
        _ = ctx.generation.fetchAdd(1, .acq_rel);
        for (threads[0..spawned]) |t| t.join();
        _ = helpers.end(null, options, buf);
    }
    if (processes) try helpers.start(sims[0], body, ctx);
    for (threads, 1..) |*t, w| {
        t.* = try std.Thread.spawn(.{}, Worker.helper, .{ ctx, @as(u32, @intCast(w)) });
        spawned += 1;
    }

    var first: u32 = 0;
    while (first < options.iterations) {
        const end = @min(first + epoch, options.iterations);
        // Plan, from the corpus as of the end of the last epoch.
        var n: u32 = 0;
        var it = first;
        while (it < end) : (it += 1) {
            for (0..options.personas.len) |pi| {
                const job = &jobs[n];
                n += 1;
                job.* = .{ .iteration = it, .persona_index = @intCast(pi), .seed = runSeed(options.campaign_seed, it, pi), .entry = undefined, .tokens = undefined, .tokens_len = 0 };
                job.entry.forced_len = 0;
                job.entry.keys_len = 0;
                if (g.corpus.pickParent(@intCast(pi))) |parent| {
                    g.corpus.mutate(parent, &job.entry);
                    job.seed = job.entry.seed;
                    g.mutated += 1;
                }
            }
        }
        // Run: release the helpers, work alongside them, wait for them.
        ctx.len = n;
        ctx.next.store(0, .release);
        ctx.shared = .{};
        ctx.done.store(0, .release);
        _ = ctx.generation.fetchAdd(1, .acq_rel);
        if (!processes) Worker.runJobs(ctx, 0);
        while (ctx.done.load(.acquire) < spawned + helpers.len) {
            if (processes) {
                forkserver.nap();
                helpers.lookForLost(ctx);
            } else waitYield();
        }
        // Merge, in job order.
        const best = ctx.shared.best.load(.acquire);
        const seen: explore.Map = .{ .words = g.seen };
        for (jobs[0..n], 0..) |*job, j| {
            if (j == best) {
                // Re-run the failure here to report and shrink it.
                const persona = options.personas[job.persona_index];
                const forced = job.entry.forcedSlice();
                const overlay: decide.Overlay = .{ .forced = forced };
                s.overlay = if (forced.len > 0) &overlay else null;
                const out = runOnce(s, body, job.seed, persona, job.iteration, options.leak_check);
                s.overlay = null;
                g.report(options, job.iteration);
                out.result catch |err| {
                    reportFailure(s, err, job.iteration, options.iterations, job.seed, persona, forced);
                    shrinkAndReport(gpa, s, body, job.seed, persona, forced, err, options);
                    return err;
                };
                return error.NonDeterministic; // failed on a worker, passed here
            }
            const map: *[explore.map_words]u64 = maps[j * explore.map_words ..][0..explore.map_words];
            if (seen.merge(.{ .words = map }) > 0) {
                g.corpus.add(job.persona_index, job.seed, job.entry.forcedSlice(), job.entry.keys[0..job.entry.keys_len]);
            }
            g.corpus.addTokens(job.tokens[0..job.tokens_len]);
        }
        first = end;
    }
    ctx.stop.store(true, .release);
    _ = ctx.generation.fetchAdd(1, .acq_rel);
    // A `sometimes` could have been true in what is lost.
    if (!helpers.end(s, options, buf)) return error.NonDeterministic;
    for (sims) |ws| {
        for (ws.catalog.entries[0..ws.catalog.len]) |e| s.catalog.merge(e);
        s.runs_several += ws.runs_several;
        s.runs_interleaved += ws.runs_interleaved;
        s.noteLimits(ws.limits_reached);
    }
    g.report(options, null);
}

// ===========================================================================
// Fork server campaigns (M5)

/// The result pipe of a forked iteration's child (`Sim.child_abort`).
var child_fd: forkserver.Fd = -1;

/// A deadlock or a livelock in a forked child: the run failed. Without
/// this the child would return through the parent's driver and carry on as
/// a second copy of the test process.
fn childAbort(s: *Sim, err: anyerror) noreturn {
    const msg: ForkMessage = .{ .failed = 1, .catalog_len = 0, .trace_hash = decide.mix(s.trace.hash, @intFromError(err)) };
    forkserver.writeAll(child_fd, std.mem.asBytes(&msg));
    forkserver.exitNow(0);
}

const ForkMessage = extern struct {
    failed: u8,
    catalog_len: u32,
    trace_hash: u64,
    /// Bytes from the security layer (`fork_export`), after the catalog.
    sec_len: u32 = 0,
    /// The limits the run reached (`Sim.noteLimits`).
    limits_hit: u32 = 0,
};

const WireEntry = extern struct {
    name_ptr: usize,
    name_len: usize,
    kind: u8,
    reached: u64,
    true_count: u64,
};

/// A worker process's children's security tallies (`fork_export` bytes),
/// kept to forward to the main process: importing them in the worker would
/// commit them to the worker's copy of the layer's state, which dies with
/// it. Records are a little-endian u32 length and the bytes.
const SecRelay = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn add(r: *SecRelay, payload: []const u8) !void {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(payload.len), .little);
        try r.bytes.appendSlice(r.gpa, &len);
        try r.bytes.appendSlice(r.gpa, payload);
    }

    fn deinit(r: *SecRelay) void {
        r.bytes.deinit(r.gpa);
    }

    /// Imports every record of `bytes` into `s`'s layer.
    fn importAll(s: *Sim, bytes: []const u8) void {
        var off: usize = 0;
        while (off + 4 <= bytes.len) {
            const len = std.mem.readInt(u32, bytes[off..][0..4], .little);
            off += 4;
            if (off + len > bytes.len) return;
            s.secForkImport(bytes[off..][0..len]);
            off += len;
        }
    }
};

fn ForkServer(comptime body: fn (*Env) anyerror!void) type {
    return struct {
        const Ctx = struct {
            env: *Env,
            options: Options,
            persona_index: usize,
            first: u32,
            step: u32,
            /// Exclusive; lowered as failures are found in other personas.
            end: u32,
            failed_at: ?u32 = null,
            crashed: bool = false,
            buf: []u8,
            /// `keep_going`: failing iterations are noted here and the
            /// range continues (a crashed child still ends it).
            found: ?*FoundRuns = null,
            /// In a worker process: children's security tallies are kept
            /// here for the main process instead of imported.
            relay: ?*SecRelay = null,

            /// Iteration `it` failed. True: note it and go on.
            fn failed(c: *Ctx, it: u32) bool {
                if (!c.crashed) if (c.found) |f| {
                    f.add(.{ .iteration = it, .persona_index = @intCast(c.persona_index) });
                    return true;
                };
                c.failed_at = it;
                return false;
            }
        };

        /// Runs on the control fiber: setup once, then one child per iteration.
        fn call(ctx_ptr: *anyopaque) anyerror!void {
            const c: *Ctx = @ptrCast(@alignCast(ctx_ptr));
            const setup: SetupFn = @ptrCast(@alignCast(c.env.sim.setup_fn.?));
            try setup(c.env);
            var it = c.first;
            while (it < c.end) : (it += c.step) {
                const seed = runSeed(c.options.campaign_seed, it, c.persona_index);
                const h1 = (try child(c, seed, it, true)) orelse {
                    if (c.failed(it)) continue;
                    return;
                };
                const every = c.options.determinism_check_every;
                if (every != 0 and it % every == 0) {
                    const h2 = (try child(c, seed, it, false)) orelse {
                        if (c.failed(it)) continue;
                        return;
                    };
                    if (h1 != h2) {
                        if (c.failed(it)) continue;
                        return;
                    }
                }
            }
        }

        /// Forks one iteration. Returns its trace hash, or null if it failed
        /// or crashed.
        /// `counted`: the iteration's own run (its security tallies are
        /// imported), not the determinism re-run.
        fn child(c: *Ctx, seed: u64, it: u32, counted: bool) !?u64 {
            const s = c.env.sim;
            switch (try forkserver.fork()) {
                .child => |fd| {
                    child_fd = fd;
                    s.child_abort = childAbort;
                    s.config.report = false;
                    // Report only this child's counts: the parent already has its own.
                    s.catalog.resetCounts();
                    s.reseed(seed);
                    c.env.seed = seed;
                    c.env.iteration = it;
                    s.iteration = it;
                    var result: anyerror!void = if (startAutoChaos(c.env)) body(c.env) else |err| err;
                    s.endRunChecks();
                    result = withExpectations(s, result);
                    if (result) |_| {
                        if (s.daemon_error) |e| result = e;
                    } else |_| {}
                    if (result) |_| {
                        if (c.options.leak_check) result = expectNoLeaksExcluding(s, s.current);
                    } else |_| {}
                    const outcome_word: u64 = if (result) |_| 0 else |err| @intFromError(err);
                    // The child's copy of the receive buffer is free scratch.
                    const sec_bytes = c.buf[c.buf.len - sec_seam.fork_bytes_max ..];
                    const sec_len = s.secForkExport(sec_bytes);
                    const msg: ForkMessage = .{
                        .failed = if (result) |_| 0 else |_| 1,
                        .catalog_len = @intCast(s.catalog.len),
                        .trace_hash = decide.mix(s.trace.hash, outcome_word),
                        .sec_len = @intCast(sec_len),
                        .limits_hit = s.limits_hit,
                    };
                    forkserver.writeAll(fd, std.mem.asBytes(&msg));
                    for (s.catalog.entries[0..s.catalog.len]) |e| {
                        const w: WireEntry = .{ .name_ptr = @intFromPtr(e.name.ptr), .name_len = e.name.len, .kind = @backingInt(e.kind), .reached = e.reached_count, .true_count = e.true_count };
                        forkserver.writeAll(fd, std.mem.asBytes(&w));
                    }
                    forkserver.writeAll(fd, sec_bytes[0..sec_len]);
                    forkserver.exitNow(0);
                },
                .parent => |p| {
                    const n = forkserver.readAll(p.fd, c.buf);
                    forkserver.close(p.fd);
                    _ = forkserver.wait(p.pid);
                    if (n < @sizeOf(ForkMessage)) {
                        c.crashed = true;
                        return null;
                    }
                    const msg = std.mem.bytesToValue(ForkMessage, c.buf[0..@sizeOf(ForkMessage)]);
                    s.noteLimits(msg.limits_hit);
                    // Assertion names are string literals: same address in
                    // the child and here.
                    var off: usize = @sizeOf(ForkMessage);
                    for (0..msg.catalog_len) |_| {
                        if (off + @sizeOf(WireEntry) > n) break;
                        const w = std.mem.bytesToValue(WireEntry, c.buf[off..][0..@sizeOf(WireEntry)]);
                        off += @sizeOf(WireEntry);
                        const name: [*]const u8 = @ptrFromInt(w.name_ptr);
                        s.catalog.merge(.{ .name = name[0..w.name_len], .kind = @fromBackingInt(@intCast(w.kind)), .reached_count = w.reached, .true_count = w.true_count });
                    }
                    // The run's security tallies (failing runs count too).
                    if (counted and msg.sec_len > 0 and off + msg.sec_len <= n) {
                        const tallies = c.buf[off..][0..msg.sec_len];
                        if (c.relay) |r| try r.add(tallies) else s.secForkImport(tallies);
                    }
                    if (msg.failed != 0) return null;
                    return msg.trace_hash;
                },
            }
        }
    };
}

/// Runs iterations `[first, end)` with one warm-up per persona and a forked
/// child per iteration. Returns the lowest failing iteration, if any.
fn forkRange(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, first: u32, end: u32, step: u32, found: ?*FoundRuns, relay: ?*SecRelay) !?u32 {
    const Server = ForkServer(body);
    const buf = try gpa.alloc(u8, @sizeOf(ForkMessage) + @as(usize, options.limits.assertions_max) * @sizeOf(WireEntry) + sec_seam.fork_bytes_max);
    defer gpa.free(buf);
    var best: ?u32 = null;
    for (options.personas, 0..) |persona, pi| {
        s.beginRun(s.setup_seed.?, persona);
        var env = Env.init(s, first);
        var ctx: Server.Ctx = .{ .env = &env, .options = options, .persona_index = pi, .first = first, .step = step, .end = if (best) |b| b else end, .buf = buf, .found = found, .relay = relay };
        const r = s.drive(Server.call, &ctx);
        s.endRun();
        try r.outcome; // the setup itself failed
        if (ctx.crashed) {
            const it = ctx.failed_at.?;
            if (s.config.report) std.debug.print("tardis: iteration {d} crashed its forked child (persona={s}); replay with:  TARDIS_SEED=0x{x:0>16} TARDIS_PERSONA={s} {s}\n", .{ it + 1, @tagName(persona), runSeed(options.campaign_seed, it, pi), @tagName(persona), replayCommand() });
            return error.ChildCrashed;
        }
        if (ctx.failed_at) |f| best = if (best) |b| @min(b, f) else f;
    }
    return best;
}

const WorkerMessage = extern struct {
    /// 0: passed, 1: failed at `failed_at`, 2: a child crashed, 3: error.
    status: u8,
    failed_at: u32,
    catalog_len: u32,
    /// `keep_going`: the worker's failing runs, sent after the catalog.
    found_len: u32 = 0,
    found_total: u32 = 0,
    /// Bytes of forwarded security tallies (`SecRelay`), sent last.
    sec_len: u32 = 0,
};

/// Multi-core fork server: forks `options.workers` single-threaded worker
/// processes (never threads: a child forked from a multi-threaded process
/// could inherit a held allocator lock). Worker `w` runs iterations
/// `first + w, first + w + W, ...` with its own per-iteration fork server
/// and reports its first failure. Each worker's first failure is the lowest
/// in its stride, so the minimum over workers is the campaign's lowest
/// failing iteration, independent of timing.
fn forkWorkers(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, first: u32, end: u32, found: ?*FoundRuns) !?u32 {
    const workers = options.workers;
    const pids = try gpa.alloc(i32, workers);
    defer gpa.free(pids);
    const fds = try gpa.alloc(forkserver.Fd, workers);
    defer gpa.free(fds);
    var started: usize = 0;
    for (0..workers) |w| {
        switch (try forkserver.fork()) {
            .child => |fd| {
                s.catalog.resetCounts(); // report only this worker's counts
                var msg: WorkerMessage = .{ .status = 0, .failed_at = 0, .catalog_len = 0 };
                var mine: FoundRuns = .{};
                var relay: SecRelay = .{ .gpa = gpa };
                defer relay.deinit();
                if (forkRange(gpa, s, body, options, first + @as(u32, @intCast(w)), end, workers, if (found != null) &mine else null, &relay)) |lowest| {
                    if (lowest) |f| {
                        msg.status = 1;
                        msg.failed_at = f;
                    }
                } else |err| {
                    msg.status = if (err == error.ChildCrashed) 2 else 3;
                }
                msg.catalog_len = @intCast(s.catalog.len);
                msg.found_len = mine.len;
                msg.found_total = mine.total;
                msg.sec_len = @intCast(relay.bytes.items.len);
                forkserver.writeAll(fd, std.mem.asBytes(&msg));
                for (s.catalog.entries[0..s.catalog.len]) |e| {
                    const wire: WireEntry = .{ .name_ptr = @intFromPtr(e.name.ptr), .name_len = e.name.len, .kind = @backingInt(e.kind), .reached = e.reached_count, .true_count = e.true_count };
                    forkserver.writeAll(fd, std.mem.asBytes(&wire));
                }
                forkserver.writeAll(fd, std.mem.sliceAsBytes(mine.runs[0..mine.len]));
                forkserver.writeAll(fd, relay.bytes.items);
                forkserver.exitNow(0);
            },
            .parent => |p| {
                pids[w] = p.pid;
                fds[w] = p.fd;
                started += 1;
            },
        }
    }
    const buf = try gpa.alloc(u8, @sizeOf(WorkerMessage) + @as(usize, options.limits.assertions_max) * @sizeOf(WireEntry) + FailureLog.entries_max * @sizeOf(FoundRuns.Run));
    defer gpa.free(buf);
    var best: ?u32 = null;
    var crashed = false;
    var errored = false;
    for (0..started) |w| {
        const n = forkserver.readAll(fds[w], buf);
        defer {
            forkserver.close(fds[w]);
            _ = forkserver.wait(pids[w]);
        }
        if (n < @sizeOf(WorkerMessage)) {
            errored = true;
            continue;
        }
        const msg = std.mem.bytesToValue(WorkerMessage, buf[0..@sizeOf(WorkerMessage)]);
        switch (msg.status) {
            1 => best = if (best) |b| @min(b, msg.failed_at) else msg.failed_at,
            2 => crashed = true,
            3 => errored = true,
            else => {},
        }
        var off: usize = @sizeOf(WorkerMessage);
        for (0..msg.catalog_len) |_| {
            if (off + @sizeOf(WireEntry) > n) break;
            const wire = std.mem.bytesToValue(WireEntry, buf[off..][0..@sizeOf(WireEntry)]);
            off += @sizeOf(WireEntry);
            const name: [*]const u8 = @ptrFromInt(wire.name_ptr);
            s.catalog.merge(.{ .name = name[0..wire.name_len], .kind = @fromBackingInt(@intCast(wire.kind)), .reached_count = wire.reached, .true_count = wire.true_count });
        }
        if (found) |all| {
            var theirs: FoundRuns = .{};
            for (0..@min(msg.found_len, FailureLog.entries_max)) |_| {
                if (off + @sizeOf(FoundRuns.Run) > n) break;
                theirs.add(std.mem.bytesToValue(FoundRuns.Run, buf[off..][0..@sizeOf(FoundRuns.Run)]));
                off += @sizeOf(FoundRuns.Run);
            }
            theirs.total = @max(theirs.total, msg.found_total);
            all.merge(&theirs);
        } else off += @as(usize, msg.found_len) * @sizeOf(FoundRuns.Run);
        // The worker's children's security tallies: what did not fit in
        // `buf` is still in the pipe.
        if (msg.sec_len > 0 and off <= n) {
            const tallies = try gpa.alloc(u8, msg.sec_len);
            defer gpa.free(tallies);
            const have = @min(n - off, tallies.len);
            @memcpy(tallies[0..have], buf[off..][0..have]);
            const got = have + forkserver.readAll(fds[w], tallies[have..]);
            SecRelay.importAll(s, tallies[0..got]);
        }
    }
    if (crashed) return error.ChildCrashed;
    // A worker that could not run (setup failed, out of resources):
    // reproduce on this process, where the error surfaces normally.
    if (errored) return first;
    return best;
}

/// Runs `body` once with `seed` and returns its trace hash (for tests and
/// cross-host determinism checks).
pub fn traceHash(gpa: Allocator, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, options: Options) !u64 {
    const s = try Sim.create(gpa, simConfig(options));
    defer s.destroy();
    applySetup(s, options);
    const out = runOnce(s, body, seed, persona, null, options.leak_check);
    try out.result;
    return out.trace_hash;
}

/// Runs `body` once and writes the run's events to `w` as a Chrome trace
/// (JSON; open it in Perfetto or `chrome://tracing`): one track per task,
/// virtual time. The run is `Options.replay`'s token if there is one, else
/// `seed` and `persona`. The trace holds the last
/// `options.limits.trace_ring_len` events (64 by default: raise it for a
/// whole run). Returns the run's error after writing, so a failing run is
/// traced too.
pub fn traceJson(gpa: Allocator, comptime body: fn (*Env) anyerror!void, seed: u64, persona: Persona, options: Options, w: *std.Io.Writer) !void {
    const s = try Sim.create(gpa, simConfig(options));
    defer s.destroy();
    applySetup(s, options);
    s.config.report = false;
    var tok: ?shrink.Token = if (options.replay) |text| shrink.parseToken(gpa, text) catch return error.BadReplayToken else null;
    defer if (tok) |*t| t.deinit(gpa);
    const run_seed = if (tok) |t| t.seed else seed;
    const run_persona = if (tok) |t| std.meta.stringToEnum(Persona, t.persona) orelse return error.BadReplayToken else persona;
    const overlay: decide.Overlay = if (tok) |t| t.overlay() else .{};
    if (tok != null) s.overlay = &overlay;
    const out = runOnce(s, body, run_seed, run_persona, null, options.leak_check);
    s.overlay = null;
    try s.writeChromeTrace(w);
    try out.result;
}

// ===========================================================================
// Bounded exhaustive exploration (plan2.md §7.2)

/// Bounds for `exhaustive`: how deep and how wide it enumerates, and
/// which reductions it may use.
pub const ExhaustiveOptions = struct {
    /// Branchable decisions per execution that are enumerated; later ones
    /// take their benign value (0: no fault, no preemption, first choice).
    depth_max: u16 = 12,
    /// Draws with more outcomes than this are not enumerated (they take
    /// their benign value and make the result incomplete).
    outcomes_max: u32 = 4,
    /// Executions before giving up (the result is then incomplete).
    executions_max: u32 = 1 << 16,
    /// Keyed draws recorded per execution.
    draws_max: u32 = 4096,
    /// Partial-order reduction: an execution that runs two steps in an
    /// order whose result the other order gives too is not extended, since
    /// the search also runs that other order. Two steps are taken to
    /// commute when they run on different nodes, neither wakes the other's
    /// task, they touch no common datagram inbox, and neither does anything
    /// else that reaches beyond its node (streams, spawns, crashes, links,
    /// futexes, clock steps count as reaching every node). This assumes
    /// that tasks on different nodes share no memory except through the
    /// simulator. An oracle's history in test memory is such memory: one
    /// recorded through the simulator (`Env.linRecorder`, revision 194)
    /// makes every step that records an event dependent with every other.
    /// With a security layer attached no step commutes, so nothing is
    /// pruned.
    reduce: bool = false,
    /// State merging: an execution that reaches, before a scheduling
    /// choice, a state another execution reached with as many decisions
    /// left or more, is not extended from there, since the search runs
    /// everything after that state from the other one. States are compared
    /// by what each node and each datagram inbox has seen (`Sim.History`),
    /// so two executions merge when they did the same things in another
    /// order. Same assumption as `reduce`, which it goes beyond (not only
    /// adjacent steps): a history recorded through `Env.linRecorder` is
    /// part of the state compared, one in test memory is not. After a store
    /// weaker than `.seq_cst` (`tardis.atomic`) nothing in that execution
    /// merges: which tasks have seen it is not compared. With a
    /// security layer attached nothing merges. Experimental (docs/stability.md).
    merge: bool = false,
    /// The most preemptions an execution takes: a task stopped at a
    /// simulated operation where it could have gone on. Null: they are
    /// decisions like any other. With a number, a point where no preemption
    /// is taken does not count towards `depth_max`, a preemption taken
    /// does, and every task may be picked at every scheduling choice,
    /// however many there are (`outcomes_max` does not apply to it). What
    /// the scheduler picks where a task blocks is not a preemption and is
    /// always enumerated. Most ordering bugs need one or two. For a fixed
    /// number, the executions grow as a power of the length of the run,
    /// not exponentially. Not with `reduce`: the order it keeps of two
    /// steps may need a preemption more than the one it leaves out.
    /// Experimental (docs/stability.md).
    preemptions_max: ?u16 = null,
    /// The most faults an execution takes: draws that are yes or no, of a
    /// fault rate, of `Env.allocator` out of memory, of a rule's chance.
    /// Null: decisions like any other. With a number, a fault not taken
    /// does not count towards `depth_max`. What a crash keeps, and what
    /// chaos does, are not counted here and stay enumerated. Not with
    /// `reduce`. Experimental (docs/stability.md).
    faults_max: ?u16 = null,
    persona: Persona = .linux_ext4,
    seed: u64 = 0,
};

/// What `exhaustive` did: how much it ran, what it could not
/// enumerate, and whether the result is complete within its bounds.
pub const ExhaustiveResult = struct {
    executions: u32 = 0,
    /// The most branchable decisions any execution made (those that count
    /// towards `depth_max`).
    depth_seen: u32 = 0,
    /// Draws inside the depth window that could not be enumerated: raw
    /// values (`fuzz`, `random`) and draws wider than `outcomes_max`.
    unenumerated: u32 = 0,
    /// What those draws decide (not counted: draws past `draws_max`).
    unenumerated_classes: std.EnumSet(DrawClass) = .empty,
    /// Some execution made a draw past the window, which took its benign
    /// value: more than `depth_max` branchable decisions, or a raw or wide
    /// draw after the `depth_max`-th, or more draws than `draws_max`. When
    /// false, every draw of every execution was inside the window
    /// (revision 173: a raw or wide draw right after the window used to
    /// leave it false).
    depth_bounded: bool = false,
    /// `preemptions_max` left something out: an execution that had taken
    /// that many could have taken another. When false, and the search is
    /// `complete` and not `depth_bounded`, no schedule was left out.
    preemption_bounded: bool = false,
    /// The same for `faults_max`.
    fault_bounded: bool = false,
    /// `executions_max` was reached with executions left to run.
    truncated: bool = false,
    /// Executions that say nothing either way about the code under test:
    /// one that ended on a stray system call (not extended past it), one
    /// whose oracle ran out of budget (`error.LinearizabilityUnknown`), and
    /// one that passed although the simulator refused a call or reached
    /// one of its own limits, which can make a run pass. A run that failed
    /// otherwise is the `failure`, limit or no limit. They do not stop the
    /// search; any of them makes the result not `complete` (revision 176).
    inconclusive: u32 = 0,
    /// The first inconclusive execution's error: `StraySyscall`,
    /// `LinearizabilityUnknown`, or, for one that passed, `SimulatorLimit`
    /// (a limit reached) or `RefusedCall` (a call refused).
    inconclusive_error: ?anyerror = null,
    inconclusive_token_buf: [ShrinkReport.token_bytes_max]u8 = undefined,
    inconclusive_token_len: usize = 0,
    /// With `reduce`: alternatives not run because an execution that
    /// orders two commuting steps the other way covers them.
    pruned: u32 = 0,
    /// With `merge`, or `VerifyOptions.skip`: executions not extended past
    /// a state already reached.
    merged: u32 = 0,
    /// True when every combination of outcomes of the first `depth_max`
    /// branchable decisions was run and passed, no draw in that window was
    /// unenumerated, no execution was inconclusive, and `executions_max`
    /// was not reached. Only with `depth_bounded` false does it speak of
    /// whole executions rather than their first decisions. "Complete" is
    /// relative to the simulated model and to the depth bound. With
    /// `reduce`, "was run" includes "or differs from one that was run only
    /// in the order of commuting steps"; when `depth_bounded` is also
    /// true, the two orders may put different decisions past the bound.
    /// With `preemptions_max` or `faults_max`, "every combination" is
    /// every one with at most that many (`preemption_bounded`,
    /// `fault_bounded`).
    complete: bool = false,
    /// The first failing execution, if any (exploration stops there).
    /// `error.NonDeterministic` when an execution did not repeat: a child
    /// that did not make its parent's first decisions again, or a sampled
    /// re-run whose trace differed (revision 174).
    failure: ?anyerror = null,
    /// Its replay token (`TARDIS_REPLAY`), when it fits.
    token_buf: [ShrinkReport.token_bytes_max]u8 = undefined,
    token_len: usize = 0,

    /// The failing execution's replay token; empty when nothing failed or it
    /// did not fit.
    pub fn token(r: *const ExhaustiveResult) []const u8 {
        return r.token_buf[0..r.token_len];
    }

    /// The first inconclusive execution's replay token, when it fits.
    pub fn inconclusiveToken(r: *const ExhaustiveResult) []const u8 {
        return r.inconclusive_token_buf[0..r.inconclusive_token_len];
    }
};

/// An execution's end that says nothing about the code under test
/// (`ExhaustiveResult.inconclusive`).
/// A run that failed otherwise is the failure, limit or no limit: a real
/// counterexample must not be lost because something unrelated was full.
fn inconclusiveEnd(s: *const Sim, result: anyerror!void) ?anyerror {
    if (result) |_| {} else |err| return switch (err) {
        error.LinearizabilityUnknown, error.StraySyscall => err,
        else => null,
    };
    if (s.limits_hit != 0) return error.SimulatorLimit;
    if (s.refused_calls != 0) return error.RefusedCall;
    return null;
}

fn noteInconclusive(result: *ExhaustiveResult, err: anyerror, x: ExhaustiveOptions, keys: []const u64, forced: []const decide.Forced) void {
    result.inconclusive += 1;
    if (result.inconclusive_error != null) return;
    result.inconclusive_error = err;
    if (shrink.formatToken(&result.inconclusive_token_buf, @tagName(x.persona), x.seed, keys, forced)) |t| result.inconclusive_token_len = t.len;
}

/// A draw's identity, for comparing an execution's first decisions with
/// its parent's.
fn domainHash(h: u64, d: decide.Domain) u64 {
    return decide.mix(decide.mix(h, d.key), @as(u64, @backingInt(d.kind)) << 56 ^ d.outcomes);
}

/// Where in its bounds an execution is after some of its draws: the
/// decisions that count towards `depth_max`, and the preemptions and
/// faults taken against their own bounds.
const Window = struct {
    depth: u32 = 0,
    preemptions: u32 = 0,
    faults: u32 = 0,

    const Use = enum {
        /// One outcome: nothing to choose.
        fixed,
        /// Cannot be enumerated.
        wide,
        /// Each outcome is an alternative.
        choice,
        preemption,
        fault,
    };

    fn use(x: *const ExhaustiveOptions, d: decide.Domain) Use {
        if (d.kind == .raw) return .wide;
        if (d.outcomes < 2) return .fixed;
        if (d.kind == .preempt and x.preemptions_max != null) return .preemption;
        if (d.isFault() and x.faults_max != null) return .fault;
        if (d.kind == .pick and x.preemptions_max != null) return .choice;
        if (d.kind == .latency) return .choice;
        return if (d.outcomes > x.outcomes_max) .wide else .choice;
    }

    fn pass(w: *Window, x: *const ExhaustiveOptions, d: decide.Domain) void {
        switch (use(x, d)) {
            .fixed, .wide => {},
            .choice => w.depth += 1,
            .preemption => if (d.outcome != 0) {
                w.depth += 1;
                w.preemptions += 1;
            },
            .fault => if (d.outcome != 0) {
                w.depth += 1;
                w.faults += 1;
            },
        }
    }

    /// Whatever may still be done after `other` may be done after `w`.
    fn covers(w: Window, other: Window) bool {
        return w.depth <= other.depth and w.preemptions <= other.preemptions and w.faults <= other.faults;
    }
};

test "a state is merged only into one reached with as much of every bound left" {
    const x: ExhaustiveOptions = .{ .preemptions_max = 2, .faults_max = 2 };
    const preempted: decide.Domain = .{ .key = 1, .kind = .preempt, .outcomes = 2, .outcome = 1, .stream = .schedule };
    const failed: decide.Domain = .{ .key = 2, .kind = .chance, .outcomes = 2, .outcome = 1, .stream = .fault };
    var a: Window = .{};
    var b: Window = .{};
    a.pass(&x, preempted);
    b.pass(&x, failed);
    // As deep as each other, and neither may do all the other may.
    try std.testing.expectEqual(a.depth, b.depth);
    try std.testing.expect(!a.covers(b) and !b.covers(a) and a.covers(a));
    // What is not taken uses nothing; without a bound it is a decision.
    var none: Window = .{};
    none.pass(&x, .{ .key = 1, .kind = .preempt, .outcomes = 2, .outcome = 0, .stream = .schedule });
    try std.testing.expectEqual(Window{}, none);
    none.pass(&.{}, .{ .key = 1, .kind = .preempt, .outcomes = 2, .outcome = 0, .stream = .schedule });
    try std.testing.expectEqual(@as(u32, 1), none.depth);
}

/// Runs every execution of `body` that differs in the outcomes of its
/// first `depth_max` branchable decisions (scheduling choices, `chance`
/// faults, booleans, small `uniform`s), depth first. Unforced decisions
/// take their benign value, so each execution is determined by the
/// outcomes forced on its prefix; children only vary decisions after the
/// parent's last forced one, so each execution runs once. This is
/// stateless model checking (no snapshots): each execution replays from
/// the start. `ExhaustiveOptions.reduce` and `merge` prune it;
/// `preemptions_max` and `faults_max` bound it further.
/// `error.ReduceWithBound`: `reduce` with one of those two.
pub fn exhaustive(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, x: ExhaustiveOptions) !ExhaustiveResult {
    const s = try exhaustiveSim(gpa, options);
    defer s.destroy();
    return exhaustiveOn(gpa, s, body, options, x, if (x.merge) .nodes else null, null);
}

fn exhaustiveSim(gpa: Allocator, options: Options) !*Sim {
    var config = simConfig(options);
    // What is enumerated is the random schedule's choice at each point;
    // priorities drawn from a million values would all be benign.
    config.schedule = .random;
    // After how many instructions a thread stops is not enumerated either.
    config.thread_preempt_ppm = 0;
    const s = try Sim.create(gpa, config);
    applySetup(s, options);
    s.config.report = false;
    return s;
}

/// The places in memory two tasks may share that `Skip.equivalent` keeps.
const order_places = 1 << 16;

/// `merge`: which states are one, null for none (`x.merge` is not looked
/// at). `failing`: given the failing execution's forced decisions, sorted.
fn exhaustiveOn(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, x: ExhaustiveOptions, merge: ?Sim.History.How, failing: ?*std.ArrayList(decide.Forced)) !ExhaustiveResult {
    if (x.reduce and (x.preemptions_max != null or x.faults_max != null)) return error.ReduceWithBound;
    var result: ExhaustiveResult = .{};
    // `Options.prime`'s run, before any log is installed: its draws are not
    // the first execution's, which its children must repeat (revision 174).
    if (s.config.prime) primeRun(s, body, x.persona);

    const log_buf = try gpa.alloc(decide.Domain, x.draws_max);
    defer gpa.free(log_buf);
    const step_buf = try gpa.alloc(Sim.Step, if (x.reduce) x.draws_max else 0);
    defer gpa.free(step_buf);
    const point_buf = try gpa.alloc(Sim.History.Point, if (merge != null) x.draws_max else 0);
    defer gpa.free(point_buf);
    const node_hashes = try gpa.alloc(u64, if (merge != null) options.nodes else 0);
    defer gpa.free(node_hashes);
    var orders: ?Sim.Orders = if (merge == .tasks) try .init(gpa, s.tasks.len, order_places) else null;
    defer if (orders) |*o| o.deinit(gpa);
    // A state's hash, and what was used of the bounds on a way to it.
    var states: std.AutoHashMapUnmanaged(u64, Window) = .empty;
    defer states.deinit(gpa);

    // A child must make its parent's first `prefix_len` draws again, the
    // last being the one it forces; `prefix_hash` is theirs.
    const Node = struct { forced: []decide.Forced, prefix_len: usize = 0, prefix_hash: u64 = 0 };
    var stack: std.ArrayList(Node) = .empty;
    defer {
        for (stack.items) |n| gpa.free(n.forced);
        stack.deinit(gpa);
    }
    try stack.append(gpa, .{ .forced = try gpa.alloc(decide.Forced, 0) });
    // Only forced decisions keep a value; every other draw is benign (0).
    const keep = try gpa.alloc(u64, x.depth_max);
    defer gpa.free(keep);

    while (stack.pop()) |node| {
        defer gpa.free(node.forced);
        if (result.executions == x.executions_max) {
            result.truncated = true;
            break;
        }
        var log = decide.DomainLog.init(log_buf);
        for (node.forced, 0..) |f, i| keep[i] = f.key;
        const keys = keep[0..node.forced.len];
        const overlay: decide.Overlay = .{ .keep = keys, .forced = node.forced };
        var steps = Sim.StepLog.init(step_buf);
        s.overlay = &overlay;
        s.domain_log = &log;
        var history = Sim.History.init(node_hashes, point_buf);
        s.step_log = if (x.reduce) &steps else null;
        if (merge) |how| {
            history.how = how;
            if (orders) |*o| {
                o.reset();
                history.orders = o;
                Sim.watching = s;
            }
            s.history = &history;
        }
        // Every execution is iteration 0, as a replay of its token is: a
        // body may read `env.iteration` (revision 196).
        const out = runOnce(s, body, x.seed, x.persona, 0, options.leak_check);
        s.domain_log = null;
        s.step_log = null;
        s.history = null;
        Sim.watching = null;
        // The program tells nothing of its memory, though it was built to.
        if (orders) |*o| if (o.accesses == 0) return error.NotInstrumented;
        const draws = log.slice();
        // A stray call ended the run where the simulator could not answer:
        // inconclusive, and nothing after it is the model's to enumerate.
        if (out.result) |_| {} else |err| if (err == error.StraySyscall) {
            s.overlay = null;
            result.executions += 1;
            noteInconclusive(&result, err, x, keys, node.forced);
            continue;
        }
        // The execution repeats (revision 174): its first draws are its
        // parent's, up to the one it forces, and a sample of executions run
        // again gives the same trace. A body that keeps state from one
        // execution to the next, or reads the host, fails here, rather than
        // silently making another execution than the one enumerated.
        const repeated = repeats: {
            if (node.prefix_len > 0) {
                if (draws.len < node.prefix_len) break :repeats false;
                var h: u64 = 0;
                for (draws[0..node.prefix_len]) |d| h = domainHash(h, d);
                if (h != node.prefix_hash) break :repeats false;
            }
            const every = options.determinism_check_every;
            if (every != 0 and result.executions % every == 0) {
                s.rerun = true;
                const again = runOnce(s, body, x.seed, x.persona, 0, options.leak_check);
                s.rerun = false;
                if (again.trace_hash != out.trace_hash) break :repeats false;
            }
            break :repeats true;
        };
        s.overlay = null;
        result.executions += 1;
        if (!repeated) {
            result.failure = error.NonDeterministic;
            if (shrink.formatToken(&result.token_buf, @tagName(x.persona), x.seed, keys, node.forced)) |t| result.token_len = t.len;
            return result;
        }
        if (inconclusiveEnd(s, out.result)) |err| {
            noteInconclusive(&result, err, x, keys, node.forced);
        } else if (out.result) |_| {} else |err| {
            result.failure = err;
            if (failing) |f| try f.appendSlice(gpa, node.forced);
            if (shrink.formatToken(&result.token_buf, @tagName(x.persona), x.seed, keys, node.forced)) |t| result.token_len = t.len;
            return result;
        }
        if (log.overflowed) {
            // Draws past `draws_max` were not looked at.
            result.unenumerated += 1;
            result.depth_bounded = true;
        }

        // Children vary only decisions after the last forced one.
        var from: usize = 0;
        for (draws, 0..) |d, i| {
            if (overlay.forcedValue(d.key) != null) from = i + 1;
        }
        // Reduction: the first step that could have run before its
        // predecessor with the same result. Every execution that shares
        // the draws up to that step's end shares the two steps, and is
        // covered by the one that runs them in the other order.
        var cut: usize = std.math.maxInt(usize);
        const logged = steps.slice();
        for (logged, 0..) |*b, k| {
            if (k == 0 or !b.redundantAfter(&logged[k - 1])) continue;
            cut = b.end_draws;
            break;
        }
        // Merging: the first state, after the forced decisions, that
        // another execution reached with at least as much of the window
        // left. Earlier states of this execution are recorded as its own.
        {
            var made: Window = .{}; // before the point
            var at: usize = 0;
            for (history.slice()) |p| {
                if (p.draws >= cut) break;
                while (at < p.draws and at < draws.len) : (at += 1) made.pass(&x, draws[at]);
                if (p.draws < from) continue;
                if (made.depth >= x.depth_max) break;
                const entry = try states.getOrPut(gpa, p.state);
                if (entry.found_existing and entry.value_ptr.covers(made)) {
                    cut = p.draws;
                    result.merged += 1;
                    break;
                }
                entry.value_ptr.* = made;
            }
        }
        var window: Window = .{};
        var prefix_hash: u64 = 0;
        for (draws, 0..) |d, i| {
            prefix_hash = domainHash(prefix_hash, d);
            const before = window;
            window.pass(&x, d);
            const inside = before.depth < x.depth_max;
            switch (Window.use(&x, d)) {
                .fixed => continue,
                .wide => {
                    if (!inside) {
                        // Past the window: it took its benign value only.
                        result.depth_bounded = true;
                    } else if (i >= from) {
                        result.unenumerated += 1;
                        result.unenumerated_classes.insert(d.class);
                    }
                    continue;
                },
                .choice => if (!inside) {
                    result.depth_bounded = true;
                    continue;
                },
                .preemption, .fault => |u| {
                    // Taken: forced by this execution, not an alternative.
                    if (d.outcome != 0) continue;
                    const spent, const most, const bounded = if (u == .preemption)
                        .{ before.preemptions, x.preemptions_max.?, &result.preemption_bounded }
                    else
                        .{ before.faults, x.faults_max.?, &result.fault_bounded };
                    if (spent >= most) {
                        bounded.* = true;
                        continue;
                    }
                    if (!inside) {
                        result.depth_bounded = true;
                        continue;
                    }
                },
            }
            if (i < from) continue;
            if (i >= cut) {
                result.pruned += @intCast(d.outcomes - 1);
                continue;
            }
            var k: u64 = 1;
            while (k < d.outcomes) : (k += 1) {
                const child = try gpa.alloc(decide.Forced, node.forced.len + 1);
                @memcpy(child[0..node.forced.len], node.forced);
                child[node.forced.len] = .{ .key = d.key, .value = decide.valueFor(d.kind, d.outcomes, k) };
                std.mem.sort(decide.Forced, child, {}, struct {
                    fn lt(_: void, a: decide.Forced, b: decide.Forced) bool {
                        return a.key < b.key;
                    }
                }.lt);
                try stack.append(gpa, .{ .forced = child, .prefix_len = i + 1, .prefix_hash = prefix_hash });
            }
        }
        result.depth_seen = @max(result.depth_seen, window.depth);
    }
    result.complete = !result.truncated and result.unenumerated == 0 and result.inconclusive == 0;
    return result;
}

// ===========================================================================
// Verdicts (plan4.md M2)

/// The version of TARDIS, as in `build.zig.zon`. Experimental
/// (docs/stability.md).
pub const version = "0.0.0";

/// Bounds for `verify`. There is no `reduce` or `merge` here: both assume
/// that tasks on different nodes share no memory except through the
/// simulator, which a verdict cannot check (`skip` assumes no such thing).
/// Experimental (docs/stability.md).
pub const VerifyOptions = struct {
    /// Which executions are not gone on with, because another has been in
    /// the same state (revision 223). The verdict is the one `.nothing`
    /// gives, but where that gives none for want of `executions_max`.
    skip: Skip = .repeats,
    /// As `ExhaustiveOptions.depth_max`.
    depth_max: u16 = 16,
    /// As `ExhaustiveOptions.outcomes_max`.
    outcomes_max: u32 = 4,
    /// As `ExhaustiveOptions.preemptions_max`; null counts them towards
    /// `depth_max` and nothing else.
    preemptions_max: ?u16 = 2,
    /// As `ExhaustiveOptions.faults_max`; null likewise.
    faults_max: ?u16 = 2,
    executions_max: u32 = 1 << 16,
    draws_max: u32 = 4096,
    persona: Persona = .linux_ext4,
    seed: u64 = 0,
    /// Names of `sometimes` assertions some execution must make true. One
    /// that an execution reached counts without being named here; one that
    /// no execution ever reached is known only from this list.
    witnesses: []const []const u8 = &.{},
};

/// `VerifyOptions.skip`. Experimental (docs/stability.md).
pub const Skip = enum {
    /// None: every execution is run.
    nothing,
    /// One that has gone the same way as another, step for step: a task
    /// was stopped, and was the one to go on. Nothing is assumed.
    repeats,
    /// Also one in which the same steps ran in another order, if no two
    /// that changed places use one thing that either changes: the same
    /// memory, lock, future, file or socket. Which memory they use, the
    /// program tells: it has to be a test built with `addRaceTest`, whose
    /// root exports `tardis_sec.exportSanitizer()`
    /// (`error.NotInstrumented`). `Assumptions` says what such a program
    /// does not tell. Files and sockets of one node are one thing here, and
    /// what may matter to all nodes (a stream, a crash, a link) orders
    /// everything, so it is tasks that share memory, locks and queues that
    /// gain by it. Not in system-call mode, where nothing is skipped, nor
    /// with a security layer, a rule, a targeted fault or
    /// `Env.expectProgress`, or once a store weaker than `.seq_cst` was made
    /// through `tardis.atomic`.
    equivalent,
};

/// Whether this program is a test built with `addRaceTest`, which tells
/// what memory it uses (`Skip.equivalent`). Experimental
/// (docs/stability.md).
pub const instrumented = @hasDecl(@import("root"), "tardis_std_instrumented");

/// What `verify` found, and what it rests on. Experimental
/// (docs/stability.md).
pub const Verdict = struct {
    verdict: Kind,
    /// Why it is not `proved_within_bounds`; empty when it is, or when it
    /// is `disproved`.
    reasons: std.EnumSet(Reason) = .empty,
    search: ExhaustiveResult,
    /// With `disproved`: the failing execution.
    counterexample: ?Counterexample = null,
    /// `sometimes` assertions that held in some execution.
    witnesses_hit: u32 = 0,
    /// Those that held in none, and `VerifyOptions.witnesses` never
    /// reached: the first `missing_max` (`witnessesMissing`).
    missing_buf: [missing_max][]const u8 = undefined,
    witnesses_missing: u32 = 0,
    assumptions: Assumptions,

    /// The most missing witnesses that are named.
    pub const missing_max = 32;

    /// What the search came to.
    pub const Kind = enum {
        /// Every execution within the bounds was run whole and passed. It
        /// speaks of the simulated model under `assumptions`, not of the
        /// real system.
        proved_within_bounds,
        /// An execution failed, and failed again when replayed.
        disproved,
        /// Some execution says nothing either way, or did not repeat.
        inconclusive,
        /// No execution failed, and something was left out (`reasons`).
        not_refuted,
    };

    /// Why nothing is proved.
    pub const Reason = enum {
        /// `executions_max` was reached.
        executions_max,
        /// An execution was longer than `depth_max` or `draws_max`.
        depth_max,
        /// A draw had more outcomes than `outcomes_max`, or any 64-bit
        /// value (`ExhaustiveResult.unenumerated_classes` says of what).
        wide_draw,
        /// `ExhaustiveResult.inconclusive` executions.
        inconclusive_run,
        /// An execution did not repeat (`error.NonDeterministic`), or a
        /// failure did not come back.
        not_deterministic,
        /// `Options.determinism_check_every` is 0: nothing was run twice.
        determinism_unchecked,
        /// A `sometimes` held in no execution: the property may hold only
        /// because the case it is about never came up.
        witness_missing,
        /// System-call mode: a crash dropped a task inside a system call,
        /// so a C library's state may have passed from one execution to
        /// the next (`droppedInCallSeed`).
        carried_c_state,
    };

    /// An execution that failed, and how to run it again.
    pub const Counterexample = struct {
        err: anyerror,
        /// The draws it needs that are not benign, by what they decide.
        /// What the body does itself (a crash it calls for, a fault it
        /// injects) is not a draw and not listed.
        uses: std.EnumSet(DrawClass) = .empty,
        preemptions: u32 = 0,
        faults: u32 = 0,
        /// It reached a limit of the simulator or called something the
        /// simulator refuses: look there first, the failure may be the
        /// simulator's.
        simulator_limit: bool = false,
        token_buf: [ShrinkReport.token_bytes_max]u8 = undefined,
        token_len: usize = 0,

        /// The shrunk replay token (`TARDIS_REPLAY`, `Options.replay`);
        /// empty when it did not fit.
        pub fn token(c: *const Counterexample) []const u8 {
            return c.token_buf[0..c.token_len];
        }
    };

    /// What the verdict takes as given: the bounds, and the options that
    /// decide what an execution can draw at all. A rate of 0 means the
    /// fault never happens, one of 1,000,000 that it always does; any
    /// other rate means both were run.
    pub const Assumptions = struct {
        tardis_version: []const u8 = version,
        depth_max: u16,
        outcomes_max: u32,
        preemptions_max: ?u16,
        faults_max: ?u16,
        persona: Persona,
        seed: u64,
        skip: Skip,
        nodes: u8,
        processors: u8,
        /// `Options.chaos` and `Options.setup` were given.
        chaos: bool,
        setup: bool,
        preempt_ppm: Ppm,
        async_inline_ppm: Ppm,
        swarm: bool,
        latency_classes: bool,
        determinism_check_every: u32,
        leak_check: bool,
        syscall_mode: bool,
        /// Whether a real system call would have been noticed
        /// (`Options.trap_syscalls`).
        syscalls_trapped: bool,
        security_layer: bool,
        faults: FaultOptions,
        net: NetOptions,
        /// What holds of every verdict.
        always: []const []const u8 = &standing,

        const standing = [_][]const u8{
            "computing takes no time: a deadline never passes while some task could still run, so a timeout too short for the work before it is not found",
            "the body keeps nothing in the process's memory from one execution to the next",
            "a store weaker than seq_cst is seen late as on x86, not reordered as on ARM, and cmpxchgWeak never fails for nothing",
            "tasks switch only at simulated operations and tardis.atomic: a data race between two of them is not explored",
            "after a crash a file's length is the current or the durable one, never one between",
            "liveness is checked only as far as the body's own bounds in time or steps",
            "inputs the body does not draw are the ones it was written with",
            "the persona's rules are taken as they are: no evidence for each is cited",
        };
    };

    /// The missing witnesses that are named.
    pub fn witnessesMissing(v: *const Verdict) []const []const u8 {
        return v.missing_buf[0..@min(v.witnesses_missing, missing_max)];
    }

    /// The verdict in words, a line for each thing it says.
    pub fn write(v: *const Verdict, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const r = &v.search;
        const a = &v.assumptions;
        try w.print("verdict: {t} ({d} executions, up to {d} decisions of {d})\n", .{ v.verdict, r.executions, r.depth_seen, a.depth_max });
        if (v.counterexample) |*c| {
            try w.print("  failed with error.{s}", .{@errorName(c.err)});
            var it = c.uses.iterator();
            var first = true;
            while (it.next()) |u| : (first = false) try w.print("{s}{t}", .{ if (first) "; it needs: " else ", ", u });
            try w.writeAll(if (first) "; it needs no fault and no unusual order\n" else "\n");
            if (c.simulator_limit) try w.writeAll("  it reached a limit of the simulator, or a call the simulator refuses: the failure may be the simulator's\n");
            if (c.token_len > 0) try w.print("  replay with: TARDIS_REPLAY={s}\n", .{c.token()});
        }
        var reasons = v.reasons.iterator();
        while (reasons.next()) |reason| switch (reason) {
            .executions_max => try w.writeAll("  not all run: executions_max was reached\n"),
            .depth_max => try w.writeAll("  not whole: some execution went past depth_max or draws_max\n"),
            .wide_draw => {
                try w.print("  {d} draws had too many outcomes to run each, of:", .{r.unenumerated});
                var it = r.unenumerated_classes.iterator();
                while (it.next()) |u| try w.print(" {t}", .{u});
                try w.writeAll(if (r.unenumerated_classes.contains(.latency) and !a.latency_classes) " (for latency: Options.latency_classes, or a fixed one)\n" else " (outcomes_max may be too small)\n");
            },
            .inconclusive_run => try w.print("  {d} executions say nothing, the first with error.{s}: TARDIS_REPLAY={s}\n", .{ r.inconclusive, if (r.inconclusive_error) |e| @errorName(e) else "?", r.inconclusiveToken() }),
            .not_deterministic => try w.print("  an execution did not repeat: TARDIS_REPLAY={s}\n", .{r.token()}),
            .determinism_unchecked => try w.writeAll("  no execution was run twice (determinism_check_every is 0)\n"),
            .witness_missing => for (v.witnessesMissing()) |name| try w.print("  never held: sometimes(\"{s}\")\n", .{name}),
            .carried_c_state => try w.writeAll("  a task was dropped inside a system call: a C library's state may have carried over\n"),
        };
        if (v.verdict == .proved_within_bounds and v.witnesses_hit == 0) try w.writeAll("  no sometimes() says that the case the property is about came up\n");
        try w.print("  assuming: persona {t}, {d} node(s), ", .{ a.persona, a.nodes });
        if (a.preempt_ppm == 0 and !a.security_layer) {
            try w.writeAll("no preemption (preempt_ppm is 0), ");
        } else if (a.preemptions_max != null and r.preemption_bounded) {
            try w.print("at most {d} preemption(s), ", .{a.preemptions_max.?});
        } else try w.writeAll("any preemption, ");
        if (a.faults_max != null and r.fault_bounded) try w.print("at most {d} fault(s), ", .{a.faults_max.?}) else try w.writeAll("any of the faults the options allow, ");
        try w.print("tardis {s}\n", .{a.tardis_version});
        inline for (@typeInfo(FaultOptions).@"struct".field_names) |name| {
            if (comptime !std.mem.endsWith(u8, name, "_ppm")) continue;
            if (@field(a.faults, name) == decide.ppm_one) try w.print("  assuming: faults.{s} is 1,000,000: every operation it applies to fails, and that is not counted as a fault\n", .{name});
        }
        if (a.latency_classes) try w.writeAll("  assuming: a latency is the least, the greatest, or just before, at or just after something due\n");
        if (!a.syscalls_trapped) try w.writeAll("  assuming: the code makes no real system call (trap_syscalls was off)\n");
        if (a.skip == .equivalent) try w.writeAll("  assuming: all memory two tasks share is used by code built to say so: not by assembly, not by a module or a library built without (sanitize_thread = false), and not by @atomicRmw with .Max or .Min, or on a float, alone\n");
        for (a.always) |text| try w.print("  assuming: {s}\n", .{text});
    }

    /// The verdict as one JSON object, for a tool to keep or compare.
    pub fn writeJson(v: *const Verdict, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const r = &v.search;
        var j: std.json.Stringify = .{ .writer = w, .options = .{} };
        try j.beginObject();
        try j.objectField("verdict");
        try j.write(v.verdict);
        try j.objectField("reasons");
        try writeSet(&j, v.reasons);
        try j.objectField("counterexample");
        if (v.counterexample) |*c| {
            try j.beginObject();
            try j.objectField("error");
            try j.write(@errorName(c.err));
            try j.objectField("uses");
            try writeSet(&j, c.uses);
            try j.objectField("preemptions");
            try j.write(c.preemptions);
            try j.objectField("faults");
            try j.write(c.faults);
            try j.objectField("simulator_limit");
            try j.write(c.simulator_limit);
            try j.objectField("token");
            try j.write(c.token());
            try j.endObject();
        } else try j.write(null);
        try j.objectField("search");
        try j.write(.{
            .executions = r.executions,
            .depth_seen = r.depth_seen,
            .unenumerated = r.unenumerated,
            .inconclusive = r.inconclusive,
            .preemption_bounded = r.preemption_bounded,
            .fault_bounded = r.fault_bounded,
            .merged = r.merged,
        });
        try j.objectField("unenumerated_classes");
        try writeSet(&j, r.unenumerated_classes);
        try j.objectField("witnesses_hit");
        try j.write(v.witnesses_hit);
        try j.objectField("witnesses_missing");
        try j.write(v.witnessesMissing());
        try j.objectField("assumptions");
        try j.write(v.assumptions);
        try j.endObject();
    }

    fn writeSet(j: *std.json.Stringify, set: anytype) std.Io.Writer.Error!void {
        try j.beginArray();
        var it = set.iterator();
        while (it.next()) |e| try j.write(e);
        try j.endArray();
    }
};

/// Runs `body` on every execution within the bounds and says what that
/// shows: `proved_within_bounds`, `disproved` with a shrunk
/// counterexample that was run again, `inconclusive`, or `not_refuted` with
/// the reasons it is no more. The answer is about the simulated model, within
/// the bounds, under `Verdict.assumptions`. It is `exhaustive` with
/// everything it left out made visible; a proof needs a small
/// configuration (docs/guide.md, "Verdicts"), and `Options.swarm` off: the
/// ten classes it draws are ten decisions more, and leave out only what
/// "no fault taken" covers. `error.UnsupportedSchedule`: `Options.schedule`
/// is `.pct`, under which the counterexample's token would not replay.
/// Experimental (docs/stability.md).
pub fn verify(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options, x: VerifyOptions) !Verdict {
    if (options.schedule != .random) return error.UnsupportedSchedule;
    if (x.skip == .equivalent and !instrumented) return error.NotInstrumented;
    const s = try exhaustiveSim(gpa, options);
    defer s.destroy();
    var failing: std.ArrayList(decide.Forced) = .empty;
    defer failing.deinit(gpa);
    const result = try exhaustiveOn(gpa, s, body, options, .{
        .depth_max = x.depth_max,
        .outcomes_max = x.outcomes_max,
        .preemptions_max = x.preemptions_max,
        .faults_max = x.faults_max,
        .executions_max = x.executions_max,
        .draws_max = x.draws_max,
        .persona = x.persona,
        .seed = x.seed,
    }, switch (x.skip) {
        .nothing => null,
        .repeats => .whole,
        .equivalent => .tasks,
    }, &failing);
    var v: Verdict = .{
        .verdict = .not_refuted,
        .search = result,
        .assumptions = .{
            .depth_max = x.depth_max,
            .outcomes_max = x.outcomes_max,
            .preemptions_max = x.preemptions_max,
            .faults_max = x.faults_max,
            .persona = x.persona,
            .seed = x.seed,
            .skip = x.skip,
            .nodes = options.nodes,
            .processors = options.processors,
            .chaos = options.chaos != null,
            .setup = options.setup != null,
            .preempt_ppm = options.preempt_ppm,
            .async_inline_ppm = options.async_inline_ppm,
            .swarm = options.swarm,
            .latency_classes = options.latency_classes,
            .determinism_check_every = options.determinism_check_every,
            .leak_check = options.leak_check,
            .syscall_mode = s.config.emulate_syscalls,
            .syscalls_trapped = s.config.trap_syscalls and syscalls.supported,
            .security_layer = s.config.security != null,
            .faults = options.faults,
            .net = options.net,
        },
    };
    // The host could not run the body at all.
    if (result.failure) |err| if (err == error.SyscallModeUnsupported) return err;

    for (s.catalog.entries[0..s.catalog.len]) |e| {
        if (e.kind != .sometimes) continue;
        if (e.true_count > 0) v.witnesses_hit += 1 else noteMissing(&v, e.name);
    }
    for (x.witnesses) |name| {
        const known = for (s.catalog.entries[0..s.catalog.len]) |e| {
            if (e.kind == .sometimes and std.mem.eql(u8, e.name, name)) break true;
        } else false;
        if (!known) noteMissing(&v, name);
    }

    if (result.failure) |err| {
        if (err != error.NonDeterministic) v.counterexample = try counterexample(gpa, s, body, options, x, err, failing.items);
        if (v.counterexample != null) {
            v.verdict = .disproved;
        } else {
            v.reasons.insert(.not_deterministic);
            v.verdict = .inconclusive;
        }
        return v;
    }
    if (result.truncated) v.reasons.insert(.executions_max);
    if (result.depth_bounded) v.reasons.insert(.depth_max);
    // Draws past `draws_max` are `depth_max`'s.
    if (result.unenumerated_classes.count() > 0) v.reasons.insert(.wide_draw);
    if (result.inconclusive > 0) v.reasons.insert(.inconclusive_run);
    if (options.determinism_check_every == 0) v.reasons.insert(.determinism_unchecked);
    if (v.witnesses_missing > 0) v.reasons.insert(.witness_missing);
    if (s.config.emulate_syscalls and syscalls.droppedInCallSeed() != null) v.reasons.insert(.carried_c_state);
    v.verdict = if (result.inconclusive > 0)
        .inconclusive
    else if (v.reasons.count() == 0)
        .proved_within_bounds
    else
        .not_refuted;
    return v;
}

fn noteMissing(v: *Verdict, name: []const u8) void {
    if (v.witnesses_missing < Verdict.missing_max) v.missing_buf[v.witnesses_missing] = name;
    v.witnesses_missing += 1;
}

/// Runs the failing execution again, shrinks it (`Options.shrink`), and
/// says what it needs. Null when it does not fail again.
fn counterexample(gpa: Allocator, s: *Sim, comptime body: fn (*Env) anyerror!void, options: Options, x: VerifyOptions, target: anyerror, forced: []const decide.Forced) !?Verdict.Counterexample {
    s.rerun = true;
    defer s.rerun = false;
    const keys = try gpa.alloc(u64, forced.len);
    defer gpa.free(keys);
    for (keys, forced) |*k, f| k.* = f.key;

    const log_buf = try gpa.alloc(decide.Domain, x.draws_max);
    defer gpa.free(log_buf);
    var log = decide.DomainLog.init(log_buf);
    const run = struct {
        fn f(on: *Sim, o: *const decide.Overlay, l: ?*decide.DomainLog, leak_check: bool, vo: VerifyOptions) RunOutcome {
            on.overlay = o;
            on.domain_log = l;
            defer {
                on.overlay = null;
                on.domain_log = null;
            }
            return runOnce(on, body, vo.seed, vo.persona, null, leak_check);
        }
    }.f;
    const first = run(s, &.{ .keep = keys, .forced = forced }, null, options.leak_check, x);
    if (first.result) |_| return null else |err| if (err != target) return null;

    var sh = try shrink.Shrinker.init(gpa, keys, forced, if (options.shrink) options.shrink_runs_max else 0, options.shrink_decisions_max);
    defer sh.deinit();
    var budget: ShrinkBudget = .start(options.shrink_seconds_max, false);
    while (sh.next()) |c| {
        sh.result(runCandidate(s, body, x.seed, x.persona, c, target, first.finding, options.leak_check));
        budget.tick(&sh);
    }
    const last = run(s, &.{ .keep = sh.keep(), .forced = sh.forcedResult() }, &log, options.leak_check, x);
    if (last.result) |_| return null else |err| if (err != target) return null;
    var c: Verdict.Counterexample = .{ .err = target, .simulator_limit = s.limits_hit != 0 or s.refused_calls != 0 };
    for (log.slice()) |d| {
        if (d.outcome == 0) continue;
        c.uses.insert(d.class);
        if (d.kind == .preempt) c.preemptions += 1;
        if (d.isFault()) c.faults += 1;
    }
    if (shrink.formatToken(&c.token_buf, @tagName(x.persona), x.seed, sh.keep(), sh.forcedResult())) |t| c.token_len = t.len;
    return c;
}

// ===========================================================================
// sim: the while-loop form

/// The loop form of a campaign (`sim`): the test's own `while` loop runs
/// the iterations on the calling thread, without a task for the body. It has
/// no driver, so a deadlock panics instead of failing the run, and
/// `Env.expectProgress` does not watch.
pub const Simulation = struct {
    s: *Sim,
    gpa: Allocator,
    options: Options,
    iteration: u32,
    persona_index: usize,
    in_progress: bool,
    finished: bool,
    replay: ?u64,
    env: Env,
    /// A replay token being run (`Options.replay` or `TARDIS_REPLAY`).
    token: ?shrink.Token = null,
    token_text: ?[]u8 = null,
    token_overlay: decide.Overlay = .{},

    mode: Mode = .campaign,
    /// Set by `fail` during the current iteration.
    failure: ?anyerror = null,
    /// The campaign failure (being shrunk, or returned by `finish`).
    target: ?anyerror = null,
    seed: u64 = 0,
    failed_seed: u64 = 0,
    print: bool = true,
    rec_buf: []u64 = &.{},
    rec: decide.Recorder = undefined,
    shrinker: ?shrink.Shrinker = null,
    /// `Options.shrink_seconds_max`'s end, by the wall clock.
    shrink_deadline: ?i96 = null,
    overlay: decide.Overlay = .{},
    report: ShrinkReport = .{},

    const Mode = enum {
        campaign,
        /// Re-running the failure with a recorder: the decisions to shrink.
        recording,
        shrinking,
        /// The shrunk run, re-run so the trace ring shows it.
        final,
        stopped,
    };

    /// Starts the next iteration and returns its environment, or null when
    /// all iterations have run. The body runs on the caller's stack as the
    /// root task; a deadlock there panics with the replay seed.
    ///
    /// After an iteration reports a failure with `fail`, the next calls
    /// return *shrink candidates* of that iteration instead: the same seed
    /// with fewer and smaller decisions. Run the body on them exactly as on
    /// any iteration (reporting failures with `fail` again); when shrinking
    /// is done `step` returns null and `finish` returns the error.
    pub fn step(self: *Simulation) ?*Env {
        if (self.in_progress) {
            var failed_now = self.failure;
            self.failure = null;
            self.s.endRunChecks();
            // A write after free fails the iteration as `fail` would,
            // whether it was found during it or at its end.
            if (failed_now == null and self.s.daemon_error != null and self.s.daemon_error.? == error.WriteAfterFree) failed_now = error.WriteAfterFree;
            // So does a broken expectation (revision 182).
            failed_now = if (withExpectations(self.s, if (failed_now) |e| e else {})) |_| null else |e| e;
            self.s.endRun();
            self.s.overlay = null;
            self.s.recorder = null;
            self.in_progress = false;
            self.afterRun(failed_now);
        }
        return self.beginNext();
    }

    /// Reports that the current iteration failed with `err` (call it in the
    /// loop body instead of returning the error, so the failure can be
    /// shrunk). The first failure of an iteration counts.
    pub fn fail(self: *Simulation, err: anyerror) void {
        if (!self.in_progress or self.failure != null) return;
        self.failure = err;
        self.s.traceOnly(.note, 0, 0, 0, @errorName(err));
    }

    fn persona(self: *const Simulation) Persona {
        return self.options.personas[self.persona_index];
    }

    fn afterRun(self: *Simulation, failed_now: ?anyerror) void {
        switch (self.mode) {
            .campaign => {
                const err = failed_now orelse {
                    self.persona_index += 1;
                    if (self.persona_index == self.options.personas.len) {
                        self.persona_index = 0;
                        self.iteration += 1;
                    }
                    return;
                };
                self.target = err;
                self.failed_seed = self.seed;
                reportFailure(self.s, err, self.iteration, self.options.iterations, self.seed, self.persona(), self.token_overlay.forced);
                if (!self.options.shrink or self.token != null) {
                    self.mode = .stopped;
                    return;
                }
                self.rec_buf = self.gpa.alloc(u64, self.options.shrink_decisions_max) catch {
                    self.mode = .stopped;
                    return;
                };
                self.print = self.s.config.report;
                self.s.config.report = false;
                self.mode = .recording;
            },
            .recording => {
                const ok = failed_now != null and failed_now.? == self.target.?;
                if (!ok or self.rec.overflowed) {
                    if (self.print) std.debug.print("tardis: not shrinking ({s})\n\n", .{if (self.rec.overflowed) "too many decisions; raise shrink_decisions_max" else "the failure did not reproduce"});
                    self.stop();
                    return;
                }
                self.shrinker = shrink.Shrinker.init(self.gpa, self.rec.keys[0..self.rec.len], &.{}, self.options.shrink_runs_max, self.options.shrink_decisions_max) catch {
                    self.stop();
                    return;
                };
                const seconds = self.options.shrink_seconds_max;
                self.shrink_deadline = if (seconds == 0) null else ShrinkBudget.now() + @as(i96, seconds) * std.time.ns_per_s;
                self.mode = .shrinking;
            },
            .shrinking => {
                self.shrinker.?.result(failed_now != null and failed_now.? == self.target.?);
                if (self.shrink_deadline) |d| if (ShrinkBudget.now() >= d) self.shrinker.?.stop();
            },
            .final => {
                reportShrunk(self.s, &self.shrinker.?, self.persona(), self.failed_seed, self.target.?, &self.report, self.print, null);
                if (self.options.shrink_report) |r| r.* = self.report;
                self.stop();
            },
            .stopped => {},
        }
    }

    fn stop(self: *Simulation) void {
        if (self.mode == .recording or self.mode == .shrinking or self.mode == .final) self.s.config.report = self.print;
        self.mode = .stopped;
    }

    fn beginNext(self: *Simulation) ?*Env {
        switch (self.mode) {
            .campaign => {
                const total: u32 = if (self.replay != null or self.token != null) 1 else self.options.iterations;
                if (self.iteration >= total or self.options.personas.len == 0) {
                    self.finished = true;
                    return null;
                }
                if (self.token) |*t| {
                    self.seed = t.seed;
                    self.s.overlay = &self.token_overlay;
                } else {
                    self.seed = self.replay orelse runSeed(self.options.campaign_seed, self.iteration, self.persona_index);
                }
            },
            .recording => {
                self.rec = decide.Recorder.init(self.rec_buf);
                self.s.recorder = &self.rec;
                self.seed = self.failed_seed;
            },
            .shrinking => {
                const sh = &self.shrinker.?;
                if (sh.next()) |c| {
                    self.overlay = .{ .keep = c.keep, .forced = c.forced };
                    self.s.recorder = c.recorder;
                } else {
                    self.rec = decide.Recorder.init(self.rec_buf);
                    self.overlay = .{ .keep = sh.keep(), .forced = sh.forcedResult() };
                    self.s.recorder = &self.rec;
                    self.mode = .final;
                }
                self.s.overlay = &self.overlay;
                self.seed = self.failed_seed;
            },
            .final => unreachable,
            .stopped => {
                self.finished = true;
                return null;
            },
        }
        self.s.beginRun(self.seed, self.persona());
        self.env = Env.init(self.s, self.iteration);
        self.env.seed = self.seed;
        self.in_progress = true;
        return &self.env;
    }

    /// Verifies campaign-wide assertions. Call after the loop. Returns the
    /// error an iteration reported with `fail`, if any (after shrinking it).
    pub fn finish(self: *Simulation) !void {
        if (self.in_progress) {
            self.s.endRunChecks();
            // A write after free found at the iteration's end fails it, as
            // in `step`.
            const freed_written = self.s.daemon_error != null and self.s.daemon_error.? == error.WriteAfterFree;
            if (freed_written and self.target == null) self.target = error.WriteAfterFree;
            if (self.target == null) withExpectations(self.s, {}) catch |e| {
                self.target = e;
            };
            self.s.endRun();
            self.s.overlay = null;
            self.s.recorder = null;
            self.in_progress = false;
        }
        self.stop();
        self.finished = true;
        if (self.target) |err| return err;
        if (self.s.catalog.reportUnsatisfied(self.s.config.report) > 0) return error.SometimesNeverTrue;
    }

    /// Frees the simulator. If an iteration was interrupted (the loop body
    /// returned an error instead of calling `fail`), prints the replay seed.
    pub fn deinit(self: *Simulation) void {
        if (self.in_progress) {
            std.debug.print(
                \\
                \\tardis: iteration {d}/{d} did not complete  persona={s}  seed=0x{x:0>16}
                \\
            , .{ self.iteration + 1, self.options.iterations, @tagName(self.persona()), self.s.seed });
            self.s.trace.dump(16);
            std.debug.print("tardis: replay with:  TARDIS_SEED=0x{x:0>16} TARDIS_PERSONA={s} {s}\n\n", .{ self.s.seed, @tagName(self.persona()), replayCommand() });
            self.s.endRun();
            self.s.overlay = null;
            self.s.recorder = null;
        }
        if (self.shrinker) |*sh| sh.deinit();
        if (self.rec_buf.len > 0) self.gpa.free(self.rec_buf);
        if (self.token) |*t| t.deinit(self.gpa);
        if (self.token_text) |t| self.gpa.free(t);
        self.s.destroy();
    }
};

/// The imperative form: `while (s.step()) |env| { ... }`. Replays
/// `Options.seed`/`TARDIS_SEED` or a replay token (`Options.replay`,
/// `TARDIS_REPLAY`) when given.
pub fn sim(gpa: Allocator, options: Options) !Simulation {
    // `TARDIS_ONLY`, as `check`: it reads the replay variables too.
    if (skippedByOnly(gpa)) return error.SkipZigTest;
    // The loop form has no run for the trap to cover.
    if (options.mode == .syscalls) return error.SyscallModeUnsupported;
    var config = simConfig(options);
    config.trace_caller = @returnAddress();
    const s = try Sim.create(gpa, config);
    errdefer s.destroy();
    const env_replay = replayFromEnv(gpa);
    var o = options;
    shrinkFromEnv(gpa, &o);
    if (env_replay.persona) |p| {
        for (options.personas, 0..) |q, i| {
            if (q == p) o.personas = options.personas[i..][0..1];
        }
    }
    var result: Simulation = .{
        .s = s,
        .gpa = gpa,
        .options = o,
        .iteration = 0,
        .persona_index = 0,
        .in_progress = false,
        .finished = false,
        .replay = options.seed orelse env_replay.seed,
        .env = undefined,
    };
    const env_token = if (options.replay == null) replayTokenFromEnv(gpa) else null;
    errdefer if (env_token) |t| gpa.free(t);
    if (options.replay orelse env_token) |text| {
        var tok = shrink.parseToken(gpa, text) catch {
            if (s.config.report) std.debug.print("tardis: unparsable replay token \"{s}\"\n", .{text});
            return error.BadReplayToken;
        };
        errdefer tok.deinit(gpa);
        const p = std.meta.stringToEnum(Persona, tok.persona) orelse return error.BadReplayToken;
        // A static one-element slice (the result is returned by value).
        const all = comptime std.enums.values(Persona);
        result.options.personas = all[@backingInt(p)..][0..1];
        result.token_overlay = tok.overlay();
        result.token = tok;
        result.token_text = env_token;
    }
    return result;
}

test {
    _ = @import("sim/decide.zig");
    _ = @import("sim/trace.zig");
    _ = @import("sim/fault.zig");
    _ = @import("sim/orders.zig");
    _ = @import("check/oracle.zig");
    _ = @import("sim/alloc.zig");
    _ = @import("sim/tasktls.zig");
    _ = @import("sim/fiber.zig");
    _ = @import("sim/sched.zig");
    _ = @import("search/fuzz.zig");
    _ = @import("model/vfs.zig");
    _ = @import("model/net.zig");
    _ = @import("search/shrink.zig");
    _ = @import("search/explore.zig");
    _ = @import("search/persist.zig");
    _ = @import("check/lin.zig");
    _ = @import("check/elle.zig");
    _ = @import("check/causal.zig");
    _ = @import("tests/levels_test.zig");
    _ = @import("tests/levels_more_test.zig");
    _ = @import("tests/levels_odd_test.zig");
    _ = @import("tests/powercut_test.zig");
    _ = @import("tests/page_test.zig");
    _ = @import("tests/page_more_test.zig");
    _ = @import("tests/services_test.zig");
    _ = @import("tests/services_more_test.zig");
    _ = @import("tests/answers_test.zig");
    _ = @import("tests/answers_more_test.zig");
    _ = @import("tests/outer_lock_test.zig");
    _ = @import("tests/outer_lock_more_test.zig");
    _ = @import("tests/inotify_test.zig");
    _ = @import("tests/inotify_more_test.zig");
    _ = @import("check/answers.zig");
    _ = @import("check/explain.zig");
    _ = @import("check/page.zig");
    _ = @import("check/tla.zig");
    _ = @import("tests/tla_test.zig");
    _ = @import("tests/tla_more_test.zig");
    _ = @import("check/ledger.zig");
    _ = @import("check/peer.zig");
    _ = @import("sim/forkserver.zig");
    _ = @import("tests/scheduler_test.zig");
    _ = @import("tests/liveness_test.zig");
    _ = @import("tests/pct_test.zig");
    _ = @import("tests/weak_test.zig");
    _ = @import("tests/c11_test.zig");
    _ = @import("tests/syscall_test.zig");
    _ = @import("tests/sysmode_test.zig");
    _ = @import("tests/sysnet_diff_test.zig");
    _ = @import("tests/sysfd_diff_test.zig");
    _ = @import("tests/tsc_test.zig");
    _ = @import("tests/diff_fs_test.zig");
    _ = @import("tests/self_fuzz_test.zig");
    _ = @import("tests/self_fuzz_net_test.zig");
    _ = @import("tests/corpus_test.zig");
    _ = @import("tests/diff_net_test.zig");
    _ = @import("tests/process_test.zig");
    _ = @import("tests/signal_test.zig");
    _ = @import("tests/syssignal_test.zig");
    _ = @import("tests/sysproc_test.zig");
    _ = @import("tests/sysuring_test.zig");
    _ = @import("tests/sysuring_use_test.zig");
    _ = @import("tests/sysuring_edge_test.zig");
    _ = @import("tests/kill_test.zig");
    _ = @import("tests/open_lock_test.zig");
    _ = @import("tests/disk_damage_test.zig");
    _ = @import("tests/permissions_test.zig");
    _ = @import("tests/diff_permissions_test.zig");
    _ = @import("tests/strength_test.zig");
    _ = @import("tests/workload_test.zig");
    _ = omit;
    _ = @import("tests/sync_test.zig");
    _ = @import("tests/device_test.zig");
    _ = @import("model/pipe.zig");
    _ = syscalls;
    _ = atomic;
    _ = @import("tests/fs_test.zig");
    _ = @import("tests/rules_test.zig");
    _ = @import("tests/seed_test.zig");
    _ = @import("tests/crashlin_test.zig");
    _ = @import("tests/linrec_test.zig");
    _ = @import("tests/verify_test.zig");
    _ = @import("tests/directed_test.zig");
    _ = @import("search/directed.zig");
    _ = @import("search/places.zig");
    _ = @import("search/branch.zig");
    _ = @import("tests/directed_more_test.zig");
    _ = @import("search/edges.zig");
    _ = @import("tests/resource_test.zig");
    _ = rules;
    _ = @import("tests/bugs_test.zig");
    _ = @import("tests/determinism_test.zig");
    _ = @import("tests/net_test.zig");
    _ = @import("tests/dir_lock_test.zig");
    _ = @import("tests/udp_test.zig");
    _ = @import("tests/peer_test.zig");
    _ = @import("tests/link_test.zig");
    _ = @import("tests/atomic_test.zig");
    _ = @import("tests/shrink_test.zig");
    _ = @import("tests/explore_test.zig");
    _ = @import("tests/branch_test.zig");
    _ = @import("tests/lin_test.zig");
    _ = @import("tests/elle_test.zig");
    _ = @import("tests/chaos_test.zig");
    _ = @import("tests/explain_test.zig");
    _ = @import("tests/nemesis_test.zig");
    _ = @import("tests/link_shape_test.zig");
    _ = @import("tests/cluster_test.zig");
    _ = @import("tests/ip6_test.zig");
    _ = @import("tests/sysstep_test.zig");
    _ = @import("sim/sysstep.zig");
    _ = @import("sim/x86mem.zig");
    _ = @import("tests/sysnet_diff6_test.zig");
    _ = @import("tests/parallel_test.zig");
    _ = @import("tests/fork_test.zig");
    _ = @import("tests/crash_test.zig");
    _ = @import("tests/poison_test.zig");
    _ = @import("tests/leak_report_test.zig");
    _ = @import("tests/tasklocal_test.zig");
    _ = @import("tests/crashat_test.zig");
    _ = @import("tests/reseed_test.zig");
    _ = @import("tests/limits_test.zig");
}
