//! The simulator: deterministic scheduler (plan §4) and `std.Io` VTable
//! implementation (plan §4.5, §6.2) over the virtual filesystem.
//!
//! One `Sim` runs one execution at a time. `beginRun` formats fresh state for
//! a seed; `endRun` abandons anything left over. All memory is allocated in
//! `create` except the SUT heap and fuzz arena (see `alloc.zig`).

const Sim = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;

const explain = @import("../check/explain.zig");
const decide = @import("decide.zig");
const trace_mod = @import("trace.zig");
const fault = @import("fault.zig");
const rules_mod = @import("rules.zig");
const omit_mod = @import("omit.zig");
const oracle = @import("../check/oracle.zig");
const alloc_mod = @import("alloc.zig");
const fiber = @import("fiber.zig");
const sched = @import("sched.zig");
const vfs_mod = @import("../model/vfs.zig");
const fuzz = @import("../search/fuzz.zig");
const net_mod = @import("../model/net.zig");
const pipe_mod = @import("../model/pipe.zig");
const explore = @import("../search/explore.zig");
const branch = @import("../search/branch.zig");
const directed = @import("../search/directed.zig");
const places_mod = @import("../search/places.zig");
const edges = @import("../search/edges.zig");
const persist = @import("../search/persist.zig");
const seam = @import("sec_seam.zig");
const syscalls = @import("syscalls.zig");
const sysstep = @import("sysstep.zig");
const weak_mod = @import("weak.zig");
pub const Orders = @import("orders.zig").Orders;
const signal_mod = @import("signal.zig");
const sysemu = @import("sysemu.zig");
const sysnet = @import("sysnet.zig");
const sysnotify = @import("sysnotify.zig");
const sysfd = @import("sysfd.zig");
const systhread = @import("systhread.zig");
const sysuring = @import("sysuring.zig");
const syssignal = @import("syssignal.zig");
const sysproc = @import("sysproc.zig");
const tasktls = @import("tasktls.zig");
const ionet = Io.net;

pub const TaskId = sched.TaskId;
pub const Persona = vfs_mod.Persona;
pub const CrashMode = vfs_mod.CrashMode;
pub const Ppm = decide.Ppm;
pub const NodeId = net_mod.NodeId;

const is_windows = builtin.os.tag == .windows;

pub const Limits = struct {
    /// Fiber tasks per run (the root task is extra).
    tasks_max: u16 = 64,
    fiber_stack_bytes: u32 = 256 * 1024,
    /// Budget for `env.allocator` per boot.
    heap_bytes_max: u64 = 64 * 1024 * 1024,
    fuzz_slice_len_max: u32 = 1024,
    trace_ring_len: u32 = 64,
    assertions_max: u32 = 64,
    vfs: vfs_mod.Limits = .{},
    net: net_mod.Limits = .{},
    /// Names registered with `addHost` for virtual DNS.
    hosts_max: u8 = 16,
};

/// How the next task to run is chosen.
pub const Schedule = enum {
    /// At each simulated operation, with probability `preempt_ppm`, the
    /// next task is drawn again, uniformly among those that can run (the
    /// current one included).
    random,
    /// Priorities (PCT: Burckhardt, Kothari, Musuvathi and Nagarakatte,
    /// "A randomized scheduler with probabilistic guarantees of finding
    /// bugs", ASPLOS 2010). Every task gets a random priority when it
    /// starts, and the runnable task with the highest one always runs. At
    /// `pct_depth - 1` points of the run, drawn at its start, the task
    /// that is running drops below every task that has not been dropped.
    /// A run is then a few long stretches, not many short ones. The
    /// paper's bound: a bug of depth `d` (one that `d` ordering
    /// constraints are enough to reach) is found by one run with
    /// probability at least `1 / (n * k^(d-1))`, for `n` tasks and `k`
    /// steps, when the change points are drawn among the run's `k` steps.
    /// Here `k` is `pct_steps`, or a drawn length when that is 0, and
    /// steps are counted only while more than one task can run; a run
    /// longer than `k` has no change point past it.
    ///
    /// Two departures from the paper. A runnable task that has not run
    /// for `pct_spin_max` steps makes the running task drop below every
    /// other, or a task that polls without blocking would keep the task
    /// it waits for out for ever. And `preempt_ppm` is not used, nor the
    /// probability the security layer gives its own preemption points:
    /// a task stops only where it blocks, at a change point, or when a
    /// task above it becomes runnable.
    pct,
};

/// Most change points of a `.pct` run (`pct_depth - 1`).
pub const pct_points_max = 7;
/// Priorities: a task that starts gets one at or above `pct_base`; a
/// change point gives one in `pct_changed..pct_base`; a task that kept
/// another waiting for `pct_spin_max` steps gets the next one below
/// `pct_changed`, counting down.
/// The events a trace holds at least when it is written to a file.
pub const trace_file_events = 4096;

const pct_base: u32 = 1 << 30;
const pct_changed: u32 = 1 << 29;
/// Steps a runnable task may wait. PCT as published starves every task
/// below one that never blocks; a task that polls without blocking would
/// then run for ever.
pub const pct_spin_max = 4096;

pub const Config = struct {
    preempt_ppm: Ppm = 250_000,
    schedule: Schedule = .random,
    /// `.pct`: the bug depth aimed at, 1 to `pct_points_max + 1`. 1 never
    /// changes a priority: each run is one order of the tasks.
    pct_depth: u8 = 3,
    /// `.pct`: the steps among which the change points are drawn. 0: each
    /// run draws a length from 16 to 16,384, a power of two, since the
    /// length of a run is not known before it ends.
    pct_steps: u32 = 0,
    async_inline_ppm: Ppm = 200_000,
    /// `Options.latency_classes`.
    latency_classes: bool = false,
    swarm: bool = true,
    faults: fault.FaultOptions = .{},
    limits: Limits = .{},
    epoch_offset_ns: u64 = 1_700_000_000 * std.time.ns_per_s,
    /// `Options.permissions`.
    permissions: bool = false,
    /// Number of simulated nodes, each with its own filesystem and address.
    nodes: u8 = 1,
    net: net_mod.Options = .{},
    /// Print failure reports and diagnostics to stderr.
    report: bool = true,
    /// Where a reported failure's trace is written, and through which
    /// `std.Io` (`Options.trace_dir`); `trace_caller` names the file.
    trace_dir: ?[]const u8 = null,
    /// The directory came from the options, not the environment: a
    /// failure that is not reported leaves its trace too.
    trace_always: bool = false,
    trace_io: ?Io = null,
    trace_caller: usize = 0,
    /// An operation to leave out, or the places to note (`tardis.strength`).
    omit: ?omit_mod.Job = null,
    /// Fail a run whose code makes a real system call (`syscalls.zig`).
    trap_syscalls: bool = false,
    /// Answer the code's own system calls from the simulation
    /// (`sysemu.zig`, plan §9.2).
    emulate_syscalls: bool = false,
    /// The processor count `sched_getaffinity` gives in system-call mode,
    /// 1 to 64 (a value outside is taken as the nearer end).
    processors: u8 = 1,
    thread_preempt_ppm: decide.Ppm = 0,
    thread_preempt_instructions: u32 = 10_000,
    atomics: @import("atomic.zig").Model = .tso,
    /// `Options.prime`: a run to throw away is still owed, before this
    /// simulator's first.
    prime: bool = false,
    /// Answer `rdtsc` with virtual time (`tsc.zig`).
    virtual_tsc: bool = false,
    /// Fill freed heap blocks and check the fill (`Options.poison_freed`).
    poison_freed: bool = true,
    /// Thread-local variables each task has its own copy of
    /// (`Options.task_locals`, `tasktls.zig`).
    task_locals: []const tasktls.Range = &.{},
    /// Their values where they were named; null: on the thread that
    /// creates the simulator.
    task_locals_home: ?[]const u8 = null,
    /// An optional security layer (plan2.md §2.2), one instance per `Sim`.
    security: ?seam.Security = null,
};

/// Bytes available for an `async`/`concurrent` context and result.
pub const task_buffer_bytes = 1024;
const task_buffer_align = 64;

const State = enum(u8) { free, runnable, blocked, finished };

pub const programs_max = 16;
pub const program_name_bytes = 64;
pub const procs_max = 16;
pub const proc_args_max = 32;
pub const proc_argv_bytes = 2048;
/// A child's environment (`SpawnOptions.environ_map`): variables, and the
/// bytes of their names and values together.
pub const proc_env_max = 256;
pub const proc_env_bytes = 32 * 1024;
/// Files and directories a child is given beside its standard streams.
pub const proc_given_max = 16;
/// The program registered under this name runs any command no other
/// registration names.
pub const any_program = "*";
/// A task that is no spawned program's.
const no_prog: u8 = 0xFF;

/// A program a test registered (`Env.registerProgram`): what a spawn of
/// `name` runs, as a future whose result is the exit code (one byte).
pub const Program = struct {
    name: []const u8,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    /// Null: a function runs, whatever the arguments.
    answering: ?Answering = null,
};

/// Chooses what a command gives (`Env.answerProgram`) when it is spawned.
pub const Answering = struct {
    ctx: *anyopaque,
    pick: *const fn (ctx: *anyopaque, argv: []const []const u8) std.process.SpawnError!*anyopaque,
    /// The spawn that this was picked for has failed after all.
    back: *const fn (picked: *anyopaque) void,
};

/// A spawned process: a task on its parent's node running a registered
/// program, with its own copy of the arguments and the child's ends of
/// its standard streams.
const ProcEnv = struct { vars: [proc_env_max][2][]const u8, bytes: [proc_env_bytes]u8 };

const Proc = struct {
    used: bool = false,
    generation: u16 = 0,
    /// Which one it is of those the run started.
    started: u64 = 0,
    /// What `Answering.pick` chose for it.
    answer: ?*anyopaque = null,
    task: TaskId = 0,
    node: NodeId = 0,
    /// The child's standard streams (handle values).
    stdio: [3]u32 = @splat(pipe_mod.closed_value),
    /// Those that are files the program has its own hold on
    /// (`vfs.Handle.refs`): not one that was closed when it was given.
    holds: [3]bool = @splat(false),
    argc: u8 = 0,
    argv: [proc_args_max][]const u8 = undefined,
    argv_bytes: [proc_argv_bytes]u8 = undefined,
    /// Its working directory: a handle of its own, closed when it exits
    /// (the root's value where it has none of its own).
    cwd: u32 = vfs_mod.root_handle_value,
    envc: u16 = 0,
    /// In its place of `Sim.proc_envs`, if it has any.
    env: [][2][]const u8 = &.{},
    /// The files, pipe ends and directories it was given beside its
    /// standard streams (`SpawnOptions.inherit_files`, `inherit_dirs`):
    /// the open files of its parent, on which it has its own hold.
    given: [proc_given_max]u32 = undefined,
    given_files: u8 = 0,
    given_dirs: u8 = 0,
    /// The process that spawned it (`Task.proc`).
    parent: u8 = 0,
    /// `parent` is gone: nobody waits for this one, and its end is not kept
    /// (`collectOrphans`), as `init` waits for an orphan on Linux.
    orphan: bool = false,
    /// How it ended, where not by an exit code (`Process.term`).
    term: ?std.process.Child.Term = null,
    /// Its program returned: nothing inherits from it any more.
    exited: bool = false,
};

/// What a program's wrapper (root.zig) is given: its arguments and its
/// standard streams.
pub const ProcView = struct {
    argv: []const []const u8,
    cwd: Dir,
    environ: []const [2][]const u8,
    stdin: File,
    stdout: File,
    stderr: File,
    /// Handle values: files first, then directories.
    given: []const u32,
    given_files: u8,
    answer: ?*anyopaque,
};

pub const Block = union(enum) {
    none,
    sleep,
    futex: usize,
    await_task: TaskId,
    group: *Io.Group,
    driver,
    net,
    lock,
    /// For a signal its process catches (`signal.zig`).
    signal,
    /// A program a signal ended, until its exit has closed what it had open.
    exiting,
    /// A loop that waits for another task by reading memory
    /// (`sysstep.zig`), until one has run.
    spin,
    /// For the child it forked to call `execve` or end (`sysproc.zig`).
    forked: TaskId,
    /// For a child of its process to end (`wait4`).
    child,
};

const Start = union(enum) {
    none,
    future: *const fn (context: *const anyopaque, result: *anyopaque) void,
    group: *const fn (context: *const anyopaque) void,
    daemon: *const fn (context: *const anyopaque) void,
};

const Task = struct {
    state: State,
    node: NodeId,
    /// The process of `node` it belongs to (system-call mode): 0, the
    /// node's own, unless `spawnProcess` started it (or a task of such a
    /// one). Its own descriptors, pid and POSIX lock owner.
    proc: u8 = 0,
    /// The spawned program (`Env.registerProgram`) it runs or was started
    /// by, a slot of `procs`; `no_prog` for any other task. What a spawn
    /// with nothing said inherits: that program's working directory and
    /// environment.
    prog: u8 = no_prog,
    /// That slot's generation when the task was given it: a slot used
    /// again is another program.
    prog_generation: u16 = 0,
    /// Closes what its process left open once the process is dead
    /// (`startReaper`): the process's exit, not its work.
    reaper: bool = false,
    /// Waits for its process's timers (`spawnRunner`): none of the
    /// process's own work, and gone with it.
    runner: bool = false,
    /// Runs the requests of a process's `io_uring`, as the kernel would:
    /// its calls never wait.
    worker: bool = false,
    /// System-call mode: a signal ends the wait it is in, or ended it.
    signaled: enum { no, wakes, ended } = .no,
    /// A signal ends the wait it is in, though no cancel does.
    signal_block: bool = false,
    /// Spawned by `spawnOn` (or by such a task): exempt from task leak checks.
    daemon: bool,
    /// The harness's own work (chaos's nemesis, and tasks it starts other
    /// than by `spawnOn`): an armed crash does not count its operations.
    harness: bool = false,
    /// The nemesis, and the task that heals: a crash of its node spares it.
    chaos: bool = false,
    /// Above 0 while the emulator makes operations of its own inside one of
    /// this task's system calls (`sysemu.zig`): they match no rule
    /// (revision 177). The task's own, since such an operation may wait
    /// and let others run.
    rules_quiet: u8 = 0,
    /// Above 0 inside one of this task's emulated system calls: what it
    /// opens belongs to a descriptor table (`opener`).
    emulating: u8 = 0,
    /// Its system calls never wait: `EAGAIN` instead (`neverWait`).
    no_wait: bool = false,
    /// Above 0 while this task's system call acts on a socket that has a
    /// descriptor already (`sysnet.zig`, revision 191): the simulated
    /// socket made for it is not one more (`descriptorsFree`).
    fd_held: u8 = 0,
    /// That call's connection is made, and its descriptor still says "no
    /// socket yet" while the SYN-ACK is on its way: the two are counted
    /// once (`vfsOthersThunk`).
    fd_made: bool = false,
    /// Draws each rule made for its chance in this task (revision 178).
    rule_draws: [rules_mod.rules_max]u32 = @splat(0),
    /// This task's stream send or receive under way, alone (`operate`), for
    /// the short rules: taken at its first step that moves more than one
    /// byte (revision 179). Cleared when the operation ends, however.
    net_short_op: ?rules_mod.Table.Op = null,
    /// What ended its last wait was a signal (`interruptTask`).
    woke_by_signal: bool = false,
    /// The expectations this task's operation under way matched, counted
    /// if it succeeds (`expecting`; revision 182).
    expect_pending: u32 = 0,
    /// System-call mode, directed exploration by line: the frame of the
    /// call the task is in (`syscalls.zig`).
    call_context: ?*anyopaque = null,
    /// While operations are recorded: the groups of the operation under
    /// way, counted if it succeeds (as `expect_pending`).
    rec_pending: rules_mod.Recorder.Pair = rules_mod.Recorder.nothing,
    /// A send or receive's expectations wait in `expect_pending` for the
    /// system call to decide (`expectHold`).
    expect_held: bool = false,
    /// `Schedule.pct`: the highest among the runnable tasks runs.
    prio: u32 = 0,
    /// `Schedule.pct`: when (`pct_clock`) the task last ran, or became
    /// runnable.
    last_ran: u64 = 0,
    /// Decision addressing (M3): spawn path and per-stream draw counters.
    keys: decide.KeyContext,
    /// Tasks spawned by this task so far (gives children stable paths).
    children: u32,
    /// What `tardis.threadId` returns in this task: given at spawn, never
    /// twice in a run (`thread_id_base` up).
    thread_id: u32 = 0,
    ctx: fiber.Context,
    stack: []align(16) u8,
    block: Block,
    cancelable_block: bool,
    deadline_ns: ?u64,
    woke_by_timeout: bool,
    /// The task's block was ended by a futex wake (which it used up), not
    /// by a cancel request or its deadline.
    woke_by_futex: bool,
    cancel_requested: bool,
    cancel_protection: Io.CancelProtection,
    /// Parked inside an emulated system call (system-call mode): dropping
    /// it may leave a C library's lock held (`noteDropped`).
    in_call: bool = false,
    awaiter: ?TaskId,
    group: ?*Io.Group,
    start: Start,
    result_len: usize,
    /// Stores the task made with a weak ordering and other tasks do not
    /// see yet (`atomic.zig`), oldest first.
    stores: [stores_max]PendingStore,
    stores_len: u8,
    context_buf: [task_buffer_bytes]u8 align(task_buffer_align),
    result_buf: [task_buffer_bytes]u8 align(task_buffer_align),
};

/// Per-run cost counters (M4 cost ledger). All integers, so they are
/// as deterministic as the trace.
pub const Stats = struct {
    /// Bytes the program wrote to files (logical).
    disk_write_bytes: u64 = 0,
    disk_read_bytes: u64 = 0,
    disk_syncs: u64 = 0,
    /// Stream bytes and writes, datagrams sent.
    net_bytes: u64 = 0,
    net_writes: u64 = 0,
    datagrams: u64 = 0,
};

pub const Node = struct {
    vfs: vfs_mod.Vfs,
    /// Monotonic clock rate error in ppm (local = global * (1 + drift/1e6)).
    drift_ppm: i32,
    /// Offset of the `.real` clock (NTP steps).
    real_offset_ns: i64,
    /// `Env.slowDisk`: what each read, write and sync takes on top.
    disk_extra_ns: u64 = 0,
    /// `Env.slowNode`: what each operation takes on top.
    op_extra_ns: u64 = 0,
    crash_count: u32,
    /// The node's volatile heap: wiped when the node crashes.
    heap: alloc_mod.SutAllocator,
};

pub const host_name_bytes_max = 64;

const Host = struct {
    name: [host_name_bytes_max]u8,
    name_len: u8,
    node: NodeId,
};

const stores_max = 8;
const PendingStore = struct { addr: usize, bits: u64, size: u8 };

threadlocal var tls_sim: ?*Sim = null;

/// Numbers for runs, no two the same in this process (`run_serial`). A
/// thread takes a thousand at a time: one count that every worker writes
/// at every run is a line of memory they all wait for.
var serials_taken: std.atomic.Value(u64) = .init(0);
threadlocal var serial_last: u64 = 0;

fn nextSerial() u64 {
    if (serial_last % 1024 == 0) serial_last = serials_taken.fetchAdd(1024, .monotonic);
    serial_last += 1;
    return serial_last;
}

/// `gpa_given`, its calls made untrapped (`syscalls.untrappedAllocator`,
/// revision 169).
gpa: Allocator,
/// The allocator `create` was given.
gpa_given: Allocator,
config: Config,

decider: decide.Decider,
trace: trace_mod.Trace,
trace_ring: []trace_mod.Event,
catalog: oracle.Catalog,
catalog_storage: []oracle.Entry,
plan: fault.Plan,
/// Rules on operations (`Env.calls`, revision 177): cleared at the start
/// and end of every run.
rules: rules_mod.Table = .{},
/// Answers for calls the simulation does not answer (`Env.calls`,
/// revision 183): cleared with the rules.
strays: rules_mod.Strays = .{},
/// Files another program holds (`Calls.heldByAnother`, revision 186):
/// cleared with the rules, and a node's at its crash.
holds: rules_mod.Holds = .{},
/// Counts the operations of a check's runs (`Options.record_calls`,
/// revision 184); the caller's.
call_recorder: ?*rules_mod.Recorder = null,
/// The run is the shrunk one, made once more for a check that reports:
/// `workload` prints its operations though `config.report` is off.
shrunk_shown: bool = false,
/// Operations left out (`Config.omit`, revision 206).
omit: ?omit_mod.State = null,
/// Directed exploration (`Options.explore = .directed`, revision 197):
/// each operation of the run with its site, its error and its draws.
op_log: ?*directed.OpLog = null,
/// Directed exploration's: the edges of the code under test this run runs.
edge_watch: ?*edges.Watch = null,
/// ... and what goes for the targets, between runs.
targets: ?*directed.Directed = null,
/// The file read or write the short rules may act on next
/// (`rulesFailHandle`, `shortLen`; revision 178).
rule_short: ?rules_mod.Table.Op = null,
/// The run's first broken expectation (revision 182).
expect_broken: ?rules_mod.Table.Broken = null,
/// The filesystem of the running task's node (updated on every switch).
vfs: *vfs_mod.Vfs,
nodes: []Node,
net: net_mod.Net,
hosts: []Host,
hosts_len: u8,
/// Guided exploration (M3): this run's coverage map, when collecting.
coverage: ?explore.Map,
/// `Explore.branching`: what this run reached, and when.
reached: ?*branch.Reached = null,
branching: ?*branch.Branching = null,
prev_kind: u64,
/// Shrinking (M3): when set, only these decisions keep their natural value.
overlay: ?*const decide.Overlay,
/// Shrinking (M3): records the keys of natural-valued draws.
recorder: ?*decide.Recorder,
/// Bounded exhaustive exploration: logs every keyed draw's domain.
domain_log: ?*decide.DomainLog,
/// Where the kept decisions of a shrunk run are made (`check/explain.zig`).
marks: ?*explain.Marks = null,
/// Warm starts without re-running setup (plan §9 M5).
warm: Warm,
/// Fuzzy replay: the (stream, task) pairs the run drew from.
anchors: ?*decide.Anchors,
/// Bounded exhaustive exploration with state merging: what each node and
/// each datagram inbox has seen so far (plan2.md §7.2).
history: ?*History,
/// Bounded exhaustive exploration with reduction: what each scheduling
/// step touched (plan2.md §7.2).
step_log: ?*StepLog,
/// True while `fireTimers` wakes tasks: those wakes are caused by the
/// clock, not by the running step.
in_timers: bool,
/// True while a run repeats one already counted (shrinking, the
/// determinism re-run): layers that tally per run (requirement checks,
/// campaign findings) skip it.
rerun: bool,
/// The campaign iteration being run (0 outside campaigns). With the
/// persona, it orders runs the same way whichever worker ran them.
iteration: u32,
/// Warm starts (M5): when set, `Options.setup` runs first with `setup_seed`,
/// then `reseed` switches to the iteration's seed.
setup_seed: ?u64,
/// The `Options.setup` function (a `*const fn (*Env) anyerror!void`).
setup_fn: ?*const anyopaque,
/// Cost ledger (M4): counters for the current run.
stats: Stats,
/// Chaos (M4): a nemesis runs while active; `generation` retires old ones.
chaos_active: bool,
/// A run is being set up (`beginRun`): its clock and trace are not its own
/// yet.
starting: bool = false,
/// What starts a node's services again after the nemesis crashed it or
/// killed one (`tardis.Cluster`); of the running iteration.
services: ?Services = null,
chaos_generation: u32,
/// `Options.chaos`: started before every body, healed after a drawn duration.
auto_chaos: ?@import("../root.zig").Chaos,
/// Virtual time at which automatic chaos heals (0: no automatic heal).
heal_at_ns: u64,
/// First error returned by a `spawnOn` task this run.
daemon_error: ?anyerror,
/// A crash armed by `Env.crashAt`: the node (or one process of it), the
/// file operations still to go before it, and how it crashes.
crash_at: ?CrashArm = null,
/// The limits reached in this run, one bit per `Limit` (`limitHit`).
limits_hit: u32 = 0,
/// The resource limits (`Env.setResourceLimits`) this run was refused by
/// and has noted in its trace: one bit per `vfs_mod.ResourceKind`.
resources_noted: u16 = 0,
/// The limits named on standard error so far by this simulator: once each,
/// not once per run.
limits_printed: u32,
/// Every limit a run of this simulator reached, for the simulator that
/// reports a campaign run on workers (`noteLimits`).
limits_reached: u32,
/// While allocations are tracked (`trackAllocations`): the nodes whose
/// live allocations a leak check found, one bit each, for the report
/// printed after the run.
leak_nodes: u128 = 0,
daemons_spawned: u32,
/// The security layer's instance, when `Config.security` is set.
sec: ?seam.Attached,
/// Replacement datagram payloads from the security layer (first half) and
/// replayed ones (second half), each one datagram long.
sec_scratch: []u8,
/// A datagram's corrupted copy (`Faults.datagram_corrupt_ppm`): one
/// datagram long, allocated only when that fault is on.
corrupt_scratch: []u8,
/// What the last file `sync` put wrong; read at once, by the call that
/// made it.
damaged: ?Damaged = null,
fuzz_arena: std.heap.ArenaAllocator,

now_ns: u64,
tasks: []Task,
stacks: fiber.Stacks,
/// Each task's copy of the thread-locals `Config.task_locals` names.
task_copies: tasktls.Copies,
/// Deadline of each blocked task (`no_timer` if none): a compact copy of
/// `Task.deadline_ns` so timer scans stay in a few cache lines.
timers: []u64,
/// The pending deadlines as a binary min-heap, so the earliest is found
/// without scanning every task. `timers[id]` stays the truth: an entry
/// whose deadline is no longer its task's is stale, and is dropped when it
/// reaches the top.
timer_heap: []TimerEntry,
timer_heap_len: usize,
runq: sched.RunQueue,
runq_words: []u64,
/// One bit per task that has run in this run (set when it is first
/// switched to; task 0 from the start).
begun_words: []u64,
/// Tasks other than task 0 and daemons (`spawnDaemon`: a server, chaos's
/// healer) that have run in this run.
tasks_begun: u32,
/// In this run a task other than task 0, a `check`'s body and a daemon
/// stopped before its end (it waited, or another task was switched to at
/// one of its scheduling points) and another ran meanwhile. A run without
/// one ran those tasks one after another, each from its start to its end.
interleavable: bool,
/// Tasks blocked on `.spin`, or more.
spinning: u32 = 0,
security_places: [2]Place = @splat(.{}),
/// `current` is the next task already, and its fiber does not run yet.
switching: bool = false,
/// Above 0 while a task records something in what all tasks share of the
/// test's own (`ownWork`).
own_work: u32 = 0,
/// Operations in a row at which the running task went on while another
/// could have run, under the random schedule (`goesOn`).
alone: u32 = 0,
/// The next choice of a task is not the running one.
gives_way: bool = false,
/// The histories of the atomics (`Config.atomics = .c11`).
weak: ?*weak_mod.Weak = null,
/// Over the simulator's life (one `check`): runs in which at least three
/// tasks counted in `tasks_begun` ran (a `check`'s body and two more), and
/// those of them that were `interleavable`.
runs_several: u32,
runs_interleaved: u32,
current: TaskId,
/// The thread number the next task spawned gets (`Task.thread_id`).
next_thread_id: u32 = thread_id_base,
root_bounds: fiber.Bounds,
free_ids: []TaskId,
free_len: u32,
deadlocked: bool,
/// Progress watches (`Env.expectProgress`): a run that goes on without
/// feeding one for longer than its bound is a livelock.
watches: [watches_max]Watch = @splat(.{}),
/// Watches armed and promises outstanding together: the steps that look at
/// either run only while this is not 0.
watches_armed: u32 = 0,
/// Outstanding promises (`Env.promise`), as many as a run makes: they
/// grow with load, not with the names a test declares.
promises: std.ArrayList(Watch) = .empty,
/// In a forked iteration's child: reports the run's failure to the parent
/// and exits. The driver the child inherited belongs to the parent's
/// campaign; a deadlock or a livelock must not return through it.
child_abort: ?*const fn (s: *Sim, err: anyerror) noreturn = null,
/// The watch that ran out, once: `drive` then ends the run.
stalled: ?Watch = null,
/// The number the next process of each node gets (`spawnProcess`).
procs_next: [net_mod.nodes_limit]u8 = @splat(1),
/// What each process has said of signals (`signal.zig`), `procs_per_node`
/// for each node.
signals: []signal_mod.State,
/// A process has asked for or been sent one in this run.
signals_used: bool = false,
/// Whose program each process is (`Env.setUser`), `procs_per_node` for
/// each node; empty unless `Config.permissions`.
users: []vfs_mod.User = &.{},
/// A process runs as another user than it began the run with.
users_set: bool = false,
/// The access the next `dirCreateFile` wants of a file that is there, if
/// not what its options say (`O_CREAT|O_RDONLY`, which they cannot).
create_want: ?vfs_mod.Want = null,
/// The `std.Io` calls this run made that the simulator does not model
/// (the first `refused.len` distinct names) and how many such calls.
refused: [4][]const u8 = undefined,
refused_len: u8 = 0,
refused_calls: u32 = 0,
/// Scheduling points and simulated operations so far in this run (what a
/// watch's steps count).
sched_points: u64 = 0,
/// `Schedule.pct` (`pctBegin`): steps counted, the steps at which the
/// running task is dropped, and the last priority given to a task that
/// kept another waiting.
pct_step: u64 = 0,
/// Counts those steps and every choice of a next task: what `last_ran`
/// is measured in.
pct_clock: u64 = 0,
pct_points: [pct_points_max]u64 = @splat(0),
pct_points_len: u8 = 0,
pct_floor: u32 = pct_changed,
/// Task running the test body under `check` (0 when none).
control: TaskId,

persona: Persona,
seed: u64,
/// Which run this is, unique in the process (`beginRun`): a
/// linearizability history recorded through the simulator is stamped
/// with it (`recordHistory`), so one kept from another run is told apart.
run_serial: u64,
/// The first runs of a `check` that root.zig's `reportFailure` reported
/// (several with `keep_going`): what a campaign's corpus keeps
/// (`Options.corpus_dir`).
reported: [4]persist.Failed = undefined,
reported_len: u8 = 0,
/// The port the last stream `connect` used, failed or not (system-call
/// mode's `getsockname` after a failed attempt).
last_connect_port: u16 = 0,
/// The connection a signal's `EINTR` left half made (`takeHalfMade`).
half_made: ?HalfMade = null,
/// Child processes (plan3.md D4): the programs a test registered for this
/// run, the processes they run as, and the pipes between them.
pipes: pipe_mod.Pipes,
programs: [programs_max]Program,
program_names: [programs_max][program_name_bytes]u8,
programs_len: u8,
programs_started: u64 = 0,
procs: [procs_max]Proc,
/// The programs' environments, by slot: none until one has a variable.
proc_envs: []ProcEnv = &.{},
boot_count: u32,
crash_count: u32,

pub fn create(given: Allocator, config: Config) !*Sim {
    if (!fiber.supported) return error.FibersUnsupported;
    const limits = config.limits;
    assert(limits.tasks_max >= 1);
    // Task ids are u16 and slot `tasks_max` exists; 65535 is the trace's
    // security track (`tardis_sec` engine.trace_track).
    assert(limits.tasks_max < std.math.maxInt(u16));
    assert(limits.fiber_stack_bytes >= 16 * 1024);
    assert(limits.fiber_stack_bytes % 16 == 0);

    const s = try given.create(Sim);
    errdefer given.destroy(s);
    s.gpa_given = given;
    // Everything the simulator allocates, during a run on the code under
    // test's fiber too, is allocated untrapped.
    const gpa = syscalls.untrappedAllocator(&s.gpa_given);
    s.gpa = gpa;
    s.config = config;
    s.decider = .init(0);

    // A trace that is written to a file should hold the run.
    s.trace_ring = try gpa.alloc(trace_mod.Event, if (config.trace_dir != null) @max(limits.trace_ring_len, trace_file_events) else limits.trace_ring_len);
    errdefer gpa.free(s.trace_ring);
    s.trace = .init(s.trace_ring);

    s.catalog_storage = try gpa.alloc(oracle.Entry, limits.assertions_max);
    errdefer gpa.free(s.catalog_storage);
    s.catalog = .init(s.catalog_storage);

    s.plan = .init(config.faults);
    s.rules = .{};
    s.strays = .{};
    s.holds = .{};
    s.call_recorder = null;
    s.shrunk_shown = false;
    s.omit = if (config.omit) |j| .{ .job = j } else null;
    s.op_log = null;
    s.reached = null;
    s.branching = null;
    s.edge_watch = null;
    s.targets = null;
    s.rule_short = null;
    s.expect_broken = null;
    assert(config.nodes >= 1 and config.nodes <= net_mod.nodes_limit);
    s.nodes = try gpa.alloc(Node, config.nodes);
    errdefer gpa.free(s.nodes);
    var nodes_ready: usize = 0;
    errdefer for (s.nodes[0..nodes_ready]) |*n| {
        n.vfs.deinit();
        n.heap.deinit();
    };
    for (s.nodes, 0..) |*n, i| {
        // A fresh heap holds no pointers into itself, so it can be moved in.
        var heap: alloc_mod.SutAllocator = try .init(gpa, &s.decider, limits.heap_bytes_max);
        errdefer heap.deinit();
        heap.poison = config.poison_freed;
        heap.node = @intCast(i);
        heap.freed_written = .{ .ctx = s, .f = freedWrittenThunk };
        heap.running = .{ .ctx = s, .f = runningThunk };
        heap.budget_hit = .{ .ctx = s, .f = heapLimitThunk };
        n.* = .{
            .vfs = try .init(gpa, limits.vfs, .linux_ext4),
            .drift_ppm = 0,
            .real_offset_ns = 0,
            .crash_count = 0,
            .heap = heap,
        };
        nodes_ready += 1;
    }
    for (s.nodes) |*n| n.vfs.limit_hook = .{ .ctx = s, .f = vfsLimitThunk };
    for (s.nodes) |*n| n.vfs.resource_hook = .{ .ctx = s, .f = vfsResourceThunk, .others = vfsOthersThunk };
    s.vfs = &s.nodes[0].vfs;
    s.users_set = false;
    s.create_want = null;
    s.signals = try gpa.alloc(signal_mod.State, @as(usize, config.nodes) * procs_per_node);
    errdefer gpa.free(s.signals);
    s.signals_used = true; // `resetSignals`, below
    s.resetSignals();
    s.users = if (config.permissions) try gpa.alloc(vfs_mod.User, @as(usize, config.nodes) * procs_per_node) else &.{};
    errdefer gpa.free(s.users);
    @memset(s.users, .{});
    s.net = try .init(gpa, limits.net, config.nodes);
    errdefer s.net.deinit();
    s.net.limit_hook = .{ .ctx = s, .f = netLimitThunk };
    s.hosts = try gpa.alloc(Host, limits.hosts_max);
    errdefer gpa.free(s.hosts);
    s.hosts_len = 0;
    // Pipe handles use bit 15 of a filesystem handle value (pipe.zig).
    assert(limits.vfs.handles_max < 0x8000);
    s.pipes = .init(gpa);
    s.programs_len = 0;
    s.procs = @splat(.{});
    s.proc_envs = &.{};
    s.daemon_error = null;
    s.limits_printed = 0;
    s.limits_reached = 0;
    s.daemons_spawned = 0;
    s.stats = .{};
    s.chaos_active = false;
    s.spinning = 0;
    s.security_places = @splat(.{});
    s.own_work = 0;
    s.alone = 0;
    s.gives_way = false;
    s.weak = null;
    s.services = null;
    s.chaos_generation = 0;
    s.auto_chaos = null;
    s.heal_at_ns = 0;
    s.setup_seed = null;
    s.setup_fn = null;
    s.overlay = null;
    s.recorder = null;
    s.domain_log = null;
    s.marks = null;
    s.step_log = null;
    s.anchors = null;
    s.warm = .{};
    s.history = null;
    s.in_timers = false;
    s.rerun = false;
    s.iteration = 0;
    s.coverage = null;
    s.prev_kind = 0;
    s.fuzz_arena = .init(gpa);
    errdefer s.fuzz_arena.deinit();
    s.corrupt_scratch = &.{};
    if (config.faults.datagram_corrupt_ppm != 0) s.corrupt_scratch = try gpa.alloc(u8, s.net.datagramCapacity());
    errdefer gpa.free(s.corrupt_scratch);
    s.sec = null;
    s.sec_scratch = &.{};
    if (config.security) |sec| {
        // Its tables are per node (a tenant, a sandbox): a node beyond
        // them would go unwatched without a word.
        if (config.nodes > sec.provider.nodes_max) std.debug.panic("tardis: {d} nodes, and the security layer attached to this check watches {d} at most", .{ config.nodes, sec.provider.nodes_max });
        s.sec_scratch = try gpa.alloc(u8, 2 * s.net.datagramCapacity());
        // Freed here if the layer cannot be made: the errdefer below frees
        // it only once `s.sec` is set.
        const ctx = sec.provider.create(gpa, sec.params) catch |err| {
            gpa.free(s.sec_scratch);
            return err;
        };
        const a: seam.Attached = .{ .provider = sec.provider, .ctx = ctx };
        s.sec = a;
        for (s.nodes, 0..) |*n, i| {
            n.heap.sec = a;
            n.heap.sec_node = @intCast(i);
            n.heap.sec_violation = .{ .ctx = s, .f = secViolationThunk };
        }
    }
    errdefer if (s.sec) |a| {
        a.provider.destroy(gpa, a.ctx);
        gpa.free(s.sec_scratch);
    };

    const task_count = @as(usize, limits.tasks_max) + 1;
    s.tasks = try gpa.alloc(Task, task_count);
    errdefer gpa.free(s.tasks);
    if (config.atomics == .c11) s.weak = try .create(gpa, task_count);
    errdefer if (s.weak) |w| w.destroy();
    s.stacks = try fiber.Stacks.init(limits.tasks_max, limits.fiber_stack_bytes);
    errdefer s.stacks.deinit();
    s.task_copies = try .init(gpa, config.task_locals, config.task_locals_home, task_count);
    errdefer s.task_copies.deinit(gpa);
    s.timers = try gpa.alloc(u64, task_count);
    errdefer gpa.free(s.timers);
    @memset(s.timers, std.math.maxInt(u64));
    s.timer_heap = try gpa.alloc(TimerEntry, 4 * task_count);
    errdefer gpa.free(s.timer_heap);
    s.timer_heap_len = 0;
    const words = (task_count + 63) / 64;
    s.runq_words = try gpa.alloc(u64, 2 * words);
    errdefer gpa.free(s.runq_words);
    s.runq = .init(s.runq_words[0..words]);
    s.begun_words = s.runq_words[words..];
    @memset(s.begun_words, 0);
    s.tasks_begun = 0;
    s.interleavable = false;
    s.runs_several = 0;
    s.runs_interleaved = 0;
    s.free_ids = try gpa.alloc(TaskId, task_count);
    errdefer gpa.free(s.free_ids);

    for (s.tasks, 0..) |*t, i| {
        t.state = .free;
        t.stores_len = 0;
        if (i == 0) {
            t.stack = &.{};
        } else {
            t.stack = s.stacks.stack(i - 1);
            fiber.paintCanary(t.stack);
        }
    }
    s.now_ns = 0;
    s.current = 0;
    s.root_bounds = .{ .base = 0, .limit = 0 };
    s.free_len = 0;
    s.deadlocked = false;
    s.promises = .empty;
    s.procs_next = @splat(1);
    s.resetSignals();
    s.watchReset();
    s.child_abort = null;
    s.control = 0;
    s.persona = .linux_ext4;
    s.seed = 0;
    s.run_serial = 0;
    s.boot_count = 0;
    s.crash_count = 0;
    edges.simCreated();
    return s;
}

pub fn destroy(s: *Sim) void {
    edges.simDestroyed();
    const gpa = s.gpa;
    if (tls_sim == s) tls_sim = null;
    if (tls_sim == null) sysuring.forget();
    gpa.free(s.free_ids);
    s.promises.deinit(gpa);
    gpa.free(s.runq_words);
    gpa.free(s.timers);
    gpa.free(s.timer_heap);
    if (s.weak) |w| w.destroy();
    s.stacks.deinit();
    s.task_copies.deinit(gpa);
    gpa.free(s.tasks);
    s.fuzz_arena.deinit();
    gpa.free(s.corrupt_scratch);
    if (s.sec) |a| {
        a.provider.destroy(gpa, a.ctx);
        gpa.free(s.sec_scratch);
    }
    s.warm.drop(gpa);
    gpa.free(s.hosts);
    gpa.free(s.proc_envs);
    gpa.free(s.users);
    gpa.free(s.signals);
    s.pipes.deinit();
    s.net.deinit();
    for (s.nodes) |*n| {
        n.vfs.deinit();
        n.heap.deinit();
    }
    gpa.free(s.nodes);
    gpa.free(s.catalog_storage);
    gpa.free(s.trace_ring);
    const given = s.gpa_given;
    given.destroy(s);
}

pub fn io(s: *Sim) Io {
    return .{ .userdata = s, .vtable = if (s.ordersNow() != null) &telling_vtable else &vtable };
}

/// Returns the simulator behind `io`, or null if `io` is not a TARDIS io.
pub fn fromIo(i: Io) ?*Sim {
    if (i.vtable != &vtable and i.vtable != &telling_vtable) return null;
    return @ptrCast(@alignCast(i.userdata.?));
}

fn fromUserdata(userdata: ?*anyopaque) *Sim {
    return @ptrCast(@alignCast(userdata.?));
}

// ===========================================================================
// Run lifecycle

pub fn beginRun(s: *Sim, seed: u64, persona: Persona) void {
    tls_sim = s;
    s.run_serial = nextSerial();
    s.starting = true;
    s.crash_at = null;
    s.limits_hit = 0;
    s.resources_noted = 0;
    // The variables of the thread that runs it.
    s.task_copies.beginRun();
    s.seed = seed;
    s.persona = persona;
    s.decider = .init(seed);
    // Every draw of the run, from here on, is keyed (M3).
    s.tasks[0].keys = .root;
    s.tasks[0].children = 0;
    s.tasks[0].thread_id = thread_id_base;
    s.next_thread_id = thread_id_base + 1;
    s.decider.ctx = &s.tasks[0].keys;
    s.decider.overlay = s.overlay;
    s.decider.armBranches();
    if (s.reached) |r| r.begin();
    s.decider.recorder = s.recorder;
    s.decider.domain_log = s.domain_log;
    s.decider.anchors = s.anchors;
    s.decider.on_draw = if (s.history != null) .{ .ctx = s, .f = historyDraw } else if (s.marks != null) .{ .ctx = s, .f = markDraw } else null;
    s.decider.on_natural = .{ .ctx = s, .f = recordDecision };
    s.decider.latency_hook = if (s.config.latency_classes) .{ .ctx = s, .f = latencyClasses } else null;
    if (s.sec) |a| a.provider.begin_run(a.ctx, seed);
    if (s.coverage) |m| m.clear();
    s.prev_kind = 0;
    s.plan = .init(s.config.faults);
    if (s.config.swarm) s.plan.drawSwarm(&s.decider);
    if (s.omit) |*o| o.beginRun();
    s.rules.clear();
    s.strays.clear();
    s.holds.clear();
    s.rule_short = null;
    s.expect_broken = null;
    s.trace.reset();
    s.now_ns = 0;
    s.starting = false;
    const drift_max = s.config.faults.clock_drift_ppm_max;
    const drift_on = drift_max > 0 and s.plan.isEnabled(.clock_drift);
    for (s.nodes) |*n| {
        n.vfs.reset(persona);
        n.real_offset_ns = 0;
        n.disk_extra_ns = 0;
        n.op_extra_ns = 0;
        n.crash_count = 0;
        n.drift_ppm = 0;
        n.heap.reset();
        n.heap.clearWatches();
        n.heap.oom_ppm = if (s.plan.isEnabled(.oom)) s.config.faults.oom_ppm else 0;
        if (drift_on) {
            const span: u64 = 2 * @as(u64, drift_max);
            n.drift_ppm = @as(i32, @intCast(s.decider.range(.clock, 0, span))) - @as(i32, @intCast(drift_max));
        }
    }
    s.vfs = &s.nodes[0].vfs;
    if (s.users_set) @memset(s.users, .{});
    s.users_set = false;
    s.create_want = null;
    if (s.users.len != 0 and s.modelsPermissions()) s.vfs.who = &s.users[0];
    s.net.reset();
    s.net.begin(s.config.net);
    s.resetProcs(true);
    s.programs_len = 0;
    s.hosts_len = 0;
    s.daemon_error = null;
    s.daemons_spawned = 0;
    s.stats = .{};
    s.chaos_active = false;
    s.spinning = 0;
    s.security_places = @splat(.{});
    s.own_work = 0;
    s.alone = 0;
    s.gives_way = false;
    if (s.weak) |w| w.reset();
    s.services = null;
    s.heal_at_ns = 0;
    _ = s.fuzz_arena.reset(.retain_capacity);
    s.boot_count = 1;
    s.crash_count = 0;
    s.deadlocked = false;
    s.watchReset();
    if (s.omit) |*o| s.promiseArm(0x6f6d_6974_7465_6421, "the run ends", 0, 0, o.stepsMax());
    s.procs_next = @splat(1);
    s.resetSignals();
    s.control = 0;
    s.root_bounds = fiber.currentBounds();

    for (s.tasks) |*t| t.state = .free;
    s.runq.clear();
    @memset(s.timers, no_timer);
    s.timer_heap_len = 0;
    s.current = 0;
    s.resetTask(0);
    s.tasks[0].state = .runnable;
    s.runq.insert(0);
    s.rebuildFreeList();
    s.pctBegin();
    @memset(s.begun_words, 0);
    s.begun_words[0] = 1;
    s.tasks_begun = 0;
    s.interleavable = false;
}

/// At the end of a run of a campaign: counts it in `runs_several` and
/// `runs_interleaved`.
pub fn countConcurrency(s: *Sim) void {
    if (s.tasks_begun < 3) return;
    s.runs_several += 1;
    if (s.interleavable) s.runs_interleaved += 1;
}

/// The keys of a `.pct` run's own draws. The task that runs the body
/// starts its counters at 0 (`drive`), so draws made here on a task's
/// keys would be the body's first draws over again.
const pct_key_path: u64 = 0x5043_5400_0000_0001;

/// Draws what a `.pct` run needs: where its change points are, and a
/// priority for each task that exists. At the start of a run and again
/// at `reseed`, so that a run started from a snapshot of its setup and
/// one that ran its setup continue alike.
fn pctBegin(s: *Sim) void {
    s.pct_step = 0;
    s.pct_clock = 0;
    s.pct_floor = pct_changed;
    s.pct_points_len = 0;
    if (s.config.schedule != .pct) return;
    var keys: decide.KeyContext = .{ .path = pct_key_path, .counters = @splat(0) };
    const ctx = s.decider.ctx;
    s.decider.ctx = &keys;
    defer s.decider.ctx = ctx;
    const depth: usize = @max(1, @min(s.config.pct_depth, pct_points_max + 1));
    const steps: u64 = if (s.config.pct_steps != 0) s.config.pct_steps else @as(u64, 16) << @intCast(s.decider.uniform(.schedule, 11));
    // A point is a step number from 1; 0, the benign draw, is no point.
    for (s.pct_points[0 .. depth - 1]) |*p| p.* = s.decider.uniform(.schedule, steps + 1);
    s.pct_points_len = @intCast(depth - 1);
    for (s.tasks) |*t| {
        if (t.state == .free) continue;
        t.prio = pct_base + @as(u32, @intCast(s.decider.uniform(.schedule, 1 << 20)));
        t.last_ran = 0;
    }
}

/// The priority of a task that starts: the first scheduling decision on
/// the task's own keys, which no other draw has.
fn pctSpawned(s: *Sim, t: *Task) void {
    const ctx = s.decider.ctx;
    s.decider.ctx = &t.keys;
    defer s.decider.ctx = ctx;
    t.prio = pct_base + @as(u32, @intCast(s.decider.uniform(.schedule, 1 << 20)));
}

/// The runnable task with the highest priority. Among equals the current
/// task stays, or else the lowest id runs: with every draw benign (a
/// shrink candidate) that is the order the random schedule has too,
/// until a task has waited `pct_spin_max` steps.
fn pctBest(s: *Sim) TaskId {
    assert(s.runq.count > 0);
    var best: TaskId = 0;
    var best_prio: u32 = 0;
    var found = false;
    for (s.runq.words, 0..) |word, w| {
        var rest = word;
        while (rest != 0) : (rest &= rest - 1) {
            const id: TaskId = @intCast(w * 64 + @ctz(rest));
            const p = s.tasks[id].prio;
            if (!found or p > best_prio or (p == best_prio and id == s.current)) {
                best = id;
                best_prio = p;
                found = true;
            }
        }
    }
    return best;
}

/// A simulated operation under `.pct`, with more than one task runnable:
/// counts the step, drops the current task at a change point or when
/// another has waited too long, and says whether another task must run
/// now.
fn pctStep(s: *Sim) bool {
    const t = &s.tasks[s.current];
    s.pct_step += 1;
    s.pct_clock += 1;
    t.last_ran = s.pct_clock;
    for (s.pct_points[0..s.pct_points_len], 0..) |p, i| {
        if (p == s.pct_step) t.prio = pct_base - 1 - @as(u32, @intCast(i));
    }
    s.pctFair();
    return s.pctBest() != s.current;
}

/// A task that could run and has not for `pct_spin_max` steps: the task
/// about to run, which is above it, goes below every other. Tasks above
/// it that take turns by blocking go one at a time, `pct_spin_max` steps
/// apart.
fn pctFair(s: *Sim) void {
    // Not always as long, once it has happened a few times: a loop that
    // takes and gives back would always be stopped at the same place.
    const demoted = pct_changed - s.pct_floor;
    const spin_max = pct_spin_max + if (demoted < 4) 0 else (@as(u64, demoted) *% 0x9E37_79B9_7F4A_7C15) >> 58;
    var starved = false;
    for (s.runq.words, 0..) |word, w| {
        var rest = word;
        while (rest != 0) : (rest &= rest - 1) {
            starved = starved or s.pct_clock - s.tasks[w * 64 + @ctz(rest)].last_ran > spin_max;
        }
    }
    if (!starved) return;
    const best = &s.tasks[s.pctBest()];
    // The one that waited is the one about to run.
    if (s.pct_clock - best.last_ran > spin_max) return;
    s.pct_floor -= 1;
    best.prio = s.pct_floor;
    for (s.runq.words, 0..) |word, w| {
        var rest = word;
        while (rest != 0) : (rest &= rest - 1) {
            const other = &s.tasks[w * 64 + @ctz(rest)];
            if (s.pct_clock - other.last_ran > spin_max) other.last_ran = s.pct_clock;
        }
    }
}

pub fn endRun(s: *Sim) void {
    assert(s.current == 0);
    if (s.omit) |*o| o.endRun(s.sched_points);
    // A daemon parked in `accept` or `read` when a run ends is normal for
    // a server, so these drops are not noted (`noteDropped`): only a
    // crash's are. What such a daemon's C library holds is still the
    // process's.
    for (s.tasks) |*t| t.in_call = false;
    s.abandonAllExcept(0, 0);
    s.plan.clearTargeted();
    s.rules.clear();
    s.strays.clear();
    s.holds.clear();
}

fn resetTask(s: *Sim, id: TaskId) void {
    const t = &s.tasks[id];
    if (s.omit) |*o| o.newTask(@intCast(id));
    t.node = 0;
    t.proc = 0;
    t.prog = no_prog;
    t.reaper = false;
    t.runner = false;
    t.worker = false;
    t.signaled = .no;
    t.signal_block = false;
    t.woke_by_signal = false;
    t.daemon = false;
    t.harness = false;
    t.chaos = false;
    t.rules_quiet = 0;
    t.emulating = 0;
    t.no_wait = false;
    t.fd_held = 0;
    t.fd_made = false;
    t.rule_draws = @splat(0);
    t.net_short_op = null;
    t.expect_pending = 0;
    t.call_context = null;
    t.rec_pending = rules_mod.Recorder.nothing;
    t.expect_held = false;
    t.block = .none;
    t.cancelable_block = false;
    t.deadline_ns = null;
    t.woke_by_timeout = false;
    t.woke_by_futex = false;
    t.cancel_requested = false;
    t.in_call = false;
    t.cancel_protection = .unblocked;
    t.awaiter = null;
    t.group = null;
    t.start = .none;
    t.result_len = 0;
    t.stores_len = 0;
}

/// Rebuilds the free list so that ids are handed out lowest first.
fn rebuildFreeList(s: *Sim) void {
    s.free_len = 0;
    var i: usize = s.tasks.len;
    while (i > 1) {
        i -= 1;
        if (s.tasks[i].state != .free) continue;
        s.free_ids[s.free_len] = @intCast(i);
        s.free_len += 1;
    }
}

/// Drops every task except `keep_a` and `keep_b` without running them
/// further (a crash, or the end of a run).
fn abandonAllExcept(s: *Sim, keep_a: TaskId, keep_b: TaskId) void {
    for (s.tasks, 0..) |*t, i| {
        if (i == keep_a or i == keep_b) continue;
        if (t.state == .free) continue;
        s.noteDropped(t);
        t.state = .free;
        s.runq.remove(@intCast(i));
    }
    s.rebuildFreeList();
}

/// A task is dropped without running further. If it was inside an
/// emulated system call, the C library that made the call may hold a
/// lock or be half way through changing its own state, and that state is
/// the process's: later runs inherit it (plan §9.2).
fn noteDropped(s: *Sim, t: *const Task) void {
    s.secSync(.release, s.slotOfTask(t), seam.downKey(t.node));
    // Whatever runs next has seen what it did.
    if (s.weak) |w| w.fence(s.slotOfTask(t));
    if (t.state == .finished or !t.in_call) return;
    if (syscalls.droppedInCallNote(s.seed)) {
        if (s.config.report) std.debug.print("tardis: a task was dropped inside a system call (seed=0x{x}): a C library it was in may keep a lock or half-changed state into later runs\n", .{s.seed});
    }
}

/// A keyed draw while `marks` is set. The trace has just noted it, when it
/// was a kept one (`recordDecision`).
fn markDraw(ctx: *anyopaque, stream: decide.Stream, key: u64, _: u64) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    const m = s.marks orelse return;
    // One that only an overlay makes (`Decider.steer`) has no domain to say
    // what it is.
    var d: explain.Decision = .{ .key = key, .class = if (stream == .crash) .crash_survival else .fault_other, .time_ns = 0, .task = 0, .node = 0, .events_before = 0 };
    // Before the run's first event (`FaultPlan.drawSwarm`) clock and trace
    // are still the last run's.
    if (!s.starting) {
        d.time_ns = s.now_ns;
        d.task = @intCast(s.current);
        d.node = s.tasks[s.current].node;
        d.events_before = s.trace.count -| 1;
    }
    m.add(d);
}

fn recordDecision(ctx: *anyopaque, stream: decide.Stream, key: u64, forced: bool) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    s.record(.decision, @backingInt(stream), key, @intFromBool(forced), @tagName(stream));
}

/// One scheduling step of a run: a task running from the point it was
/// chosen until it next yields or blocks, with what it touched outside its
/// own node. Two steps that are `independent` leave the same state in
/// either order.
pub const Step = struct {
    task: TaskId,
    node: NodeId,
    /// Keyed draws logged when the step ended (`open_end` while it runs).
    end_draws: usize = open_end,
    /// The tasks runnable when it was chosen (bit per task id).
    runnable: u64,
    /// The tasks it woke.
    woke: u64 = 0,
    /// The datagram inboxes (node, port) it read or wrote.
    inboxes: [inboxes_max]u32 = undefined,
    inboxes_len: u8 = 0,
    /// It did something whose effect on other nodes is not tracked, so it
    /// is dependent with every step.
    global: bool,

    pub const inboxes_max = 6;
    pub const open_end = std.math.maxInt(usize);

    fn bit(id: TaskId) u64 {
        return @as(u64, 1) << @as(u6, @intCast(id));
    }

    pub fn independent(a: *const Step, b: *const Step) bool {
        if (a.global or b.global) return false;
        // Tasks of one node share its memory, files and sockets.
        if (a.node == b.node) return false;
        if (a.woke & bit(b.task) != 0 or b.woke & bit(a.task) != 0) return false;
        for (a.inboxes[0..a.inboxes_len]) |x| {
            for (b.inboxes[0..b.inboxes_len]) |y| if (x == y) return false;
        }
        return true;
    }

    /// True when `b`, run right after `a`, could have run before it with
    /// the same result, and that order comes first in the search (the
    /// lower task id first): this order need not be explored.
    pub fn redundantAfter(b: *const Step, a: *const Step) bool {
        if (b.task >= a.task) return false;
        if (a.runnable & bit(b.task) == 0) return false;
        return a.independent(b);
    }
};

pub const StepLog = struct {
    steps: []Step,
    len: usize = 0,
    /// More steps than fit: the later ones are not logged.
    overflowed: bool = false,

    pub fn init(buffer: []Step) StepLog {
        return .{ .steps = buffer };
    }

    pub fn slice(l: *const StepLog) []const Step {
        return l.steps[0..l.len];
    }
};

/// The state `Options.setup` leaves, kept so that later iterations start
/// from a copy of it instead of running setup again.
///
/// Setup is deterministic (it runs with the campaign's setup seed), so
/// every iteration's setup on one persona leaves the same state. There is
/// one snapshot per persona (`Shot`). A snapshot holds what
/// setup can change in a simulator that is otherwise as `beginRun` leaves
/// it: each node's filesystem (sharing its pages, `Vfs.Snapshot`) and
/// clock offset, the virtual time, the body task's decision counters, the
/// trace so far, the coverage bits, the cost counters and the host names.
/// It is only taken when setup changed nothing else: no task, socket,
/// heap block or open handle is left, no link was cut, nothing crashed, no
/// assertion was counted, and no security layer or decision overlay is
/// attached. Otherwise setup runs every iteration, as before.
///
/// A filesystem's snapshot shares its pages with the running filesystem,
/// and a filesystem holds the pages of one state: when a run on another
/// persona begins, the snapshot whose pages are there (`resident`) copies
/// them out, and a warm start on its persona later copies them back. A
/// campaign on one persona never copies.
///
/// Every `check_every`-th use of a snapshot runs setup for real and
/// compares the result with it. A difference turns warm starts off for
/// the rest of the simulator's life.
pub const Warm = struct {
    /// Warm starts are given up for the rest of the simulator's life.
    off: bool = false,
    /// False: setup runs every iteration (`Options.warm_restore`).
    enabled: bool = true,
    /// This run re-runs setup to compare it with the snapshot of
    /// `verified`. Still set at the next run: setup did not finish.
    verifying: bool = false,
    verified: Persona = undefined,
    /// Assertion catalog totals before setup: setup must not count any.
    catalog_len: usize = 0,
    catalog_reached: u64 = 0,
    /// Warm starts made from a snapshot, and setups re-run to check one.
    restores: u64 = 0,
    checks: u64 = 0,
    mismatches: u64 = 0,
    interruptions: u8 = 0,
    /// One snapshot per persona: a campaign takes its personas in turn.
    shots: [personas_len]Shot = @splat(.{}),
    /// The persona whose snapshot's pages are in the filesystems now,
    /// pinned. Any other snapshot holds a copy of its pages.
    resident: ?Persona = null,

    pub const personas_len = std.enums.values(Persona).len;
    pub const check_every = 64;
    /// Runs that could not use the snapshots before warm starts give up.
    pub const interruptions_max = 4;

    const Clock = struct { drift_ppm: i32, real_offset_ns: i64, disk_extra_ns: u64, op_extra_ns: u64 };

    /// What setup left on one persona.
    pub const Shot = struct {
        ready: bool = false,
        /// The filesystems' pages are copied into `files` (`Vfs.savePages`).
        saved: bool = false,
        /// Warm starts from this snapshot and checks of it.
        uses: u64 = 0,
        setup_seed: u64 = 0,
        now_ns: u64 = 0,
        stats: Stats = .{},
        keys: decide.KeyContext = .root,
        keyed_draws: u64 = 0,
        last_key: u64 = 0,
        prev_kind: u64 = 0,
        trace_hash: u64 = 0,
        trace_count: u64 = 0,
        ring_next: usize = 0,
        ring: []trace_mod.Event = &.{},
        coverage: []u64 = &.{},
        hosts: []Host = &.{},
        clocks: []Clock = &.{},
        files: []vfs_mod.Vfs.Snapshot = &.{},

        fn drop(t: *Shot, gpa: Allocator) void {
            for (t.files) |*f| f.deinit(gpa);
            gpa.free(t.files);
            gpa.free(t.clocks);
            gpa.free(t.hosts);
            gpa.free(t.coverage);
            gpa.free(t.ring);
            t.* = .{};
        }
    };

    /// True if a snapshot is held.
    pub fn active(w: *const Warm) bool {
        for (w.shots) |t| if (t.ready) return true;
        return false;
    }

    fn drop(w: *Warm, gpa: Allocator) void {
        for (&w.shots) |*t| t.drop(gpa);
        w.resident = null;
    }
};

fn catalogReached(s: *const Sim) u64 {
    var n: u64 = 0;
    for (s.catalog.entries[0..s.catalog.len]) |e| n += e.reached_count;
    return n;
}

/// True if this run may start from a snapshot, or have one taken: a plain
/// campaign run, with nothing that changes or watches setup's decisions.
fn warmPlainRun(s: *const Sim) bool {
    return s.warm.enabled and !s.warm.off and s.sec == null and s.overlay == null and
        s.recorder == null and s.domain_log == null and s.marks == null and s.anchors == null and
        s.step_log == null and s.history == null and s.auto_chaos == null;
}

/// True if the simulator differs from a fresh run only in what the
/// snapshot holds.
fn warmOnlySnapshotState(s: *const Sim) bool {
    // Setup and the body run on one task (`control`); the root task
    // waits for it.
    const me = s.current;
    if (me != s.control or s.runq.count != 1 or s.timer_heap_len != 0) return false;
    // A progress watch armed by setup is not in a snapshot, and neither
    // are the unmodelled calls setup made.
    if (s.watches_armed != 0 or s.refused_len != 0) return false;
    // The atomics' histories are not in a snapshot.
    if (s.weak != null) return false;
    // Nor is another user a process runs as.
    if (s.users_set) return false;
    // Nor is what a process has said of signals.
    if (s.signals_used) return false;
    for (s.tasks, 0..) |t, i| {
        if (i != 0 and i != me and t.state != .free) return false;
    }
    if (s.tasks[me].children != 0 or s.tasks[me].stores_len != 0 or s.daemons_spawned != 0) return false;
    if (s.daemon_error != null or s.deadlocked or s.chaos_active or s.heal_at_ns != 0) return false;
    if (s.boot_count != 1 or s.crash_count != 0) return false;
    // Nor is a crash setup armed (`Env.crashAt`), nor a limit it reached.
    if (s.crash_at != null or s.limits_hit != 0 or s.resources_noted != 0) return false;
    if (s.plan.hasTargeted() or !s.net.pristine()) return false;
    // Nor are rules registered by setup (`Env.calls`).
    if (s.rules.len != 0 or s.strays.len != 0 or s.holds.len != 0 or s.anyOuterLock()) return false;
    // Programs registered by setup, processes and pipes are not in a snapshot.
    if (s.programs_len != 0 or !s.pipes.pristine()) return false;
    if (s.catalog.len != s.warm.catalog_len or s.catalogReached() != s.warm.catalog_reached) return false;
    for (s.nodes) |*n| {
        if (n.crash_count != 0 or !n.heap.pristine() or !n.vfs.noHandles()) return false;
    }
    return true;
}

/// Another persona's run is about to write the filesystems, whose pages
/// the resident snapshot shares: the snapshot gets its own copy of them.
/// Called on freshly reset filesystems, before anything is written.
fn warmEvict(s: *Sim) void {
    const w = &s.warm;
    const r = w.resident orelse return;
    w.resident = null;
    const t = &w.shots[@backingInt(r)];
    if (!t.ready or t.saved) return;
    for (s.nodes, t.files) |*n, *f| {
        n.vfs.savePages(f, s.gpa) catch {
            t.drop(s.gpa);
            return;
        };
    }
    t.saved = true;
}

/// Before setup: starts the run from the snapshot if there is one. True
/// if it did, and setup must not run.
pub fn warmRestore(s: *Sim) bool {
    const w = &s.warm;
    if (w.verifying) {
        // The last check's setup never reached `warmCapture`: the pages
        // it was rewriting may not be the snapshot's any more.
        w.shots[@backingInt(w.verified)].drop(s.gpa);
        if (w.resident == w.verified) w.resident = null;
    }
    w.verifying = false;
    if (!s.warmPlainRun()) {
        // This run's setup may decide differently (a shrink candidate, a
        // replay) and write other bytes into the pages a snapshot
        // shares, which `reset` has just freed: the snapshots go.
        if (w.active()) {
            w.drop(s.gpa);
            w.interruptions += 1;
            w.off = w.interruptions > Warm.interruptions_max;
        }
        w.resident = null;
        return false;
    }
    w.catalog_len = s.catalog.len;
    w.catalog_reached = s.catalogReached();
    if (w.resident != s.persona) s.warmEvict();
    const t = &w.shots[@backingInt(s.persona)];
    if (!t.ready) return false;
    if (t.setup_seed != s.seed) {
        // Another setup seed: its setup leaves another state.
        t.drop(s.gpa);
        w.resident = null;
        return false;
    }
    if (t.uses % Warm.check_every == 0) {
        // Setup runs and writes the pages itself; `warmCapture` compares.
        w.verifying = true;
        w.verified = s.persona;
        return false;
    }
    t.uses += 1;
    w.restores += 1;
    for (s.nodes, t.files, t.clocks) |*n, *f, c| {
        if (w.resident == null) n.vfs.loadPages(f);
        n.vfs.restore(f);
        n.drift_ppm = c.drift_ppm;
        n.real_offset_ns = c.real_offset_ns;
        n.disk_extra_ns = c.disk_extra_ns;
        n.op_extra_ns = c.op_extra_ns;
    }
    w.resident = s.persona;
    s.now_ns = t.now_ns;
    s.stats = t.stats;
    s.tasks[s.current].keys = t.keys;
    s.decider.keyed_draws = t.keyed_draws;
    s.decider.last_key = t.last_key;
    s.prev_kind = t.prev_kind;
    s.trace.hash = t.trace_hash;
    s.trace.count = t.trace_count;
    s.trace.ring_next = t.ring_next;
    @memcpy(s.trace.ring, t.ring);
    if (s.coverage) |m| @memcpy(m.words, t.coverage);
    @memcpy(s.hosts[0..t.hosts.len], t.hosts);
    s.hosts_len = @intCast(t.hosts.len);
    return true;
}

/// After setup ran: takes the snapshot, or compares this setup's result
/// with it.
pub fn warmCapture(s: *Sim) void {
    const w = &s.warm;
    if (!s.warmPlainRun()) return;
    if (!s.warmOnlySnapshotState()) {
        w.drop(s.gpa);
        w.off = true;
        return;
    }
    const t = &w.shots[@backingInt(s.persona)];
    if (t.ready) {
        if (!w.verifying) return;
        w.verifying = false;
        t.uses += 1;
        w.checks += 1;
        var same = s.now_ns == t.now_ns and s.trace.hash == t.trace_hash and s.trace.count == t.trace_count and
            s.tasks[s.current].keys.eql(&t.keys) and s.hosts_len == t.hosts.len;
        for (s.nodes, t.files, t.clocks) |*n, *f, c| {
            same = same and n.vfs.matches(f) and n.drift_ppm == c.drift_ppm and n.real_offset_ns == c.real_offset_ns and n.disk_extra_ns == c.disk_extra_ns and n.op_extra_ns == c.op_extra_ns;
            if (same and t.saved) same = n.vfs.pagesMatch(f);
        }
        if (!same) {
            w.mismatches += 1;
            w.drop(s.gpa);
            w.off = true;
            return;
        }
        // The pages this setup wrote are the snapshot's: pin them again.
        for (s.nodes, t.files) |*n, *f| n.vfs.restore(f);
        w.resident = s.persona;
        return;
    }
    s.warmTake(t) catch {
        w.drop(s.gpa);
        w.off = true;
    };
}

fn warmTake(s: *Sim, t: *Warm.Shot) !void {
    const gpa = s.gpa;
    t.ring = try gpa.dupe(trace_mod.Event, s.trace.ring);
    t.coverage = if (s.coverage) |m| try gpa.dupe(u64, m.words[0..]) else &.{};
    t.hosts = try gpa.dupe(Host, s.hosts[0..s.hosts_len]);
    t.clocks = try gpa.alloc(Warm.Clock, s.nodes.len);
    for (s.nodes, t.clocks) |n, *c| c.* = .{ .drift_ppm = n.drift_ppm, .real_offset_ns = n.real_offset_ns, .disk_extra_ns = n.disk_extra_ns, .op_extra_ns = n.op_extra_ns };
    const files = try gpa.alloc(vfs_mod.Vfs.Snapshot, s.nodes.len);
    var taken: usize = 0;
    errdefer {
        // The nodes whose snapshot was taken keep no reference for it.
        for (s.nodes[0..taken], files[0..taken]) |*n, *f| {
            n.vfs.unpin();
            f.deinit(gpa);
        }
        gpa.free(files);
    }
    for (s.nodes, files) |*n, *f| {
        f.* = try n.vfs.snapshot(gpa);
        taken += 1;
    }
    t.files = files;
    t.setup_seed = s.seed;
    t.now_ns = s.now_ns;
    t.stats = s.stats;
    t.keys = s.tasks[s.current].keys;
    t.keyed_draws = s.decider.keyed_draws;
    t.last_key = s.decider.last_key;
    t.prev_kind = s.prev_kind;
    t.trace_hash = s.trace.hash;
    t.trace_count = s.trace.count;
    t.ring_next = s.trace.ring_next;
    t.ready = true;
    s.warm.resident = s.persona;
}

/// What a run has done so far, kept so that two runs that did the same
/// things in a different order get the same value (`state`), and are known
/// to be in the same state.
///
/// Each node has a hash of its own events in their order: what its tasks
/// did, which of them ran, and every keyed draw they made with its value.
/// Each datagram inbox has a hash of its sends, receives, binds and closes
/// in their order. Everything else (streams, spawns, crashes, link
/// changes, futexes, clock steps, time advancing) is folded together with
/// all of the above at the moment it happens, so nothing is reordered
/// across it.
///
/// A task's behaviour is a function of what it observes: its draws, its
/// node's files and memory, what it receives, and the clock. So equal
/// histories mean equal states, as long as tasks on different nodes share
/// no memory except through the simulator (the assumption of
/// `ExhaustiveOptions.reduce`).
pub const History = struct {
    nodes: []u64,
    global: u64 = 0,
    inbox_keys: [inboxes_max]u32 = undefined,
    inbox_hashes: [inboxes_max]u64 = undefined,
    inboxes_len: u8 = 0,
    points: []Point,
    len: usize = 0,
    /// Something the histories do not capture: no more points are logged.
    blind: bool = false,
    how: How = .nodes,
    /// With `.tasks`.
    orders: ?*Orders = null,
    /// With `.whole`: the draws taken in.
    drawn: usize = 0,

    /// What makes two states one.
    pub const How = enum {
        /// Each node did the same (above).
        nodes,
        /// The whole run went the same way, but for preemptions after which
        /// the same task went on: every choice there was is in `global`, so
        /// nothing is assumed of what tasks share, and nothing makes it
        /// blind (revision 223).
        whole,
        /// Each task did the same, after the same steps of the others
        /// (`orders.zig`, revision 223).
        tasks,
    };

    pub const inboxes_max = 32;

    /// The state before a scheduling choice: the keyed draws logged so
    /// far, and the state's hash.
    pub const Point = struct { draws: usize, state: u64 };

    pub fn init(nodes: []u64, points: []Point) History {
        @memset(nodes, 0);
        return .{ .nodes = nodes, .points = points };
    }

    /// Something happened that the hashes do not hold.
    fn goBlind(h: *History) void {
        if (h.how != .whole) h.blind = true;
    }

    pub fn slice(h: *const History) []const Point {
        return h.points[0..h.len];
    }

    fn combined(h: *const History) u64 {
        var x = h.global;
        for (h.nodes, 0..) |n, i| x = decide.mix(x, decide.mix(i, n));
        // Inboxes in no order: they are found in the order they are used.
        var inboxes: u64 = 0;
        for (h.inbox_keys[0..h.inboxes_len], h.inbox_hashes[0..h.inboxes_len]) |k, v| inboxes +%= decide.mix(k, v);
        return decide.mix(x, inboxes);
    }
};

/// An event that stays inside the current task's node.
fn historyNode(s: *Sim, kind: trace_mod.Kind, a: u64, b: u64, c: u64, label: []const u8) void {
    const h = s.history orelse return;
    const lh: u64 = if (label.len == 0) 0 else explore.labelHash(label);
    const what = decide.mix(decide.mix(a, b), decide.mix(c, lh));
    const who = (@as(u64, @backingInt(kind)) << 16) | s.current;
    switch (h.how) {
        .nodes => {
            const n = &h.nodes[s.tasks[s.current].node];
            n.* = decide.mix(decide.mix(n.*, who), what);
        },
        .whole => h.global = decide.mix(decide.mix(h.global, who), what),
        .tasks => {
            h.orders.?.use(s.current, Orders.key(.node, s.tasks[s.current].node), true);
            h.orders.?.note(s.current, decide.mix(who, what));
        },
    }
}

/// The history of each task, if that is the one kept (`History.How`).
pub fn ordersNow(s: *Sim) ?*Orders {
    const h = s.history orelse return null;
    return h.orders;
}

/// The running task uses the program's memory: what the simulator does for
/// it, and the loads and stores of an instrumented program.
pub fn orderMemory(s: *Sim, addr: usize, len: usize, changes: bool) void {
    const o = s.ordersNow() orelse return;
    o.memory(s.current, addr, len, changes);
}

/// The simulator of this thread whose program's loads and stores are asked
/// for (`programAccess`).
pub threadlocal var watching: ?*Sim = null;

/// An instrumented program (`addRaceTest`) is about to load or store. What
/// the simulator does for itself, and inside a call that tells what it uses
/// (`telling`), is no concern of the program's.
pub fn programAccess(s: *Sim, addr: usize, len: usize, changes: bool) void {
    const o = s.ordersNow() orelse return;
    if (s.switching or s.starting or s.own_work > 0 or o.inside[s.current] > 0) return;
    o.accesses += 1;
    o.memory(s.current, addr, len, changes);
}

/// From here to `leave` the running task's loads and stores are the
/// simulator's.
fn enterOrders(s: *Sim) void {
    if (s.ordersNow()) |o| o.inside[s.current] += 1;
}

fn leaveOrders(s: *Sim) void {
    if (s.ordersNow()) |o| o.inside[s.current] -|= 1;
}

/// The program's code runs in a call it made (`async` run at once).
fn startInline(s: *Sim, start: anytype, args: anytype) void {
    const o = s.ordersNow() orelse return @call(.auto, start, args);
    const was = o.inside[s.current];
    o.inside[s.current] = 0;
    @call(.auto, start, args);
    o.inside[s.current] = was;
}

/// Part of tardis with state of its own, which it does not tell of, shares
/// it among tasks: its loads and stores are not the program's.
pub fn orderUnknown(s: *Sim) void {
    if (s.ordersNow() != null) if (s.history) |h| h.goBlind();
}

/// The running task looks at what a test keeps in a type of tardis's own,
/// or changes it: the program's code is told of, that type's is not.
pub fn orderOwn(what: anytype, changes: bool) void {
    const s = activeOrNull() orelse return;
    s.orderMemory(@intFromPtr(what), @sizeOf(@typeInfo(@TypeOf(what)).pointer.child), changes);
}

/// The running task does what may matter to any other, and leaves no event
/// that says so.
pub fn orderAll(s: *Sim) void {
    if (s.ordersNow()) |o| o.fence(0x616C_6C);
}

/// An event that may matter to any node: nothing commutes with it.
fn historyGlobal(s: *Sim, x: u64) void {
    const h = s.history orelse return;
    switch (h.how) {
        .nodes => h.global = decide.mix(h.combined(), x),
        .whole => h.global = decide.mix(decide.mix(h.global, s.current), x),
        .tasks => h.orders.?.fence(x),
    }
}

/// The current task used the datagram inbox at (node, port).
fn historyInbox(s: *Sim, node: NodeId, port: u16) void {
    const h = s.history orelse return;
    const key = (@as(u32, node) << 16) | port;
    switch (h.how) {
        .nodes => {},
        .whole => {
            h.global = decide.mix(h.global, key);
            return;
        },
        .tasks => return h.orders.?.use(s.current, Orders.key(.inbox, key), true),
    }
    const at = for (h.inbox_keys[0..h.inboxes_len], 0..) |k, i| {
        if (k == key) break i;
    } else blk: {
        if (h.inboxes_len == History.inboxes_max) {
            h.blind = true;
            return;
        }
        h.inbox_keys[h.inboxes_len] = key;
        h.inbox_hashes[h.inboxes_len] = 0;
        h.inboxes_len += 1;
        break :blk h.inboxes_len - 1;
    };
    // Who used it, and what that node had done until then.
    const me = s.tasks[s.current].node;
    h.inbox_hashes[at] = decide.mix(h.inbox_hashes[at], decide.mix(me, h.nodes[me]));
}

/// A keyed draw and its value. The scheduler's own draws are left out:
/// what they chose shows as the tasks that ran.
fn historyDraw(ctx: *anyopaque, stream: decide.Stream, key: u64, value: u64) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    const h = s.history orelse return;
    // The whole order takes them from the domain log (`historyPoint`).
    if (stream == .schedule or h.how == .whole) return;
    // The run's own draws (its swarm): there is no task yet.
    if (s.starting) return s.historyGlobal(decide.mix(key, value));
    if (h.orders) |o| return o.note(s.current, decide.mix(key, value));
    const n = &h.nodes[s.tasks[s.current].node];
    n.* = decide.mix(n.*, decide.mix(key, value));
}

/// The state before a scheduling choice.
fn historyPoint(s: *Sim) void {
    const h = s.history orelse return;
    // Whoever runs next was not drawn: this is not the state of a run that
    // is here and may pick.
    if (s.gives_way) return;
    // A security layer keeps state across nodes, and a pending targeted
    // fault counts operations on every node: the histories miss both.
    // So do rules' counts (revision 178).
    if (s.sec != null or s.plan.hasTargeted() or s.rules.len != 0 or s.strays.len != 0 or s.holds.len != 0 or s.anyOuterLock()) h.goBlind();
    // Watches count the steps of all tasks, and a program's system calls
    // tell nothing of what they use.
    if (h.orders) |o| if (o.full or s.watches_armed > 0 or s.config.emulate_syscalls) h.goBlind();
    if (h.blind or h.len == h.points.len) {
        h.blind = true;
        return;
    }
    if (h.how == .whole) {
        // Every draw but the scheduler's: whom it picked shows as the task
        // that runs, and a preemption after which the same task goes on is
        // none. `futexWakeNoYield` says whom it woke.
        const l = s.domain_log.?;
        for (l.slice()[h.drawn..]) |d| switch (d.kind) {
            .preempt, .pick => {},
            else => h.global = decide.mix(h.global, decide.mix(@as(u64, @backingInt(d.kind)) << 32 | @backingInt(d.stream), decide.mix(d.outcomes, d.outcome))),
        };
        h.drawn = l.len;
        // Draws that are not logged are not in it.
        if (l.overflowed) {
            h.blind = true;
            return;
        }
    }
    var x = decide.mix(switch (h.how) {
        .nodes => h.combined(),
        .whole => h.global,
        .tasks => h.orders.?.state(),
    }, s.now_ns);
    for (s.runq.words) |w| x = decide.mix(x, w);
    // The steps a watch has counted, of which some leave no trace: a
    // preemption after which the same task goes on.
    if (s.watches_armed > 0) for (&s.watches) |*w| {
        if (w.armed) x = decide.mix(x, decide.mix(w.last_ns, if (w.within_steps != 0) s.sched_points - w.last_step else 0));
    };
    h.points[h.len] = .{ .draws = if (s.domain_log) |l| l.len else 0, .state = x };
    h.len += 1;
}

/// The step being run, if steps are logged.
fn stepNow(s: *Sim) ?*Step {
    const l = s.step_log orelse return null;
    if (l.len == 0 or l.overflowed) return null;
    const st = &l.steps[l.len - 1];
    return if (st.end_draws == Step.open_end) st else null;
}

/// The running step did something that may matter to any other step.
pub fn touchGlobal(s: *Sim) void {
    if (s.stepNow()) |st| st.global = true;
    s.historyGlobal(0x6C0BA1);
}

/// The running step read or wrote the datagram inbox at (node, port).
fn touchInbox(s: *Sim, node: NodeId, port: u16) void {
    s.historyInbox(node, port);
    const st = s.stepNow() orelse return;
    const key = (@as(u32, node) << 16) | port;
    for (st.inboxes[0..st.inboxes_len]) |k| if (k == key) return;
    if (st.inboxes_len == Step.inboxes_max) {
        st.global = true;
        return;
    }
    st.inboxes[st.inboxes_len] = key;
    st.inboxes_len += 1;
}

/// The running step ends: the current task yields or blocks.
fn endStep(s: *Sim) void {
    const st = s.stepNow() orelse return;
    // A pending targeted fault counts operations on every node.
    if (s.plan.hasTargeted()) st.global = true;
    st.end_draws = if (s.domain_log) |l| l.len else 0;
}

/// `next` was chosen to run.
fn beginStep(s: *Sim, next: TaskId) void {
    const l = s.step_log orelse return;
    if (l.len == l.steps.len) {
        l.overflowed = true;
        return;
    }
    // A security layer keeps state across nodes (taint by content), and
    // tasks beyond the mask cannot be tracked: no reduction then.
    var global = s.sec != null or next >= 64 or s.plan.hasTargeted();
    for (s.runq.words[1..]) |w| global = global or w != 0;
    l.steps[l.len] = .{
        .task = next,
        .node = s.tasks[next].node,
        .runnable = s.runq.words[0],
        .global = global,
    };
    l.len += 1;
}

/// Where an event of a linearizability history fell (`recordHistory`).
pub const HistoryStamp = struct { run: u64, seq: u64, task: u32, ns: u64 };

/// An event of a linearizability history (`lin.History` given
/// `Env.linRecorder`; plan4.md M1, revision 194): a trace note that may
/// matter to every node, so `ExhaustiveOptions.reduce` never moves a step
/// across it and `merge` tells two states apart by the histories recorded.
/// `kind` and `id` say which event, `content` hashes what it carries.
pub fn recordHistory(s: *Sim, kind: u8, id: u64, content: u64) HistoryStamp {
    s.record(.note, kind, id, content, "lin history");
    return .{ .run = s.run_serial, .seq = s.trace.count, .task = s.current, .ns = s.now_ns };
}

/// To the trace, and to nothing else that follows a run.
pub fn traceOnly(s: *Sim, kind: trace_mod.Kind, a: u64, b: u64, c: u64, label: []const u8) void {
    s.trace.node = s.tasks[s.current].node;
    s.trace.record(s.now_ns, s.current, kind, a, b, c, label);
}

pub fn record(s: *Sim, kind: trace_mod.Kind, a: u64, b: u64, c: u64, label: []const u8) void {
    s.traceOnly(kind, a, b, c, label);
    if (s.ordersNow()) |o| switch (kind) {
        // Draws and picks show in what follows from them; a task's end and
        // beginning, and its waits, are told where they are made.
        .decision, .switch_to, .finish => {},
        .spawn => o.note(s.current, decide.mix(b, c)),
        .futex_wait, .futex_wake, .sleep, .random => o.note(s.current, decide.mix(decide.mix(@backingInt(kind), a), decide.mix(b, c))),
        else => {},
    };
    if (s.ordersNow() == null or switch (kind) {
        .decision, .switch_to, .finish, .spawn, .futex_wait, .futex_wake, .sleep, .random => false,
        else => true,
    }) if (s.step_log != null or s.history != null) switch (kind) {
        // The task's own keyed draws: folded as they are made.
        .decision => {},
        // Which task runs on its node (not which one ran before it, on
        // whatever node).
        .switch_to => s.historyNode(kind, 0, b, 0, ""),
        // Time moves when nothing can run: the same in every order, and
        // after it nothing is as before.
        .clock_advance => s.historyGlobal(decide.mix(@backingInt(kind), a)),
        // Scheduling, and the node's files.
        .sleep, .finish, .random => s.historyNode(kind, a, b, c, label),
        .open, .create, .close, .read, .write, .sync, .set_length, .stat => s.historyNode(kind, a, b, c, label),
        .delete, .rename, .mkdir, .dir_read, .fs_link, .chmod => s.historyNode(kind, a, b, c, label),
        // Datagram operations name their inboxes at the call (`touchInbox`).
        // Their socket slots and handles depend on which node bound
        // first, so they are left out: the inbox says which socket.
        .net_send, .net_receive => s.historyNode(kind, 0, b, c, label),
        .net_bind => s.historyNode(kind, a, b, 0, label),
        .net_close => s.historyNode(kind, 0, 0, 0, label),
        else => {
            s.touchGlobal();
            s.historyGlobal(decide.mix(decide.mix(@backingInt(kind), a), decide.mix(b, c)));
        },
    };
    if (s.coverage != null or s.reached != null) {
        switch (kind) {
            // Scheduling noise and decision markers are not behaviour.
            .switch_to, .clock_advance, .sleep, .decision, .spawn, .finish => {},
            else => {
                const lh: u64 = if (label.len == 0) 0 else explore.labelHash(label);
                const feature = decide.mix(decide.mix(s.prev_kind, @backingInt(kind)), lh);
                if (s.coverage) |m| m.set(feature);
                if (s.reached) |r| r.note(feature, s.decider.keyed_draws, false);
                s.prev_kind = @backingInt(kind);
            },
        }
    }
}

// ===========================================================================
// Scheduler

fn boundsOf(s: *Sim, id: TaskId) fiber.Bounds {
    if (id == 0) return s.root_bounds;
    return fiber.boundsOf(s.tasks[id].stack);
}

fn checkCanary(s: *Sim, id: TaskId) void {
    if (id == 0) return;
    if (!fiber.canaryIntact(s.tasks[id].stack)) {
        std.debug.print("tardis: stack overflow in task {d} (seed=0x{x}); raise limits.fiber_stack_bytes\n", .{ id, s.seed });
        @panic("tardis: fiber stack overflow");
    }
}

fn switchToTask(s: *Sim, next: TaskId) void {
    const prev = s.current;
    if (prev == next) return;
    s.alone = 0;
    // The system-call trap's selector is this fiber's (`syscalls.zig`).
    // Switching is the simulator's: no signal of `sysstep.zig` looks at it.
    const selector = syscalls.untrap();
    sysstep.leaving(prev);
    s.checkCanary(prev);
    // A task stopped before its end (a finished task is `.finished`, or
    // `.free` when a group or a daemon's).
    const pt = &s.tasks[prev];
    if (prev != 0 and prev != s.control and !pt.daemon and pt.state != .finished and pt.state != .free) s.interleavable = true;
    s.switching = true;
    s.current = next;
    const begun_bit = @as(u64, 1) << @as(u6, @intCast(next & 63));
    if (s.begun_words[next >> 6] & begun_bit == 0) {
        s.begun_words[next >> 6] |= begun_bit;
        if (!s.tasks[next].daemon) s.tasks_begun += 1;
    }
    s.vfs = &s.nodes[s.tasks[next].node].vfs;
    s.enterUser(next);
    s.decider.ctx = &s.tasks[next].keys;
    s.record(.switch_to, prev, next, 0, "");
    s.tasks[prev].in_call = syscalls.parkedInCall(selector);
    if (syscalls.supported) sysproc.switching(s, prev, next);
    // From here on the named thread-locals are `next`'s.
    s.task_copies.swap(prev, next);
    fiber.switchTo(&s.tasks[prev].ctx, &s.tasks[next].ctx, s.boundsOf(next));
    s.switching = false;
    syscalls.selectorRestore(selector);
    // Resumed: whoever switched back to us set `current`.
    assert(s.current == prev);
}

fn wake(s: *Sim, id: TaskId) void {
    const t = &s.tasks[id];
    if (t.state != .blocked) return;
    t.state = .runnable;
    t.block = .none;
    t.cancelable_block = false;
    t.deadline_ns = null;
    s.timers[id] = no_timer;
    if (!s.isStopped(t)) s.runq.insert(id);
    t.last_ran = s.pct_clock;
    if (!s.in_timers) s.secSync(.wake, s.current, id);
    if (!s.in_timers) if (s.stepNow()) |st| {
        if (id < 64) st.woke |= @as(u64, 1) << @as(u6, @intCast(id)) else st.global = true;
    };
}

const no_timer = std.math.maxInt(u64);

const TimerEntry = struct {
    deadline: u64,
    id: TaskId,

    fn before(a: TimerEntry, b: TimerEntry) bool {
        return if (a.deadline != b.deadline) a.deadline < b.deadline else a.id < b.id;
    }
};

/// A task blocked with a deadline. When the heap is full of stale entries
/// it is rebuilt from `timers`, which holds at most one per task.
fn timerPush(s: *Sim, deadline: u64, id: TaskId) void {
    if (s.timer_heap_len == s.timer_heap.len) {
        s.timer_heap_len = 0;
        for (s.timers, 0..) |d, i| {
            if (d != no_timer and i != id) s.timerInsert(.{ .deadline = d, .id = @intCast(i) });
        }
    }
    s.timerInsert(.{ .deadline = deadline, .id = id });
}

fn timerInsert(s: *Sim, e: TimerEntry) void {
    const h = s.timer_heap;
    var i = s.timer_heap_len;
    s.timer_heap_len += 1;
    while (i > 0) {
        const parent = (i - 1) / 2;
        if (!e.before(h[parent])) break;
        h[i] = h[parent];
        i = parent;
    }
    h[i] = e;
}

fn timerPop(s: *Sim) void {
    const h = s.timer_heap;
    s.timer_heap_len -= 1;
    const n = s.timer_heap_len;
    if (n == 0) return;
    const e = h[n];
    var i: usize = 0;
    while (true) {
        var child = 2 * i + 1;
        if (child >= n) break;
        if (child + 1 < n and h[child + 1].before(h[child])) child += 1;
        if (!h[child].before(e)) break;
        h[i] = h[child];
        i = child;
    }
    h[i] = e;
}

/// The earliest live entry, after dropping the stale ones above it: those
/// whose task was woken, re-blocked with another deadline, or is no longer
/// blocked (freed, dropped), whose `timers` slot is cleared here.
fn timerTop(s: *Sim) ?TimerEntry {
    while (s.timer_heap_len > 0) {
        const e = s.timer_heap[0];
        if (s.timers[e.id] == e.deadline) {
            const t = &s.tasks[e.id];
            if (t.state == .blocked and t.deadline_ns != null) return e;
            s.timers[e.id] = no_timer;
        }
        s.timerPop();
    }
    return null;
}

/// Wakes every blocked task whose deadline has passed.
fn fireTimers(s: *Sim) void {
    s.in_timers = true;
    defer s.in_timers = false;
    while (s.timerTop()) |e| {
        if (e.deadline > s.now_ns) return;
        s.timerPop();
        s.tasks[e.id].woke_by_timeout = true;
        s.wake(e.id);
    }
}

fn earliestDeadline(s: *Sim) ?u64 {
    const e = s.timerTop() orelse return null;
    return e.deadline;
}

/// Picks the next task and switches to it. Returns when the current task is
/// next resumed. The current task may or may not be runnable.
fn reschedule(s: *Sim) void {
    s.endStep();
    if (s.ordersNow()) |o| if (o.calls[s.current] > 0) o.use(s.current, Orders.key(.node, s.currentNode()), true);
    if (s.spinning > 0 and s.tasks[s.current].block != .spin) s.wakeSpinning();
    while (true) {
        s.fireTimers();
        if (s.runq.count > 0) {
            s.sched_points += 1;
            if (s.watches_armed > 0 and s.watchStalls()) {
                // As a deadlock: the driver ends the run. It runs next, not
                // by a draw, so the run ends here whatever else is runnable.
                s.beginStep(0);
                s.switchToTask(0);
                return;
            }
            s.historyPoint();
            // Asked whom to run, a task that goes on begins anew: how long it
            // had gone on is no part of a state.
            if (s.config.schedule == .random and !s.gives_way) s.alone = 0;
            const next = if (s.config.schedule == .pct) next: {
                s.pct_clock += 1;
                s.pctFair();
                const best = s.pctBest();
                s.tasks[best].last_ran = s.pct_clock;
                break :next best;
            } else if (s.gives_way) s.runq.after(s.current) else s.runq.pickNth(s.decider.pick(s.runq.count));
            s.gives_way = false;
            s.beginStep(next);
            if (s.ordersNow()) |o| if (o.calls[next] > 0) o.use(next, Orders.key(.node, s.tasks[next].node), true);
            s.switchToTask(next);
            return;
        }
        if (s.earliestDeadline()) |d| {
            assert(d > s.now_ns);
            s.record(.clock_advance, d - s.now_ns, 0, 0, "");
            s.now_ns = d;
            continue;
        }
        // Nothing runnable and no timers: deadlock.
        s.record(.deadlock, 0, 0, 0, "");
        const root = &s.tasks[0];
        if (root.state == .blocked and root.block == .driver and !s.deadlocked) {
            s.deadlocked = true;
            s.wake(0);
            continue;
        }
        s.dumpTasks();
        std.debug.print("tardis: deadlock: no runnable task and no pending timer (seed=0x{x} persona={s})\n", .{ s.seed, @tagName(s.persona) });
        s.trace.dump(16);
        @panic("tardis: deadlock");
    }
}

/// Another task ran: the loops that wait look again. No order between the
/// two is claimed (the security layer).
fn wakeSpinning(s: *Sim) void {
    for (s.tasks, 0..) |*t, i| {
        if (t.state != .blocked or t.block != .spin) continue;
        t.state = .runnable;
        t.block = .none;
        if (!s.isStopped(t)) s.runq.insert(@intCast(i));
        t.last_ran = s.pct_clock;
    }
    s.spinning = 0;
}

/// The running task repeats one state until another runs (`sysstep.zig`).
/// `came`: it ran before it came to that; else it only looked.
pub fn blockSpin(s: *Sim, came: bool) void {
    if (came and s.spinning > 0) s.wakeSpinning();
    s.touchGlobal();
    if (s.history) |h| h.goBlind();
    s.spinning += 1;
    s.block(.spin, null, false);
}

/// Whether a task but the running one could run now.
pub fn othersRunnable(s: *const Sim) bool {
    return s.runq.count > 1;
}

/// After how many instructions the running thread is stopped, if it is
/// (`Options.thread_preempt_ppm`).
pub fn drawThreadPreempt(s: *Sim) ?u64 {
    if (!s.decider.preempt(s.config.thread_preempt_ppm)) return null;
    const most = @max(1, s.config.thread_preempt_instructions);
    const low = @as(u64, 1) << @intCast(s.decider.range(.schedule, 0, std.math.log2_int(u32, most)));
    return s.decider.range(.schedule, low, @min(most, low * 2 - 1));
}

/// The running thread is stopped between two instructions.
pub fn preemptThread(s: *Sim) void {
    s.touchGlobal();
    if (s.history) |h| h.goBlind();
    s.record(.note, s.current, 0, 0, "stopped between two instructions");
    if (s.watches_armed > 0) s.watchStep();
    if (s.runq.count <= 1) return;
    if (s.config.schedule == .pct and !s.pctStep()) return;
    s.reschedule();
}

/// Whether an address is on the running task's fiber stack.
pub fn onFiberStack(s: *Sim, address: u64) bool {
    if (s.current == 0) return false;
    const stack = s.tasks[s.current].stack;
    return address -% @intFromPtr(stack.ptr) < stack.len;
}

pub const watches_max = 8;

/// One progress watch, or one promise (`Env.promise`): a watch fed once,
/// by its fulfilment. A bound of 0 is not checked.
pub const Watch = struct {
    armed: bool = false,
    /// The name's hash.
    label: u64 = 0,
    name: []const u8 = "",
    /// A promise, and its key.
    promise: bool = false,
    key: u64 = 0,
    within_ns: u64 = 0,
    within_steps: u64 = 0,
    last_ns: u64 = 0,
    last_step: u64 = 0,
};

fn watchReset(s: *Sim) void {
    s.refused_len = 0;
    s.refused_calls = 0;
    s.watches = @splat(.{});
    s.promises.clearRetainingCapacity();
    s.watches_armed = 0;
    s.stalled = null;
    s.sched_points = 0;
}

fn watchSlot(s: *Sim, label: u64) ?*Watch {
    if (s.watches_armed == 0) return null;
    for (&s.watches) |*w| if (w.armed and w.label == label) return w;
    return null;
}

/// Arms (or re-arms with new bounds) the watch `label`, fed now.
pub fn watchArm(s: *Sim, label: u64, name: []const u8, within_ns: u64, within_steps: u64) void {
    const w = s.watchSlot(label) orelse blk: {
        for (&s.watches) |*free| if (!free.armed) {
            s.watches_armed += 1;
            break :blk free;
        };
        @panic("tardis: too many progress watches in one run (8)");
    };
    w.* = .{ .armed = true, .label = label, .name = name, .within_ns = within_ns, .within_steps = within_steps, .last_ns = s.now_ns, .last_step = s.sched_points };
}

fn promiseIndex(s: *const Sim, label: u64, key: u64) ?usize {
    for (s.promises.items, 0..) |*p, i| if (p.label == label and p.key == key) return i;
    return null;
}

/// Promises (`Env.promise`) that `key` of `label` is fulfilled within the
/// bounds; promising it again starts its bounds again. As many as memory
/// holds.
pub fn promiseArm(s: *Sim, label: u64, name: []const u8, key: u64, within_ns: u64, within_steps: u64) void {
    const p: Watch = .{ .armed = true, .label = label, .name = name, .promise = true, .key = key, .within_ns = within_ns, .within_steps = within_steps, .last_ns = s.now_ns, .last_step = s.sched_points };
    if (s.promiseIndex(label, key)) |i| {
        s.promises.items[i] = p;
        return;
    }
    s.promises.append(s.gpa, p) catch @panic("tardis: out of memory for promises");
    s.watches_armed += 1;
}

/// Fulfils the promise `key` of `label`. False when none was outstanding.
pub fn promiseFulfil(s: *Sim, label: u64, key: u64) bool {
    const i = s.promiseIndex(label, key) orelse return false;
    // Ordered: which promise the report names when several run out at
    // once must not depend on which were fulfilled before.
    _ = s.promises.orderedRemove(i);
    s.watches_armed -= 1;
    return true;
}

/// Promises of `label` not yet fulfilled.
pub fn promisesOutstanding(s: *const Sim, label: u64) u32 {
    var n: u32 = 0;
    for (s.promises.items) |*p| n += @intFromBool(p.label == label);
    return n;
}

/// Progress was made on `label`. False when no such watch is armed.
pub fn watchFeed(s: *Sim, label: u64) bool {
    const w = s.watchSlot(label) orelse return false;
    w.last_ns = s.now_ns;
    w.last_step = s.sched_points;
    return true;
}

pub fn watchDisarm(s: *Sim, label: u64) void {
    const w = s.watchSlot(label) orelse return;
    w.armed = false;
    s.watches_armed -= 1;
}

/// Whether a watch has just run out: the driver is then runnable and must
/// run next. Once per run, and only under `check` (a driver to end it).
fn watchStalls(s: *Sim) bool {
    if (s.stalled != null or s.watches_armed == 0) return false;
    const w = s.watchExpired() orelse return false;
    const root = &s.tasks[0];
    if (root.state != .blocked or root.block != .driver) return false;
    s.stalled = w;
    s.record(.note, w.key, 0, 0, if (w.promise) "broken promise" else "livelock");
    s.wake(0);
    return true;
}

/// A simulated operation is a step for the watches whether or not the
/// simulator switches tasks at it: a task that spins is found when it runs
/// alone, and when no preemption is drawn (a shrink candidate, a replay,
/// `preempt_ppm = 0`), where it would otherwise spin for ever.
fn watchStep(s: *Sim) void {
    s.sched_points += 1;
    if (!s.watchStalls()) return;
    s.endStep();
    s.beginStep(0);
    s.switchToTask(0);
}

/// The watch or promise whose bound ran out first, of those that have run
/// out: by virtual time, then by steps (a clock jump can pass several
/// deadlines at once, and the report names the earliest).
fn watchExpired(s: *Sim) ?Watch {
    var best: ?Watch = null;
    var best_ns: u64 = std.math.maxInt(u64);
    var best_step: u64 = std.math.maxInt(u64);
    const consider = struct {
        fn f(w: *const Watch, now_ns: u64, points: u64, b: *?Watch, bn: *u64, bs: *u64) void {
            const by_ns = w.within_ns != 0 and now_ns - w.last_ns > w.within_ns;
            const by_step = w.within_steps != 0 and points - w.last_step > w.within_steps;
            if (!by_ns and !by_step) return;
            const dn = if (by_ns) w.last_ns + w.within_ns else std.math.maxInt(u64);
            const ds = if (by_step) w.last_step + w.within_steps else std.math.maxInt(u64);
            if (dn < bn.* or (dn == bn.* and ds < bs.*)) {
                b.* = w.*;
                bn.* = dn;
                bs.* = ds;
            }
        }
    }.f;
    for (&s.watches) |*w| if (w.armed) consider(w, s.now_ns, s.sched_points, &best, &best_ns, &best_step);
    for (s.promises.items) |*p| consider(p, s.now_ns, s.sched_points, &best, &best_ns, &best_step);
    return best;
}

pub fn block(s: *Sim, reason: Block, deadline_ns: ?u64, cancelable: bool) void {
    const t = &s.tasks[s.current];
    // The wait of a system call tells its caller of a signal instead.
    const in_program = t.emulating == 0 and reason != .spin and reason != .driver;
    if (in_program) {
        t.woke_by_timeout = false;
        t.woke_by_futex = false;
    }
    while (true) {
        if (in_program and s.handlersRan()) {
            // Whoever waits looks again at what for, but for a sleep.
            if (reason != .sleep) return;
            if (deadline_ns) |d| if (s.now_ns >= d) return;
        }
        s.blockOnce(reason, deadline_ns, cancelable);
        if (!in_program) return;
        if (syssignal.sees(s)) continue;
        // Woken for a signal that is another's by now, or nobody's: a
        // sleep has not ended.
        if (reason != .sleep or !t.woke_by_signal) return;
        if (deadline_ns) |d| if (s.now_ns >= d) return;
    }
}

fn blockOnce(s: *Sim, reason: Block, deadline_ns: ?u64, cancelable: bool) void {
    s.atomicFlush();
    const id = s.current;
    const t = &s.tasks[id];
    assert(t.state == .runnable);
    // Canceled between the operation's cancelation point and here, while
    // another task ran: that cancel woke nobody, so do not begin a wait it
    // would have ended. Every caller looks for the cancel next.
    if (cancelable and t.cancel_requested and t.cancel_protection == .unblocked) {
        t.woke_by_timeout = false;
        t.woke_by_futex = false;
        return;
    }
    if ((cancelable or t.signal_block) and t.emulating > 0 and syssignal.interrupts(s)) {
        t.signaled = .wakes;
        t.woke_by_timeout = false;
        t.woke_by_futex = false;
        return;
    }
    t.state = .blocked;
    t.block = reason;
    t.cancelable_block = cancelable;
    t.deadline_ns = deadline_ns;
    // Until when, and below what the clock said: time goes on only when all
    // tasks wait, so what they did tells it already, but for what a node's
    // own clock adds.
    if (s.ordersNow()) |o| if (deadline_ns) |d| o.note(s.current, d);
    s.timers[id] = deadline_ns orelse no_timer;
    if (deadline_ns) |d| s.timerPush(d, id);
    t.woke_by_timeout = false;
    t.woke_by_futex = false;
    t.woke_by_signal = false;
    s.runq.remove(id);
    s.reschedule();
    assert(s.tasks[id].state == .runnable);
    s.weakFence();
}

/// Writes the current task's buffered stores to memory, oldest first.
pub fn atomicFlush(s: *Sim) void {
    s.weakFence();
    s.atomicDrain();
}

/// The same for an atomic operation, which is no fence.
pub fn atomicDrain(s: *Sim) void {
    const t = &s.tasks[s.current];
    // Tasks on any node may read them, wherever it is that they drain.
    if (t.stores_len > 0) s.touchGlobal();
    for (t.stores[0..t.stores_len]) |p| {
        const dst: [*]u8 = @ptrFromInt(p.addr);
        @memcpy(dst[0..p.size], std.mem.asBytes(&p.bits)[0..p.size]);
    }
    t.stores_len = 0;
}

/// C11 atomics: `memory` is given out anew.
pub fn weakForget(s: *Sim, memory: []const u8) void {
    if (s.weak) |w| w.forget(@intFromPtr(memory.ptr), memory.len);
}

/// C11 atomics: the running task meets the others in a simulated operation.
pub fn weakFence(s: *Sim) void {
    if (s.weak) |w| w.fence(s.current);
}

/// C11 atomics (`weak.zig`): a load of what holds `bits` in memory.
pub fn weakLoad(s: *Sim, w: *weak_mod.Weak, addr: usize, bits: u64, order: std.builtin.AtomicOrder) u64 {
    const at = w.locate(addr, bits) orelse {
        w.fence(s.current);
        return bits;
    };
    const n = w.readable(s.current, at, order);
    if (n == 1 or !s.decider.chanceOf(.schedule, .stale_load, weak_mod.odds_ppm)) return w.load(s.current, at, 0, order);
    if (s.history) |h| h.goBlind();
    return w.load(s.current, at, if (n == 2) 1 else s.decider.range(.schedule, 1, n - 1), order);
}

/// A store. Whether memory holds it now.
pub fn weakStore(s: *Sim, w: *weak_mod.Weak, addr: usize, was: u64, bits: u64, order: std.builtin.AtomicOrder) bool {
    const at = w.locate(addr, was) orelse {
        w.fence(s.current);
        return true;
    };
    if (s.history) |h| h.goBlind();
    // All but the last place, which is the benign one.
    return w.store(s.current, at, s.weakBack(w.placeable(s.current, at, order), .store_before), bits, order);
}

/// One of the places in `may`, by how far it is from the last (bit 0).
fn weakBack(s: *Sim, may: u8, class: decide.DrawClass) usize {
    var earlier = may & ~@as(u8, 1);
    if (earlier == 0 or !s.decider.chanceOf(.schedule, class, weak_mod.odds_ppm / 4)) return 0;
    const n = @popCount(earlier);
    if (n > 1) for (0..s.decider.range(.schedule, 0, n - 1)) |_| {
        earlier &= earlier - 1;
    };
    return @ctz(earlier);
}

/// The store a read-modify-write reads: which one, and what it holds.
pub const WeakRead = struct { at: ?u32, back: usize, bits: u64 };

/// The first half of a read-modify-write (`expected`: of a compare and
/// swap), which one of the two below completes with no other task between.
pub fn weakPick(s: *Sim, w: *weak_mod.Weak, addr: usize, was: u64, expected: ?u64, success: std.builtin.AtomicOrder, failure: std.builtin.AtomicOrder) WeakRead {
    const at = w.locate(addr, was) orelse {
        w.fence(s.current);
        return .{ .at = null, .back = 0, .bits = was };
    };
    if (s.history) |h| h.goBlind();
    const back = s.weakBack(w.exchangeable(s.current, at, expected, success, failure), .stale_load);
    return .{ .at = at, .back = back, .bits = w.bitsAt(at, back) };
}

/// It stores `bits`. Whether memory holds them now.
pub fn weakModify(s: *Sim, w: *weak_mod.Weak, read: WeakRead, bits: u64, order: std.builtin.AtomicOrder) bool {
    return w.modify(s.current, read.at orelse return true, read.back, bits, order);
}

/// It stores nothing: a compare and swap that failed.
pub fn weakFailed(s: *Sim, w: *weak_mod.Weak, read: WeakRead, order: std.builtin.AtomicOrder) void {
    _ = w.load(s.current, read.at orelse return, read.back, order);
}

/// Whether a weak compare and swap that would do its work does not.
pub fn weakSpurious(s: *Sim) bool {
    return s.decider.chanceOf(.schedule, .spurious_exchange, weak_mod.odds_ppm / 5);
}

/// The current task stores `bits` to `addr` with a weak ordering: other
/// tasks see it when the buffer drains.
pub fn atomicBuffer(s: *Sim, addr: usize, bits: u64, size: u8) void {
    const t = &s.tasks[s.current];
    // The histories do not hold what is buffered: no more states merge.
    if (s.history) |h| h.goBlind();
    if (t.stores_len == stores_max) s.atomicDrain();
    t.stores[t.stores_len] = .{ .addr = addr, .bits = bits, .size = size };
    t.stores_len += 1;
}

/// The current task's latest buffered store to `addr`, if any.
pub fn atomicBuffered(s: *Sim, addr: usize) ?u64 {
    const t = &s.tasks[s.current];
    var i: usize = t.stores_len;
    while (i > 0) {
        i -= 1;
        if (t.stores[i].addr == addr) return t.stores[i].bits;
    }
    return null;
}

/// An atomic operation: memory other tasks (on any node) may share, and
/// a point where another task may run. The task's buffered stores drain
/// here unless a keyed decision holds them (benign: they drain).
pub fn atomicPoint(s: *Sim, hold_ppm: decide.Ppm) void {
    s.enterOrders();
    defer s.leaveOrders();
    // Which memory, `atomicOrders` tells.
    if (s.ordersNow() == null) s.touchGlobal();
    if (s.tasks[s.current].stores_len > 0 and !s.decider.chanceOf(.schedule, .store_held, hold_ppm)) s.atomicDrain();
    if (s.watches_armed > 0) s.watchStep();
    if (s.runq.count <= 1) return;
    if (s.config.schedule == .pct) {
        if (s.pctStep()) s.reschedule();
        return;
    }
    if (s.goesOn()) return;
    s.reschedule();
}

/// Whether the running task goes on past this operation though another
/// could run. One that has gone on for `pct_spin_max` of them may be
/// waiting for another by looking, and gives way to the next: with every
/// decision benign, as in a shrunk run, nothing else would stop it.
fn goesOn(s: *Sim) bool {
    if (s.decider.preempt(s.config.preempt_ppm)) return false;
    s.alone += 1;
    if (s.alone < pct_spin_max) return true;
    s.gives_way = true;
    return false;
}

/// `Env.slowNode`: the operation begins later.
fn nodeSpeed(s: *Sim) void {
    const t = &s.tasks[s.current];
    const extra = s.nodes[t.node].op_extra_ns;
    if (extra == 0 or t.harness or t.rules_quiet != 0) return;
    // How the wait before this one ended is for whoever made it to ask
    // (`futexWaitSyscall`): this one says nothing of it.
    const by_timeout = t.woke_by_timeout;
    const by_futex = t.woke_by_futex;
    s.sleepUntil(s.now_ns +| extra, false);
    t.woke_by_timeout = by_timeout;
    t.woke_by_futex = by_futex;
}

/// A scheduling point: possibly yield to another runnable task.
fn maybeYield(s: *Sim) void {
    if (s.history) |h| if (h.how == .whole) s.historyGlobal(0x6F70);
    s.atomicFlush(); // a simulated operation: the store buffer has drained
    if (s.watches_armed > 0) s.watchStep();
    s.nodeSpeed();
    if (s.runq.count > 1 and if (s.config.schedule == .pct) s.pctStep() else !s.goesOn()) {
        s.reschedule();
        s.weakFence();
    }
    if (s.tasks[s.current].emulating == 0) _ = s.handlersRan();
}

/// The current task sees its signals in a call of `std.Io` (`syssignal.seen`).
/// What a handler waits for says nothing of how the task's own wait ended.
fn handlersRan(s: *Sim) bool {
    if (!syssignal.sees(s)) return false;
    const t = &s.tasks[s.current];
    const by_timeout = t.woke_by_timeout;
    const by_futex = t.woke_by_futex;
    // A cancel is for the operation the handler interrupts, which looks for
    // it next, and so is a rule for its transfer.
    const protection = t.cancel_protection;
    const short_op = t.net_short_op;
    t.cancel_protection = .blocked;
    t.net_short_op = null;
    defer {
        t.cancel_protection = protection;
        t.net_short_op = short_op;
    }
    const ran = syssignal.seen(s);
    t.woke_by_timeout = by_timeout;
    t.woke_by_futex = by_futex;
    return ran;
}

fn sleepUntil(s: *Sim, deadline_ns: u64, cancelable: bool) void {
    s.record(.sleep, deadline_ns -| s.now_ns, 0, 0, "");
    s.block(.sleep, deadline_ns, cancelable);
}

/// Consumes a pending cancel request if the task observes cancelation.
pub fn cancelPoint(s: *Sim) Io.Cancelable!void {
    const t = &s.tasks[s.current];
    if (t.signaled == .wakes) {
        t.signaled = .ended;
        return error.Canceled;
    }
    if (!t.cancel_requested) return;
    if (t.cancel_protection == .blocked) return;
    t.cancel_requested = false;
    s.record(.cancel, 1, 0, 0, "");
    return error.Canceled;
}

fn requestCancel(s: *Sim, id: TaskId) void {
    const t = &s.tasks[id];
    if (t.state == .free or t.state == .finished) return;
    t.cancel_requested = true;
    s.record(.cancel, 0, id, 0, "");
    if (t.state == .blocked and t.cancelable_block and t.cancel_protection == .unblocked) s.wake(id);
}

fn dumpTasks(s: *Sim) void {
    std.debug.print("tardis: tasks at virtual time {d} ns:\n", .{s.now_ns});
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .free) continue;
        std.debug.print("  task {d}: {s}", .{ i, @tagName(t.state) });
        if (t.state == .blocked) {
            std.debug.print(" on {s}", .{@tagName(t.block)});
            if (t.deadline_ns) |d| std.debug.print(" until {d} ns", .{d});
        }
        std.debug.print("\n", .{});
    }
}

// ===========================================================================
// Task spawning and completion

/// The first task's thread number (`tardis.threadId`); the next task
/// spawned gets the one after, and so on through the run. Above any
/// number Linux gives a thread (`pid_max` is at most 2^22), and below
/// system-call mode's thread numbers (`systhread.tid_base`).
pub const thread_id_base: u32 = 0x2000_0000;

/// The running task's thread number (`tardis.threadId`).
pub fn threadId(s: *const Sim) u32 {
    return s.tasks[s.current].thread_id;
}

fn allocTask(s: *Sim) ?TaskId {
    if (s.free_len == 0) return null;
    s.free_len -= 1;
    const id = s.free_ids[s.free_len];
    assert(s.tasks[id].state == .free);
    return id;
}

fn freeTask(s: *Sim, id: TaskId) void {
    assert(id != 0);
    const t = &s.tasks[id];
    s.secSync(.release, id, seam.endedKey(t.node));
    if (s.ordersNow()) |o| {
        // Which slot is free decides the next task's: what was done in
        // this one goes on in that.
        if (id != s.current) o.after(id, s.current);
        o.use(s.current, Orders.key(.slots, 0), true);
        if (id != s.current) o.done[id] = 0;
        o.calls[id] = 0;
    }
    t.state = .free;
    s.runq.remove(id);
    s.free_ids[s.free_len] = id;
    s.free_len += 1;
}

fn fitsBuffer(len: usize, alignment: std.mem.Alignment) bool {
    return len <= task_buffer_bytes and alignment.toByteUnits() <= task_buffer_align;
}

const Trampoline = fiber.Trampoline(&fiberMain);

fn spawn(s: *Sim, start: Start, context: []const u8, group: ?*Io.Group, result_len: usize) ?TaskId {
    const id = s.allocTask() orelse {
        s.limitHit(.tasks_max, s.tasks[s.current].node);
        return null;
    };
    s.weakFence();
    s.resetTask(id);
    const t = &s.tasks[id];
    t.node = s.tasks[s.current].node;
    t.proc = s.tasks[s.current].proc;
    t.prog = s.tasks[s.current].prog;
    t.prog_generation = s.tasks[s.current].prog_generation;
    t.daemon = s.tasks[s.current].daemon;
    t.harness = s.tasks[s.current].harness;
    const parent = &s.tasks[s.current];
    t.keys = parent.keys.child(parent.children);
    t.children = 0;
    parent.children += 1;
    t.thread_id = s.next_thread_id;
    s.next_thread_id +%= 1;
    t.last_ran = s.pct_clock;
    if (s.config.schedule == .pct) s.pctSpawned(t);
    // A thread has its maker's mask.
    syssignal.cloned(s, id);
    t.start = start;
    t.group = group;
    t.result_len = result_len;
    @memcpy(t.context_buf[0..context.len], context);
    t.ctx = fiber.initContext(t.stack, Trampoline.entry);
    s.task_copies.fresh(id);
    t.state = .runnable;
    s.begun_words[id >> 6] &= ~(@as(u64, 1) << @as(u6, @intCast(id & 63)));
    s.runq.insert(id);
    s.record(.spawn, id, @intFromBool(group != null), 0, "");
    s.secSync(.spawn, s.current, id);
    return id;
}

fn fiberMain() callconv(.c) noreturn {
    syscalls.fiberEntry();
    const s = tls_sim.?;
    s.switching = false;
    const id = s.current;
    const t = &s.tasks[id];
    if (s.weak) |w| w.begin(id);
    switch (t.start) {
        .future => |f| f(&t.context_buf, &t.result_buf),
        .group, .daemon => |f| f(&t.context_buf),
        .none => unreachable,
    }
    s.finishCurrent();
}

fn finishCurrent(s: *Sim) noreturn {
    s.enterOrders();
    if (syscalls.supported) sysproc.finishing(s);
    s.atomicFlush();
    const id = s.current;
    const t = &s.tasks[id];
    s.record(.finish, id, 0, 0, "");
    // The last task of a process of its own: the process exits, and what
    // it left open is closed, as Linux's exit closes it, here on this task,
    // which is the process's (it may wait, as a close may).
    if (t.proc != 0 and !t.reaper and !s.processHasOther(t.node, t.proc, id)) {
        s.endProcess();
    }
    s.runq.remove(id);
    syssignal.ended(s, id);
    // What ends with a process of its own is the node's.
    if (t.proc != 0) s.orderAll();
    if (t.group) |g| s.orderMemory(@intFromPtr(g), @sizeOf(Io.Group), true);
    if (t.group) |g| s.secSync(.release, id, @intFromPtr(g)) else if (t.start != .daemon) s.secSync(.release, id, seam.futureKey(id));
    if (t.group) |g| {
        t.group = null;
        assert(g.state > 0);
        g.state -= 1;
        if (g.state == 0) s.wakeGroupWaiters(g);
        // The slot is reused only by a later spawn, which runs on another
        // stack after we have switched away.
        s.freeTask(id);
    } else if (t.start == .daemon) {
        s.freeTask(id);
    } else {
        t.state = .finished;
        s.wakeAwaiter(id);
        // This may be an orphan, or the program an orphan had left.
        if (t.prog != no_prog) {
            const p = &s.procs[t.prog];
            if (p.used and p.task == id and !p.orphan) s.childEnded(t.prog);
            s.collectOrphans();
        }
    }
    s.reschedule();
    unreachable; // a finished task is never resumed
}

/// Task `id` has finished: who waits for it goes on, unless it is in a
/// signal's handler meanwhile.
fn wakeAwaiter(s: *Sim, id: TaskId) void {
    const a = s.tasks[id].awaiter orelse return;
    switch (s.tasks[a].block) {
        .await_task => |of| if (of == id) s.wake(a),
        .driver => s.wake(a),
        else => {},
    }
}

/// The program in `slot` has ended: its parent hears of it.
fn childEnded(s: *Sim, slot: u8) void {
    const p = &s.procs[slot];
    const code = s.tasks[p.task].result_buf[0];
    // One whose parent does not want to know waits for nobody.
    if (syscalls.supported and syssignal.reaps(p.node, p.parent)) p.orphan = true;
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .blocked and t.block == .child and t.node == p.node and t.proc == p.parent) s.wake(@intCast(i));
    }
    signal_mod.childEnded(s, p.node, p.parent, programProc(slot), p.term orelse .{ .exited = code });
}

// --- programs of system-call mode (`sysproc.zig`) ----------------------------

/// A child of the running task's process, which begins with `start` (its
/// context: the slot): what a program `std.process.spawn` starts has, all
/// of it its parent's. Null: no room.
pub fn forkProgram(s: *Sim, start: *const fn (context: *const anyopaque, result: *anyopaque) void) ?u8 {
    const slot = for (s.procs, 0..) |p, i| {
        if (!p.used) break i;
    } else return null;
    const node = s.currentNode();
    const p = &s.procs[slot];
    p.* = .{ .used = true, .started = s.nextStarted(), .generation = (p.generation +% 1) & 0x0FFF, .node = node, .stdio = @splat(pipe_mod.null_value), .parent = s.currentProc() };
    const context: u8 = @intCast(slot);
    if (s.currentProg()) |pp| {
        for (pp.stdio, &p.stdio, &p.holds) |v, *own, *holds| {
            const held = s.giveToChild(v) catch false;
            own.* = if (held) v else pipe_mod.closed_value;
            holds.* = held and !pipe_mod.Pipes.isPipeValue(v);
        }
        if (pp.cwd != vfs_mod.root_handle_value) if (s.vfs.handle(pp.cwd)) |h| {
            p.cwd = s.vfs.openHandle(h.inode, true, false) catch vfs_mod.root_handle_value;
        } else |_| {};
        s.setProgramArgs(p, .{ .argv = pp.argv[0..pp.argc], .env = pp.env[0..pp.envc] });
    }
    const id = s.spawn(.{ .future = start }, std.mem.asBytes(&context), null, 1) orelse {
        s.closeStreams(p);
        s.procCloseCwd(p);
        p.used = false;
        return null;
    };
    p.task = id;
    const t = &s.tasks[id];
    t.prog = context;
    t.prog_generation = p.generation;
    // Nobody has to wait for it: what is left of it at the end is no leak.
    t.daemon = true;
    const proc = programProc(slot);
    t.proc = proc;
    if (s.users.len != 0) s.users[userSlot(node, proc)] = s.users[userSlot(node, s.currentProc())];
    if (s.signals_used) s.signals[userSlot(node, proc)] = .{ .ignored = s.signals[userSlot(node, s.currentProc())].ignored };
    sysemu.processStarted();
    s.record(.spawn, id, 4, slot, "fork");
    return context;
}

fn nextStarted(s: *Sim) u64 {
    s.programs_started += 1;
    return s.programs_started;
}

pub const ProgramArgs = struct { argv: []const []const u8, env: []const [2][]const u8 };

/// `args` are not the program's own.
fn setProgramArgs(s: *Sim, p: *Proc, args: ProgramArgs) void {
    var at: usize = 0;
    for (args.argv, 0..) |a, i| {
        p.argv[i] = p.argv_bytes[at..][0..a.len];
        @memcpy(p.argv_bytes[at..][0..a.len], a);
        at += a.len;
    }
    p.argc = @intCast(args.argv.len);
    at = 0;
    p.envc = 0;
    // Without the memory for it, it has none.
    if (args.env.len != 0 and s.makeEnvs()) for (args.env) |kv| s.addVariable(p, &at, kv[0], kv[1]);
}

/// The program `execve` of `path` runs, once the security layer and the
/// test's rules have seen it.
pub fn programToRun(s: *Sim, path: []const u8, argv: []const []const u8) std.process.SpawnError!u8 {
    s.secCapability(.process_spawn, argv);
    if (s.rulesAtPath(std.process.SpawnError, .spawn, rootDir(), path)) |e| return e;
    const program = s.findProgram(path) orelse return error.FileNotFound;
    s.procs[s.tasks[s.current].prog].answer = try s.answerOf(program, argv);
    return program;
}

fn answerOf(s: *Sim, program: u8, argv: []const []const u8) std.process.SpawnError!?*anyopaque {
    const a = s.programs[program].answering orelse return null;
    return try a.pick(a.ctx, argv);
}

/// The running task, the first of its program and at the top of its own
/// stack, runs `program` from now on.
pub fn runProgram(s: *Sim, program: u8, args: *const ProgramArgs) noreturn {
    const t = &s.tasks[s.current];
    const slot = t.prog;
    const p = &s.procs[slot];
    // Its other threads are gone.
    if (s.dropTasksOf(p.node, programProc(slot))) s.memoryKept(p.node, programProc(slot));
    s.endForked();
    s.setProgramArgs(p, args.*);
    sysemu.execed(s, &p.stdio);
    syssignal.execed(s);
    t.emulating = 0;
    t.no_wait = false;
    t.rules_quiet = 0;
    t.fd_held = 0;
    t.fd_made = false;
    t.in_call = false;
    t.start = .{ .future = s.programs[program].start };
    s.record(.spawn, s.current, 4, slot, "exec");
    fiberMain();
}

/// The running task, the first of its program and on its own stack, ends
/// it.
pub fn exitProgram(s: *Sim, code: u8) noreturn {
    const t = &s.tasks[s.current];
    t.emulating = 0;
    t.no_wait = false;
    s.procExited(t.prog, code, null, null);
    t.result_buf[0] = code;
    s.finishCurrent();
}

/// The running task waits for the child it forked, task `id`.
pub fn waitForChild(s: *Sim, id: TaskId) void {
    s.block(.{ .forked = id }, null, false);
}

pub fn waitsForChild(s: *const Sim, parent: TaskId, id: TaskId) bool {
    const t = &s.tasks[parent];
    return t.state == .blocked and t.block == .forked and t.block.forked == id;
}

pub fn childLetsGo(s: *Sim, parent: TaskId) void {
    if (s.tasks[parent].state == .blocked and s.tasks[parent].block == .forked) {
        s.touchGlobal();
        s.wake(parent);
    }
}

/// `wait4`: until a child of the process ends.
pub fn waitForAnyChild(s: *Sim) Io.Cancelable!void {
    try s.cancelPoint();
    s.block(.child, null, true);
    try s.cancelPoint();
}

pub fn taskOfProgram(s: *const Sim, slot: u8) TaskId {
    return s.procs[slot].task;
}

pub fn procOfTask(s: *const Sim, id: TaskId) u8 {
    return s.tasks[id].proc;
}

pub fn nodeOfTask(s: *const Sim, id: TaskId) NodeId {
    return s.tasks[id].node;
}

pub fn pidOfTask(s: *const Sim, id: TaskId) i32 {
    return sysemu.pidOf(s.tasks[id].node, s.tasks[id].proc);
}

/// Whether any program runs that `std.process.spawn` or `fork` started.
pub fn hasPrograms(s: *const Sim) bool {
    for (&s.procs) |*p| if (p.used) return true;
    return false;
}

/// Whether the running task is the one its program began with.
pub fn isFirstOfProgram(s: *Sim) bool {
    const p = s.currentProg() orelse return false;
    return p.task == s.current;
}

/// `getppid`: null in a node's own process.
pub fn parentPid(s: *Sim) ?u64 {
    const proc = s.currentProc();
    if (proc == 0) return null;
    const slot = programOf(proc) orelse return 1;
    const p = &s.procs[slot];
    return if (p.orphan) 1 else @intCast(sysemu.pidOf(p.node, p.parent));
}

/// Whether the program in `slot` is one the running task's process waits
/// for.
pub fn isChildProgram(s: *const Sim, slot: u8) bool {
    const p = &s.procs[slot];
    return p.used and !p.orphan and p.node == s.currentNode() and p.parent == s.currentProc();
}

pub fn programHasEnded(s: *const Sim, slot: u8) bool {
    return s.tasks[s.procs[slot].task].state == .finished;
}

/// Whether the program in slot `a` was started before the one in `b`.
pub fn startedBefore(s: *const Sim, a: u8, b: u8) bool {
    return s.procs[a].started < s.procs[b].started;
}

pub fn programTerm(s: *const Sim, slot: u8) std.process.Child.Term {
    const p = &s.procs[slot];
    return p.term orelse .{ .exited = s.tasks[p.task].result_buf[0] };
}

pub fn reapProgram(s: *Sim, slot: u8) void {
    const task = s.procs[slot].task;
    const code = s.tasks[task].result_buf[0];
    s.secSync(.acquire, s.current, seam.futureKey(task));
    s.touchGlobal();
    s.procReap(slot);
    s.freeTask(task);
    s.record(.finish, task, 4, code, "process");
}

/// The program's working directory, as a handle; null for a process that
/// is none.
pub fn programDir(s: *const Sim) ?u32 {
    const slot = programOf(s.currentProc()) orelse return null;
    return s.procs[slot].cwd;
}

/// `chdir` of a program: null in any other process.
pub fn changeDir(s: *Sim, path: []const u8) ?u64 {
    if (programOf(s.currentProc()) == null) return null;
    s.yieldPoint();
    const p = &s.procs[programOf(s.currentProc()).?];
    const E = std.os.linux.E;
    const to = s.vfs.lookup(s.dirInode(.{ .handle = toHandle(p.cwd) }) catch vfs_mod.root_inode, path) catch |err| {
        return @bitCast(-@as(i64, @backingInt(sysemu.errnoOf(switch (err) {
            error.InvalidHandle => error.FileNotFound,
            else => err,
        }))));
    };
    return s.changeDirTo(to) orelse @bitCast(-@as(i64, @backingInt(E.NOTDIR)));
}

/// Null: `to` is no directory.
pub fn changeDirTo(s: *Sim, to: vfs_mod.InodeId) ?u64 {
    const p = &s.procs[programOf(s.currentProc()).?];
    if (s.vfs.inodes[to].kind != .dir) return null;
    const next = if (to == vfs_mod.root_inode) vfs_mod.root_handle_value else s.vfs.openHandle(to, true, false) catch
        return @bitCast(-@as(i64, @backingInt(std.os.linux.E.NFILE)));
    s.procCloseCwd(p);
    p.cwd = next;
    return 0;
}

/// Where task `id`, which does not run, has its stack pointer.
pub fn stackPointerOf(s: *const Sim, id: TaskId) u64 {
    return if (@hasField(fiber.Context, "rsp")) s.tasks[id].ctx.rsp else unreachable;
}

/// The end of the task's own stack, aligned as a call wants it.
pub fn stackTopOf(s: *const Sim, id: TaskId) u64 {
    const stack = s.tasks[id].stack;
    return std.mem.alignBackward(u64, @intFromPtr(stack.ptr) + stack.len - 64, 16);
}

/// The end of the task's stack that `sp` is on; null for a stack that is
/// not the simulator's.
pub fn stackAround(s: *const Sim, sp: u64) ?u64 {
    for (s.tasks) |*t| {
        const at = @intFromPtr(t.stack.ptr);
        if (sp >= at and sp - at < t.stack.len) return at + t.stack.len;
    }
    return null;
}

fn wakeGroupWaiters(s: *Sim, g: *Io.Group) void {
    for (s.tasks, 0..) |*t, i| {
        if (t.state != .blocked) continue;
        switch (t.block) {
            .group => |bg| if (bg == g) s.wake(@intCast(i)),
            else => {},
        }
    }
}

// ===========================================================================
// Driver (used by `tardis.check`)

pub const Body = *const fn (ctx: *anyopaque) anyerror!void;

const ControlContext = struct {
    body: Body,
    ctx: *anyopaque,
};

fn controlStart(context: *const anyopaque, result: *anyopaque) void {
    const c: *const ControlContext = @ptrCast(@alignCast(context));
    const r: *anyerror!void = @ptrCast(@alignCast(result));
    r.* = c.body(c.ctx);
}

pub const DriveResult = struct {
    outcome: anyerror!void,
    control: TaskId,
};

/// Runs `body` on a control fiber until it finishes or the run deadlocks.
/// Must be called from the root task.
/// Key path of the driver task (task 0) under `check`.
const driver_key_path: u64 = 0xD71E_5EED_0000_0001;

pub fn drive(s: *Sim, body: Body, ctx: *anyopaque) DriveResult {
    assert(s.current == 0);
    const cc: ControlContext = .{ .body = body, .ctx = ctx };
    const id = s.spawn(.{ .future = controlStart }, std.mem.asBytes(&cc), null, @sizeOf(anyerror!void)) orelse
        @panic("tardis: no task slot for the control fiber");
    const t = &s.tasks[id];
    // The body draws the decisions the root task would under `tardis.sim`,
    // so replay tokens work under either entry point. The driver (task 0)
    // gets its own path so its draws never share a key with the body's.
    t.keys = .root;
    s.tasks[0].keys = .{ .path = driver_key_path, .counters = @splat(0) };
    s.control = id;
    defer s.control = 0;
    while (t.state != .finished) {
        if (s.deadlocked) {
            if (s.child_abort) |abort| abort(s, error.Deadlock);
            if (s.config.report) s.dumpTasks();
            return .{ .outcome = error.Deadlock, .control = id };
        }
        if (s.stalled) |*w| {
            if (s.child_abort) |abort| abort(s, error.Livelock);
            if (s.config.report and w.promise) {
                std.debug.print("tardis: livelock: the promise \"{s}\" of key {d} was not fulfilled: {d} ms of virtual time and {d} scheduling points since it was made (bounds: {d} ms, {d} points; 0 is unchecked)\n", .{
                    w.name,
                    w.key,
                    (s.now_ns - w.last_ns) / std.time.ns_per_ms,
                    s.sched_points - w.last_step,
                    w.within_ns / std.time.ns_per_ms,
                    w.within_steps,
                });
                s.dumpTasks();
            } else if (s.config.report) {
                std.debug.print("tardis: livelock: no progress on \"{s}\" for {d} ms of virtual time and {d} scheduling points (bounds: {d} ms, {d} points; 0 is unchecked)\n", .{
                    w.name,
                    (s.now_ns - w.last_ns) / std.time.ns_per_ms,
                    s.sched_points - w.last_step,
                    w.within_ns / std.time.ns_per_ms,
                    w.within_steps,
                });
                s.dumpTasks();
            }
            return .{ .outcome = error.Livelock, .control = id };
        }
        t.awaiter = 0;
        s.block(.driver, null, false);
    }
    const r: *const (anyerror!void) = @ptrCast(@alignCast(&t.result_buf));
    return .{ .outcome = r.*, .control = id };
}

// ===========================================================================
// Services used by `Env`

/// Must be called from the test body (the root task under `sim`, the
/// control task under `check`), which survives the crash; every other task
/// is dropped.
pub fn crashAndReboot(s: *Sim, mode: CrashMode) void {
    if (s.current != 0 and s.current != s.control) {
        @panic("tardis: crashAndReboot must be called from the test body, not from a spawned task");
    }
    s.disarmChaos(); // the nemesis goes too
    sysemu.beforeCrash(s, null, mode);
    for (s.nodes, 0..) |*n, i| s.crashVfs(&n.vfs, @intCast(i), mode);
    s.dropTasks(null, null);
    s.net.reboot();
    s.resetProcs(false);
    sysemu.dropNode(null);
    sysnet.dropNode(null);
    sysfd.dropNode(null);
    systhread.dropNode(null);
    s.forgetPrograms(null);
    for (0..s.nodes.len) |n| s.sawEnd(s.current, @intCast(n));
    for (s.nodes) |*n| n.heap.checkQuarantine();
    for (s.nodes) |*n| n.heap.reset();
    s.plan.clearTargeted();
    s.rules.reboot(null);
    // The other programs go down with the machine, not with the program
    // under test.
    if (mode != .process_crash) s.holds.reboot(null);
    s.boot_count += 1;
    s.crash_count += 1;
}

/// Whether a power loss may lose name changes in this run.
fn losesMetadata(s: *const Sim) bool {
    return s.config.faults.metadata_loss and s.plan.isEnabled(.metadata_loss);
}

/// The key that says what the next crash of `node` keeps, when the running
/// task makes it.
fn crashKeepKey(s: *Sim, node: NodeId) ?u64 {
    return s.decider.steerKey(.crash, @as(u64, s.nodes[node].crash_count) << 8 | node);
}

fn crashVfs(s: *Sim, v: *vfs_mod.Vfs, node: NodeId, mode: CrashMode) void {
    const f = s.config.faults;
    // A directed run may say what the crash keeps (`Decider.steer`): never
    // drawn, so nothing of any other run depends on it.
    const key = s.crashKeepKey(node);
    const keep: vfs_mod.Keep = if (mode == .power_loss) @fromBackingInt(@as(u8, @intCast(s.decider.steer(.crash, key, vfs_mod.keep_count)))) else .drawn;
    const risk: vfs_mod.Vfs.Risk = if (s.op_log != null) v.atRisk(s.losesMetadata()) else .{};
    const report = v.crashKeeping(
        mode,
        &s.decider,
        f.torn_writes and s.plan.isEnabled(.torn_write),
        s.losesMetadata(),
        keep,
    );
    if (s.op_log) |l| {
        l.crashed(node, key, risk, report, mode);
    }
    s.nodes[node].crash_count += 1;
    if (node == 0) {
        s.record(.crash, @backingInt(mode), report.journal_ops_kept, report.inodes_torn, @tagName(mode));
    } else {
        s.record(.node_crash, node, report.journal_ops_kept, report.inodes_torn, @tagName(mode));
    }
}

/// Drops every task (on `node`, or on every node when null) except the root
/// and the caller, without running them further.
/// Drops the tasks of `node` (every node when null), except the driver, the
/// running task and `spare`.
fn dropTasks(s: *Sim, node: ?NodeId, spare: ?TaskId) void {
    // Dropped group members no longer count as pending, so a surviving
    // `group.await` returns instead of hanging. Writing to a group that lived
    // on a dropped stack is harmless: stacks stay mapped for the Sim's lifetime.
    for (s.tasks, 0..) |*t, i| {
        if (i == 0 or i == s.current or (spare != null and i == spare.?)) continue;
        if (t.state == .free or t.state == .finished) continue;
        if (node) |n| if (t.node != n or t.chaos) continue;
        const g = t.group orelse continue;
        t.group = null;
        g.state -|= 1;
        if (g.state == 0) {
            g.token.store(null, .release);
            s.wakeGroupWaiters(g);
        }
    }
    // Under `check`, the root is the driver; it stays blocked on the control fiber.
    for (s.tasks, 0..) |*t, i| {
        if (i == 0 or i == s.current or (spare != null and i == spare.?)) continue;
        if (t.state == .free) continue;
        if (node) |n| if (t.node != n or t.chaos) continue;
        // The timers of the body's process, which lives on.
        if (t.runner and !t.worker and s.control != 0 and t.node == s.tasks[s.control].node and t.proc == s.tasks[s.control].proc) continue;
        s.forgetAwaiter(@intCast(i));
        s.noteDropped(t);
        syssignal.ended(s, @intCast(i));
        sysuring.taskEnded(@intCast(i));
        t.state = .free;
        s.runq.remove(@intCast(i));
    }
    s.rebuildFreeList();
    s.collectOrphans();
}

/// Task `id` is dropped: what it waited for (a child, say) must not wake
/// the slot's next task instead.
fn forgetAwaiter(s: *Sim, id: TaskId) void {
    for (s.tasks) |*t| if (t.awaiter == id) {
        t.awaiter = null;
    };
}

/// Crashes and immediately reboots one node: its tasks are dropped (except
/// the caller, if it is the test body), its filesystem keeps only what
/// `mode` lets survive, and its sockets disappear; peers on other nodes see
/// a reset or, for black-holed connections, a timeout.
pub fn crashNode(s: *Sim, node: NodeId, mode: CrashMode) void {
    assert(node < s.nodes.len);
    const body = s.current == 0 or s.current == s.control;
    if (!body and s.tasks[s.current].node == node) {
        @panic("tardis: crashNode called from a task on the node being crashed");
    }
    s.crashNodeSparing(node, mode, null);
}

/// The programs of `node` (null: of all) are gone: one that starts again
/// has said nothing of signals, and is who the node runs programs as. The
/// body's own process goes on.
fn forgetPrograms(s: *Sim, node: ?NodeId) void {
    const body = &s.tasks[s.control];
    for (0..s.nodes.len) |n| {
        if (node != null and node.? != n) continue;
        for (0..procs_per_node) |p| {
            if (body.node == n and body.proc == p) continue;
            const slot = userSlot(@intCast(n), @intCast(p));
            if (s.signals_used) s.signals[slot] = .{};
            if (s.users_set) s.users[slot] = .{};
        }
    }
    syssignal.dropNode(node, body.node, body.proc);
}

/// `crashNode`, sparing `spare` as well as the running task.
pub fn crashNodeSparing(s: *Sim, node: NodeId, mode: CrashMode, spare: ?TaskId) void {
    s.rules.reboot(node);
    if (mode != .process_crash) s.holds.reboot(node);
    sysemu.beforeCrash(s, node, mode);
    s.crashVfs(&s.nodes[node].vfs, node, mode);
    s.dropTasks(node, spare);
    // The crash closed the node's files and with them their locks: a task
    // that waits for one (the body, spared) looks again.
    s.wakeBlocked(.lock);
    for (&s.procs) |*p| {
        if (p.used and p.node == node) p.used = false;
    }
    s.pipes.closeNode(node);
    sysemu.dropNode(node);
    sysnet.dropNode(node);
    sysfd.dropNode(node);
    systhread.dropNode(node);
    if (syscalls.supported) sysproc.dropNode(s, node);
    s.forgetPrograms(node);
    // A task spared in the middle of a `connect`: the socket it made is
    // gone, and there is nothing to count once for it.
    for (s.tasks) |*t| if (t.node == node) {
        t.fd_made = false;
    };
    s.nodes[node].heap.checkQuarantine();
    // The body lives on through a crash of its own node (`crashAt`, or
    // `crashNode` of it): its blocks share the heap with the dropped
    // tasks', so nothing is wiped, or a block the body holds would be
    // handed out again; the heap is not leak-checked for the rest of the run.
    if (s.tasks[s.control].node == node) {
        s.nodes[node].heap.crash_kept = true;
    } else {
        s.nodes[node].heap.reset();
    }
    const freed = s.net.crashNode(node, s.now_ns, &s.decider, s.config.net);
    s.record(.net_fault, node, freed, 0, "node crash");
    s.netWakeAll();
    s.sawEnd(s.current, node);
}

/// Cuts (`up == false`) or heals the directed link `from -> to`.
pub fn setLink(s: *Sim, from: NodeId, to: NodeId, up: bool) void {
    assert(from < s.nodes.len and to < s.nodes.len);
    s.net.setLink(from, to, up, s.now_ns, &s.decider, s.config.net);
    s.record(.link, from, to, @intFromBool(up), if (up) "heal" else "cut");
    s.netWakeAll();
}

/// `Env.cutIp6` and `healIp6`.
pub fn setLink6(s: *Sim, from: NodeId, to: NodeId, up: bool) void {
    assert(from < s.nodes.len and to < s.nodes.len);
    s.net.setLink6(from, to, up, s.now_ns, &s.decider, s.config.net);
    s.record(.link, from, to, @intFromBool(up), if (up) "IPv6 heal" else "IPv6 cut");
    s.netWakeAll();
}

/// Steps node `node`'s real-time clock by `delta_ns` (an NTP step).
pub fn stepClock(s: *Sim, node: NodeId, delta_ns: i64) void {
    s.nodes[node].real_offset_ns += delta_ns;
    s.record(.clock_step, node, @bitCast(delta_ns), 0, "");
}

/// `Env.slowDisk`.
pub fn slowDisk(s: *Sim, node: NodeId, extra_ns: u64) void {
    s.nodes[node].disk_extra_ns = extra_ns;
    s.touchGlobal();
    s.record(.note, node, extra_ns, 0, "disk latency added");
}

/// `Env.slowNode`.
pub fn slowNode(s: *Sim, node: NodeId, extra_ns: u64) void {
    s.nodes[node].op_extra_ns = extra_ns;
    s.touchGlobal();
    s.record(.note, node, extra_ns, 0, "node slowed");
}

/// `Env.shapeLink`.
pub fn shapeLink(s: *Sim, from: ?NodeId, to: ?NodeId, shape: net_mod.LinkShape) void {
    s.net.shape(.{ .from = from, .to = to, .shape = shape });
    s.touchGlobal();
    s.record(.note, linkWord(from, to), shape.latency_max_ns orelse 0, shape.bytes_per_s orelse 0, "link shaped");
}

/// `Env.slowLink`.
pub fn slowLink(s: *Sim, from: ?NodeId, to: ?NodeId, extra_ns: u64) void {
    s.net.slow(from, to, extra_ns);
    s.touchGlobal();
    s.record(.note, linkWord(from, to), extra_ns, 0, "link latency added");
}

/// Two nodes in one word of an event; 255: every node.
fn linkWord(from: ?NodeId, to: ?NodeId) u64 {
    return @as(u64, from orelse 255) << 8 | (to orelse 255);
}

/// `Env.fillDisk`.
pub fn fillDisk(s: *Sim, node: NodeId, full: bool) void {
    s.nodes[node].vfs.full = full;
    s.touchGlobal();
    s.record(.note, node, @intFromBool(full), 0, if (full) "disk full" else "disk has room");
}

/// Starts `start(context)` as a daemon task on `node`. Daemons are not
/// awaited; they end when they return, when their node crashes, or when the
/// run ends.
pub fn spawnDaemon(s: *Sim, node: NodeId, start: *const fn (context: *const anyopaque) void, context: []const u8, context_alignment: std.mem.Alignment) error{ ConcurrencyUnavailable, NoSuchNode }!TaskId {
    if (node >= s.nodes.len) return error.NoSuchNode;
    if (!fitsBuffer(context.len, context_alignment)) return error.ConcurrencyUnavailable;
    const id = s.spawn(.{ .daemon = start }, context, null, 0) orelse return error.ConcurrencyUnavailable;
    s.tasks[id].node = node;
    s.secSync(.acquire, id, seam.downKey(node));
    // On another node it is that node's own process's, not one of the
    // same number there.
    if (node != s.tasks[s.current].node) {
        s.tasks[id].proc = 0;
        s.tasks[id].prog = no_prog;
        syssignal.unmasked(id);
    }
    s.tasks[id].daemon = true;
    // Work of the node, even when the nemesis restarts it.
    s.tasks[id].harness = false;
    s.daemons_spawned += 1;
    s.record(.node_spawn, node, id, 0, "");
    // One that is stopped starts nothing until it goes on.
    if (s.isStopped(&s.tasks[id])) s.runq.remove(id);
    return id;
}

/// Called by a daemon wrapper when the daemon returned an error.
pub fn daemonFailed(s: *Sim, err: anyerror) void {
    s.record(.note, s.tasks[s.current].node, @intFromError(err), 0, @errorName(err));
    if (s.daemon_error == null) s.daemon_error = err;
}

/// The security layer found a violation: the run fails with
/// `error.SecurityViolation` (the layer keeps the details).
/// `what` goes into the trace: the kind of finding where the caller knows
/// it, otherwise where it was seen.
pub fn securityFailed(s: *Sim, cwe: u16, what: []const u8) void {
    // In the trace: a = node, b = CWE (docs/trace.md).
    var label: [trace_mod.label_bytes_max]u8 = undefined;
    const text = std.fmt.bufPrint(&label, "security: {s}", .{what[0..@min(what.len, label.len - 10)]}) catch unreachable;
    s.record(.note, s.tasks[s.current].node, cwe, 0, text);
    if (s.daemon_error == null) s.daemon_error = error.SecurityViolation;
}

/// The test's own records (a `lin.History`), which every task adds to: one
/// runs at a time and never stops in here, so the race detector is told to
/// look away until `end`.
pub fn ownWork() OwnWork {
    const s = activeOrNull();
    if (s) |x| {
        if (x.ordersNow()) |o| o.use(x.current, Orders.key(.records, 0), true);
        x.own_work += 1;
    }
    return .{ .s = s };
}

pub const OwnWork = struct {
    s: ?*Sim,

    pub fn end(o: OwnWork) void {
        if (o.s) |x| x.own_work -= 1;
    }
};

/// A place in the code under test that a security failure is about.
pub const Place = struct { what: []const u8 = "", address: usize = 0 };

/// Where the first security failure of the run was made (`securityFailed`
/// came just before), for the report.
pub fn securityAt(s: *Sim, places: [2]Place) void {
    if (s.security_places[0].address == 0) s.security_places = places;
}

/// The run's trace as a Chrome trace, with the security layer's findings
/// of the run when it writes them (`trace_findings`).
pub fn writeChromeTrace(s: *Sim, w: *std.Io.Writer) !void {
    const a = s.sec orelse return s.trace.writeChromeTrace(w, null);
    const f = a.provider.trace_findings orelse return s.trace.writeChromeTrace(w, null);
    return s.trace.writeChromeTrace(w, .{ .ctx = a.ctx, .write = f });
}

/// The constants the run compared against, from the security layer
/// (comparison feedback for guided exploration).
pub fn secTokens(s: *Sim) []const u64 {
    const a = s.sec orelse return &.{};
    const f = a.provider.tokens orelse return &.{};
    return f(a.ctx);
}

/// The body returned: the run's freed blocks are checked for writes after
/// their free, and the security layer checks the run as a whole.
pub fn endRunChecks(s: *Sim) void {
    for (s.nodes) |*n| n.heap.checkQuarantine();
    const a = s.sec orelse return;
    const cwe = a.provider.end_run(a.ctx);
    if (cwe != 0) s.securityFailed(cwe, "found at the end of the run");
}

/// The security layer's key for this run's first finding (seam 4): 0
/// without a layer, without findings, or if the layer gives no keys.
pub fn secFindingKey(s: *Sim) u64 {
    const a = s.sec orelse return 0;
    const f = a.provider.finding_key orelse return 0;
    return f(a.ctx);
}

/// Fork server: the layer's per-run tallies, packed in the child (0 bytes
/// without a layer or without the hook).
pub fn secForkExport(s: *Sim, out: []u8) usize {
    const a = s.sec orelse return 0;
    const f = a.provider.fork_export orelse return 0;
    return @min(f(a.ctx, out), out.len);
}

/// ... and unpacked in the parent.
pub fn secForkImport(s: *Sim, bytes: []const u8) void {
    const a = s.sec orelse return;
    const f = a.provider.fork_import orelse return;
    f(a.ctx, bytes);
}

/// Seam 4: the campaign is over (`check` returning).
pub fn secCampaignEnd(s: *Sim, end: *const seam.CampaignEnd) void {
    const a = s.sec orelse return;
    const f = a.provider.campaign_end orelse return;
    f(a.ctx, end);
}

/// A freed block was found changed since its free: the run fails with
/// `error.WriteAfterFree`.
fn freedWrittenThunk(ctx: *anyopaque, node: u8, len: usize, offset: usize, byte: u8) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    // In the trace: a = node, b = the block's length, c = the offset.
    s.record(.note, node, len, offset, "write after free");
    if (s.daemon_error != null) return;
    s.daemon_error = error.WriteAfterFree;
    if (s.config.report) std.debug.print("tardis: a heap block of {d} bytes on node {d} was written after it was freed: its byte {d} is 0x{x:0>2} where the free left 0x{x:0>2} (Options.poison_freed)\n", .{ len, node, offset, byte, alloc_mod.freed_fill });
}

fn secViolationThunk(ctx: *anyopaque, cwe: u16) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    s.securityFailed(cwe, "reported by the layer");
}

fn secEgress(s: *Sim, sink: seam.Sink, bytes: []const u8) void {
    s.orderMemory(@intFromPtr(bytes.ptr), bytes.len, false);
    const a = s.sec orelse return;
    if (bytes.len == 0) return;
    const cwe = a.provider.egress(a.ctx, sink, bytes);
    if (cwe != 0) s.securityFailed(cwe, "in bytes leaving the node");
}

/// The first `n` bytes of `data` were just filled from `sink`.
fn secIngress(s: *Sim, sink: seam.Sink, data: []const []u8, n: usize) void {
    if (s.ordersNow() != null) for (data) |d| s.orderMemory(@intFromPtr(d.ptr), d.len, true);
    const a = s.sec orelse return;
    var left = n;
    for (data) |d| {
        if (left == 0) break;
        const k = @min(d.len, left);
        a.provider.ingress(a.ctx, sink, d[0..k]);
        left -= k;
    }
}

/// Tells the security layer what orders tasks (`seam.TaskSync`).
fn secSync(s: *Sim, op: seam.TaskSync, a: usize, b: usize) void {
    if (s.ordersNow()) |o| switch (op) {
        .spawn => {
            o.use(a, Orders.key(.slots, 0), true);
            o.begin(a, b);
        },
        .wake => o.after(a, b),
        .release => o.use(a, Orders.key(.sync, b), true),
        .acquire => o.use(a, Orders.key(.sync, b), false),
    };
    const at = s.sec orelse return;
    const f = at.provider.task_sync orelse return;
    f(at.ctx, op, a, b);
}

fn slotOfTask(s: *const Sim, t: *const Task) TaskId {
    return @intCast((@intFromPtr(t) - @intFromPtr(s.tasks.ptr)) / @sizeOf(Task));
}

/// Task `id` has made an end of tasks of `node`, or sees that they are
/// gone: what they did comes before what it does next.
fn sawEnd(s: *Sim, id: TaskId, node: NodeId) void {
    s.secSync(.acquire, id, seam.endedKey(node));
    s.secSync(.acquire, id, seam.downKey(node));
}

/// An atomic operation of `atomic.zig` at `addr`, for the security layer:
/// at a store, before other tasks can see it.
pub fn atomicOrders(s: *Sim, addr: usize, order: std.builtin.AtomicOrder, loads: bool, stores: bool) void {
    s.orderMemory(addr, 1, stores);
    if (s.sec == null) return;
    if (loads) switch (order) {
        .acquire, .acq_rel, .seq_cst => s.secSync(.acquire, s.current, addr),
        else => {},
    };
    if (stores) switch (order) {
        .release, .acq_rel, .seq_cst => s.secSync(.release, s.current, addr),
        else => {},
    };
}

/// The task calls what the test gave the simulator to call (the nemesis's
/// `restart`), which uses what the body has set up: it comes after the body
/// so far, and the body after it.
pub fn withBody(s: *Sim) WithBody {
    if (s.control != 0 and s.control != s.current) s.secSync(.wake, s.control, s.current);
    return .{ .s = s };
}

pub const WithBody = struct {
    s: *Sim,

    pub fn end(w: WithBody) void {
        const s = w.s;
        if (s.control != 0 and s.control != s.current) s.secSync(.wake, s.current, s.control);
    }
};

/// A path about to be used: the security layer's sink check (untrusted
/// bytes in a path, plan2.md §5.2). A violation fails the run at its end.
fn secPath(s: *Sim, op: seam.VfsOp, path: []const u8) void {
    const a = s.sec orelse return;
    const cwe = a.provider.path(a.ctx, s.currentNode(), op, path);
    if (cwe != 0) s.securityFailed(cwe, "in a path");
}

/// A capability about to be used (plan2.md §5.2). A violation fails the
/// run at its end; the call itself goes on unchanged.
fn secCapability(s: *Sim, cap: seam.Capability, argv: []const []const u8) void {
    const a = s.sec orelse return;
    const cwe = a.provider.capability(a.ctx, s.currentNode(), cap, argv);
    if (cwe != 0) s.securityFailed(cwe, "a capability the sandbox lacks");
}

/// Where a parent swap moves the original directory.
const toctou_aside = ".tardis-toctou-aside";

/// A filesystem operation the layer may answer with a swap: the attacker's
/// move, between the check and this use. A swap whose target is missing
/// leaves the entry as it was.
fn secVfs(s: *Sim, op: seam.VfsOp, parent: vfs_mod.InodeId, path: []const u8) void {
    const a = s.sec orelse return;
    const swap = a.provider.vfs_op(a.ctx, s.currentNode(), op, parent, path) orelse return;
    s.syncClock();
    // The attacker is refused nothing.
    const who = s.vfs.who;
    defer s.vfs.who = who;
    s.vfs.who = null;
    switch (swap.kind) {
        .symlink => {
            s.vfs.deleteFile(parent, path) catch return;
            s.vfs.symLink(parent, swap.target, path) catch return;
            s.record(.fs_link, parent, 3, 0, "toctou swap");
        },
        .hard_link => {
            const ino = s.vfs.lookup(parent, swap.target) catch return;
            if (s.vfs.inodes[ino].kind != .file) return;
            // A link that would be refused (another device, a device
            // with no hard links) is found before the entry is deleted:
            // a swap that cannot be made leaves the entry as it was.
            if (!s.vfs.linkable(ino, parent)) return;
            s.vfs.deleteFile(parent, path) catch return;
            s.vfs.hardLink(ino, parent, path) catch return;
            s.record(.fs_link, parent, 4, 0, "toctou hard link");
        },
        .parent_symlink => {
            const end = for (path, 0..) |c, i| {
                if (c == '/' or (c == '\\' and s.vfs.persona.backslashSeparator())) break i;
            } else return;
            const first = path[0..end];
            if (first.len == 0 or std.mem.eql(u8, first, ".") or std.mem.eql(u8, first, "..")) return;
            s.vfs.rename(parent, first, parent, toctou_aside) catch return;
            s.vfs.symLink(parent, swap.target, first) catch return;
            s.record(.fs_link, parent, 5, 0, "toctou parent swap");
        },
        .directory => {
            s.vfs.deleteFile(parent, path) catch return;
            _ = s.vfs.makeDir(parent, path) catch return;
            s.record(.fs_link, parent, 6, 0, "toctou directory");
        },
    }
}

/// A preemption point the security layer adds where core has none (a
/// second read of shared memory, plan2.md §4.1): with probability `ppm`,
/// as a keyed scheduling decision, another task runs first.
pub fn preemptionPoint(s: *Sim, ppm: Ppm) void {
    if (s.runq.count <= 1) return;
    if (s.config.schedule == .pct) {
        if (s.pctStep()) s.reschedule();
        return;
    }
    if (!s.decider.preempt(ppm)) return;
    s.reschedule();
}

fn fileSink(s: *Sim, ino: vfs_mod.InodeId) seam.Sink {
    const node = s.currentNode();
    return .{ .kind = .file, .node = node, .peer_node = node, .id = ino };
}

fn socketSink(s: *Sim, kind: seam.Sink.Kind, slot: u16, peer_node: NodeId) seam.Sink {
    return .{ .kind = kind, .node = s.net.sockets[slot].node, .peer_node = peer_node, .id = slot };
}

pub fn active() *Sim {
    return tls_sim.?;
}

/// The simulator running on this thread, if any.
pub fn activeOrNull() ?*Sim {
    return tls_sim;
}

pub fn currentNode(s: *const Sim) NodeId {
    return s.tasks[s.current].node;
}

/// The process of its node the running task belongs to (`Task.proc`).
pub fn currentProc(s: *const Sim) u8 {
    return s.tasks[s.current].proc;
}

fn userSlot(node: NodeId, proc: u8) usize {
    return @as(usize, node) * procs_per_node + proc;
}

/// Whether owners and permission bits mean something in this run: they
/// are asked for, and the filesystem has them (NTFS has lists instead,
/// which are not modelled).
pub fn modelsPermissions(s: *const Sim) bool {
    return s.config.permissions and !s.persona.win32Names();
}

/// The files of `task`'s node are from now on used by its process's user.
fn enterUser(s: *Sim, task: TaskId) void {
    if (s.users.len == 0 or !s.modelsPermissions()) return;
    const t = &s.tasks[task];
    s.vfs.who = &s.users[userSlot(t.node, t.proc)];
}

/// `Env.setUser`: the calling task's process runs as `user` from now on.
pub fn setUser(s: *Sim, user: vfs_mod.User) void {
    if (s.users.len == 0) @panic("tardis: Env.setUser needs Options.permissions");
    s.users[userSlot(s.currentNode(), s.currentProc())] = user;
    s.users_set = true;
    // Later operations of the process's other tasks depend on it.
    s.touchGlobal();
    s.record(.note, user.uid, user.gid, user.umask, "user set");
}

/// Whether processes have users (`Options.permissions`).
pub fn modelsUsers(s: *const Sim) bool {
    return s.users.len != 0;
}

/// The user the calling task's process runs as.
pub fn currentUser(s: *const Sim) vfs_mod.User {
    if (s.users.len == 0) return .{};
    return s.users[userSlot(s.currentNode(), s.currentProc())];
}

/// `Env.setFileAttrs`: whose the file at `path` is and its bits, changed
/// outside the `Io` as if they had always been so: durable at once.
pub fn setFileAttrs(s: *Sim, path: []const u8, attrs: vfs_mod.Attrs) vfs_mod.Error!void {
    if (!s.config.permissions) @panic("tardis: Env.setFileAttrs needs Options.permissions");
    s.syncClock();
    const ino = try s.lookupUnchecked(path);
    s.vfs.setAttrs(ino, attrs);
    s.vfs.commitNames();
    s.record(.chmod, ino, attrs.mode, @as(u64, attrs.uid) << 32 | attrs.gid, path);
}

/// `Env.fileAttrs`.
pub fn fileAttrs(s: *Sim, path: []const u8) vfs_mod.Error!vfs_mod.Attrs {
    if (!s.config.permissions) @panic("tardis: Env.fileAttrs needs Options.permissions");
    return s.vfs.inodes[try s.lookupUnchecked(path)].attrs;
}

/// What the test names, whoever its program runs as.
fn lookupUnchecked(s: *Sim, path: []const u8) vfs_mod.Error!vfs_mod.InodeId {
    const who = s.vfs.who;
    defer s.vfs.who = who;
    s.vfs.who = null;
    return s.vfs.lookup(vfs_mod.root_inode, path);
}

/// The permission bits `std.Io` was given for a file or directory to make.
/// On a Windows host its type has the read-only attribute and no more.
fn modeFor(permissions: File.Permissions, default: u12) u12 {
    if (comptime @hasDecl(File.Permissions, "toMode")) return @truncate(permissions.toMode());
    // `readOnly` and `setReadOnly` do not compile for Windows in Zig 0.17.
    if (comptime @hasDecl(File.Permissions, "toAttributes")) if (permissions.toAttributes().READONLY) return default & ~@as(u12, 0o222);
    return default;
}

/// What a stat says of the bits: with the file's type, as `std.Io` gives
/// it on Linux; on a Windows host, whether anyone may write it.
fn permissionsOf(s: *Sim, ino: vfs_mod.InodeId) File.Permissions {
    const i = &s.vfs.inodes[ino];
    if (!s.modelsPermissions()) return if (i.kind == .dir) .default_dir else .default_file;
    if (comptime @hasDecl(File.Permissions, "fromMode")) return .fromMode(@intCast(typeBits(i.kind) | @as(u32, i.attrs.mode)));
    if (comptime @hasDecl(File.Permissions, "toAttributes")) {
        const attributes: std.os.windows.FILE.ATTRIBUTE = .{ .READONLY = i.attrs.mode & 0o222 == 0 };
        return @fromBackingInt(@as(u32, @bitCast(attributes)));
    }
    return .default_file;
}

/// The type of a file as `st_mode` has it.
pub fn typeBits(kind: vfs_mod.Kind) u32 {
    return switch (kind) {
        .dir => 0o040000,
        .symlink => 0o120000,
        .file, .free => 0o100000,
    };
}

pub const Services = struct {
    ctx: *anyopaque,
    /// `number`: the process that was killed; null if the node crashed.
    f: *const fn (ctx: *anyopaque, node: NodeId, number: ?u8) anyerror!void,
};

/// Processes `spawnProcess` may start on a node in one run, and the node's
/// own (0).
pub const procs_started_max = 16;
/// The process numbers of a node: those, and one for each program
/// `std.process.spawn` may have running (`procs`), used again by a later one.
pub const procs_per_node = procs_started_max + procs_max;

/// The number of the program in `slot`.
pub fn programProc(slot: usize) u8 {
    return @intCast(procs_started_max + slot);
}

/// The program process `proc` is, if it is one.
pub fn programOf(proc: u8) ?u8 {
    return if (proc >= procs_started_max) proc - procs_started_max else null;
}

/// Starts `start(context)` as the first task of a new process on `node`
/// (system-call mode: its own descriptors, pid and POSIX lock owner; the
/// node's file system, page cache and network shared). A daemon, as
/// `spawnDaemon`'s, and so is every task and thread it starts. The
/// process's number on its node, from 1; numbers are not reused in a run.
pub fn spawnProcess(s: *Sim, node: NodeId, start: *const fn (context: *const anyopaque) void, context: []const u8, context_alignment: std.mem.Alignment) error{ ConcurrencyUnavailable, NoSuchNode, TooManyProcesses }!u8 {
    if (node >= s.nodes.len) return error.NoSuchNode;
    const proc = s.procs_next[node];
    if (proc >= procs_started_max) return error.TooManyProcesses;
    if (!fitsBuffer(context.len, context_alignment)) return error.ConcurrencyUnavailable;
    const id = s.spawn(.{ .daemon = start }, context, null, 0) orelse return error.ConcurrencyUnavailable;
    s.procs_next[node] = proc + 1;
    // A program is its starter's user's.
    if (s.users.len != 0) s.users[userSlot(node, proc)] = s.users[userSlot(s.currentNode(), s.currentProc())];
    s.tasks[id].node = node;
    s.secSync(.acquire, id, seam.downKey(node));
    s.tasks[id].proc = proc;
    syssignal.unmasked(id);
    s.tasks[id].daemon = true;
    s.tasks[id].harness = false;
    s.daemons_spawned += 1;
    sysemu.processStarted();
    s.record(.node_spawn, node, id, proc, "process");
    return proc;
}

/// Whether process `proc` of `node` is alive: a task of it has not
/// finished, or its exit (`startReaper`) has yet to close what it had open.
pub fn processAlive(s: *Sim, node: NodeId, proc: u8) bool {
    for (s.tasks) |*t| {
        if (t.state == .free or t.state == .finished or t.runner) continue;
        if (t.node == node and t.proc == proc) return true;
    }
    s.sawEnd(s.current, node);
    return false;
}

/// Whether process `proc` of `node` runs: a task of it has not finished,
/// not counting its exit after a kill.
pub fn processRuns(s: *const Sim, node: NodeId, proc: u8) bool {
    for (s.tasks) |*t| {
        if (t.state == .free or t.state == .finished or t.reaper or t.runner or t.block == .exiting) continue;
        if (t.node == node and t.proc == proc) return true;
    }
    return false;
}

/// Whether process `proc` of `node` runs, or has ended and its parent has
/// not waited for it yet.
pub fn processIs(s: *const Sim, node: NodeId, proc: u8) bool {
    if (s.processRuns(node, proc)) return true;
    const p = &s.procs[programOf(proc) orelse return false];
    return p.used and !p.orphan and p.node == node;
}

/// Whether process `proc` of `node` has a task besides `except` that has
/// not finished (its exit's included).
fn processHasOther(s: *const Sim, node: NodeId, proc: u8, except: TaskId) bool {
    for (s.tasks, 0..) |*t, i| {
        if (i == except or t.state == .free or t.state == .finished or t.runner) continue;
        if (t.node == node and t.proc == proc) return true;
    }
    return false;
}

/// The process's exit: a task of it, on its node, that closes what it had
/// open (`endProcess`) and ends. It runs as the process's own, so
/// whatever it does goes to the process's node and table, and it may wait
/// as any close may. Without room for a task, nothing is closed (named as
/// `tasks_max`).
fn startReaper(s: *Sim, node: NodeId, proc: u8) void {
    const id = s.spawn(.{ .daemon = reapStart }, &.{}, null, 0) orelse {
        if (programOf(proc)) |slot| s.programEnded(slot);
        return;
    };
    const r = &s.tasks[id];
    r.node = node;
    r.proc = proc;
    r.reaper = true;
    r.daemon = true;
    r.harness = true;
}

fn reapStart(_: *const anyopaque) void {
    const s = active();
    s.endProcess();
    if (programOf(s.currentProc())) |slot| s.programEnded(slot);
}

/// A program a signal ended has closed what it had open: its parent sees
/// its end.
fn programEnded(s: *Sim, slot: u8) void {
    const p = &s.procs[slot];
    const t = &s.tasks[p.task];
    if (!p.used or t.state != .blocked or t.block != .exiting) return;
    s.closeStreams(p);
    s.procCloseCwd(p);
    p.exited = true;
    t.block = .none;
    t.state = .finished;
    s.secSync(.release, p.task, seam.futureKey(p.task));
    s.wakeAwaiter(p.task);
    if (!p.orphan) s.childEnded(slot);
    s.collectOrphans();
}

/// Process `proc` of `node` ends by `sig` (`signal.zig`).
pub fn endBySignal(s: *Sim, node: NodeId, proc: u8, term: std.process.Child.Term) void {
    if (proc == 0) {
        const body = &s.tasks[s.control];
        if (body.node == node and body.proc == 0) @panic("tardis: a signal would end the test's own process: catch or ignore it there, or send it to another");
        // The node's own programs, and whatever starts them again.
        if (s.tasks[s.current].node != node or s.current == s.control) return s.crashNode(node, .process_crash);
        // A program of the node did it, and goes with it. An armed crash
        // stays armed, as with `crashNode`.
        s.crashOwnNode(node, .process_crash);
    }
    const me = &s.tasks[s.current];
    const itself = me.node == node and me.proc == proc;
    if (syscalls.supported) if (itself) sysproc.ending(s, term) else sysproc.endingOther(s, node, proc, term);
    defer if (!itself and syscalls.supported) s.endForked();
    var dropped = false;
    if (programOf(proc)) |slot| {
        // Its first task stays as its end, for whoever waits.
        const p = &s.procs[slot];
        const t = &s.tasks[p.task];
        p.term = term;
        if (syscalls.supported) sysproc.dropped(s, p.task);
        s.forgetAwaiter(p.task);
        s.noteDropped(t);
        systhread.dropTask(s, p.task);
        syssignal.ended(s, p.task);
        s.runq.remove(p.task);
        s.timers[p.task] = no_timer;
        t.state = .blocked;
        t.block = .exiting;
        t.cancelable_block = false;
        t.deadline_ns = null;
        t.stores_len = 0;
        t.result_buf[0] = 0;
        dropped = true;
    }
    dropped = s.dropTasksOf(node, proc) or dropped or itself;
    if (dropped) s.memoryKept(node, proc);
    s.record(.note, node, proc, @intFromBool(dropped), "process killed");
    if (!dropped) return;
    s.startReaper(node, proc);
    if (itself and syscalls.supported) s.endForked();
    if (!itself) return s.sawEnd(s.current, node);
    // The running task is one of it: it goes no further.
    const id = s.current;
    if (me.state == .runnable) {
        if (me.group) |g| {
            me.group = null;
            g.state -|= 1;
            if (g.state == 0) {
                g.token.store(null, .release);
                s.wakeGroupWaiters(g);
            }
        }
        me.in_call = syscalls.parkedInCall(syscalls.selectorSave());
        s.noteDropped(me);
        systhread.dropTask(s, id);
        syssignal.ended(s, id);
        s.freeTask(id);
    }
    s.reschedule();
    unreachable; // a dropped task is never resumed
}

/// Children whose parents are gone, and that stand where those stood, go
/// too.
fn endForked(s: *Sim) void {
    while (sysproc.orphan(s)) |id| {
        const t = &s.tasks[id];
        if (id == s.current) continue;
        s.endBySignal(t.node, t.proc, signal_mod.Signal.KILL.term());
    }
}

/// The tasks of the process stop where they are.
pub fn stopProcess(s: *Sim, node: NodeId, proc: u8) void {
    s.touchGlobal();
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .runnable and t.node == node and t.proc == proc) s.runq.remove(@intCast(i));
    }
    const me = &s.tasks[s.current];
    if (me.node != node or me.proc != proc) return;
    s.reschedule();
    s.weakFence();
}

/// They go on.
pub fn goOn(s: *Sim, node: NodeId, proc: u8) void {
    s.touchGlobal();
    for (s.tasks, 0..) |*t, i| {
        if (t.state != .runnable or t.node != node or t.proc != proc) continue;
        s.runq.insert(@intCast(i));
        t.last_ran = s.pct_clock;
    }
}

fn isStopped(s: *const Sim, t: *const Task) bool {
    return s.signals_used and s.signals[userSlot(t.node, t.proc)].stopped;
}

/// What process `proc` of `node` has said of signals.
pub fn signalsOf(s: *Sim, node: NodeId, proc: u8) *signal_mod.State {
    s.signals_used = true;
    return &s.signals[userSlot(node, proc)];
}

pub fn signalsHere(s: *Sim) *signal_mod.State {
    return s.signalsOf(s.currentNode(), s.currentProc());
}

pub fn wakeSignaled(s: *Sim, node: NodeId, proc: u8) void {
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .blocked and t.block == .signal and t.node == node and t.proc == proc) s.wake(@intCast(i));
    }
}

fn resetSignals(s: *Sim) void {
    if (!s.signals_used) return;
    @memset(s.signals, .{});
    s.signals_used = false;
}

/// The process the running task belongs to, for something it opens: whose
/// exit closes it (`endProcess`). 0 inside an emulated system call: the
/// descriptor table says who has that open, and a descriptor passed to
/// another process outlives the one that opened it.
fn opener(s: *const Sim) u8 {
    const t = &s.tasks[s.current];
    return if (t.emulating != 0) 0 else t.proc;
}

/// Whether task `id` is one of process `proc` of `node` that a signal can
/// be for (`syssignal.zig`).
pub fn signalable(s: *const Sim, id: TaskId, node: NodeId, proc: u8) bool {
    const t = &s.tasks[id];
    // Task 0 is the scheduler.
    if (id == 0 or t.state == .free or t.state == .finished or t.reaper or t.runner or t.harness or t.block == .exiting) return false;
    return t.node == node and t.proc == proc;
}

/// The task process `proc` of `node` began as, where that is known.
pub fn leads(s: *const Sim, node: NodeId, proc: u8) ?TaskId {
    const id = if (programOf(proc)) |slot| s.procs[slot].task else s.control;
    return if (s.signalable(id, node, proc)) id else null;
}

pub fn userOf(s: *const Sim, node: NodeId, proc: u8) vfs_mod.User {
    return if (s.users.len == 0) .{} else s.users[userSlot(node, proc)];
}

/// A signal task `id` does not block is there: it goes on, if it waits in
/// a system call that one ends, or in a loop.
pub fn interruptTask(s: *Sim, id: TaskId) void {
    const t = &s.tasks[id];
    if (t.state != .blocked) return;
    if (t.block == .spin) return s.wakeSpinning();
    if (t.emulating != 0) {
        if (!t.cancelable_block and !t.signal_block) return;
        t.signaled = .wakes;
    }
    t.woke_by_signal = true;
    s.touchGlobal();
    s.wake(id);
}

/// The running task's system call ends as one a signal interrupted.
pub fn setSignaled(s: *Sim) void {
    s.tasks[s.current].signaled = .ended;
}

/// Whether what ended the running task's last wait was a signal.
pub fn lastCancelWasSignal(s: *const Sim) bool {
    return s.tasks[s.current].signaled == .ended;
}

/// The same, once.
pub fn wasSignaled(s: *Sim) bool {
    defer s.tasks[s.current].signaled = .no;
    return s.lastCancelWasSignal();
}

/// A task that waits for the timers of the running task's process.
pub fn spawnRunner(s: *Sim, start: *const fn (context: *const anyopaque) void, context: []const u8) ?TaskId {
    const id = s.spawn(.{ .daemon = start }, context, null, 0) orelse return null;
    const t = &s.tasks[id];
    t.runner = true;
    t.daemon = true;
    t.harness = true;
    return id;
}

/// A task for the requests of the running task's process's ring.
pub fn spawnWorker(s: *Sim, start: *const fn (context: *const anyopaque) void, context: []const u8) ?TaskId {
    const id = s.spawn(.{ .daemon = start }, context, null, 0) orelse return null;
    const t = &s.tasks[id];
    t.runner = true;
    t.worker = true;
    t.daemon = true;
    // The kernel's, and no thread a signal could be for.
    syssignal.allMasked(id);
    return id;
}

pub fn wakeRunner(s: *Sim, id: TaskId) void {
    if (s.tasks[id].state == .blocked) s.wake(id);
}

/// The running task's emulated calls never wait from now on, or do; what
/// was so before.
pub fn neverWait(s: *Sim, yes: bool) bool {
    const t = &s.tasks[s.current];
    defer t.no_wait = yes;
    return t.no_wait;
}

/// Whether what the running task calls says `EAGAIN` rather than wait.
pub fn neverWaits(s: *const Sim) bool {
    const t = &s.tasks[s.current];
    return t.no_wait or t.worker;
}

/// `Task.emulating` of the running task (`sysemu.zig`).
pub fn emulating(s: *Sim) *u8 {
    return &s.tasks[s.current].emulating;
}

/// `Vfs.openHandle`, for the process of the running task.
/// Something happened through an open file, for the node's `inotify`
/// watches, if it has any (`sysnotify.zig`).
pub fn notifyHandle(s: *Sim, value: u32, mask: u32, by_path: bool) void {
    if (!syscalls.supported) return;
    if (s.vfs.notify != null) sysnotify.onHandle(s, value, mask, by_path);
}

/// A program has opened `value`: its close will be told too. What a system
/// call opens is told by it (`sysemu.open`), if it is not for itself.
fn openedByTask(s: *Sim, value: u32) void {
    if (s.tasks[s.current].emulating == 0) s.noteOpened(value);
}

pub fn noteOpened(s: *Sim, value: u32) void {
    if (!syscalls.supported) return;
    (s.vfs.handle(value) catch return).opened = true;
    s.notifyHandle(value, sysnotify.in_open, true);
}

pub fn notifyAttributes(s: *Sim, ino: vfs_mod.InodeId, entry: u32) void {
    if (!syscalls.supported) return;
    if (s.vfs.notify != null) sysnotify.onInode(s, ino, entry, sysnotify.in_attrib);
}

fn notifyClose(s: *Sim, value: u32) void {
    if (!syscalls.supported) return;
    const h = s.vfs.handle(value) catch return;
    if (h.opened and h.refs == 1) s.notifyHandle(value, if (h.writable) sysnotify.in_close_write else sysnotify.in_close_nowrite, true);
}

fn openHandle(s: *Sim, ino: vfs_mod.InodeId, readable: bool, writable: bool) vfs_mod.Error!u32 {
    const v = try s.vfs.openHandle(ino, readable, writable);
    (s.vfs.handle(v) catch unreachable).proc = s.opener();
    return v;
}

/// The running task is the exit of its process, or its last task: what
/// the process has open is closed, as its own closes would close it.
/// First the descriptors of its system calls, then what it opened through
/// `std.Io`: files and directories (their locks go), sockets, and its ends
/// of its children's pipes. Its children live on, orphans.
fn endProcess(s: *Sim) void {
    if (syscalls.supported) sysemu.reapProcess(s);
    const node = s.currentNode();
    const proc = s.currentProc();
    syssignal.processEnded(node, proc);
    const ctx: *anyopaque = s;
    for (s.vfs.handles, 0..) |*h, i| {
        if (!h.used or h.proc != proc) continue;
        const handle = toHandle(s.vfs.encodeHandle(@intCast(i)));
        if (s.vfs.inodes[h.inode].kind == .dir) {
            dirClose(ctx, &.{.{ .handle = handle }});
        } else {
            fileClose(ctx, &.{makeFile(handleValue(handle))});
        }
    }
    for (s.net.sockets, 0..) |*k, i| {
        if (k.kind == .free or k.node != node or k.proc != proc) continue;
        netClose(ctx, &.{.{ .handle = toHandle(s.net.encode(@intCast(i))), .address = .{ .ip4 = .unspecified(0) } }});
    }
    for (0..pipe_mod.pipes_max) |i| {
        inline for (.{ .read, .write }) |end| {
            const v = s.pipes.encode(@intCast(i), end);
            if (s.pipes.decode(v)) |r| {
                if (s.pipes.nodeOf(r) == node and s.pipes.holder(r).* == proc) s.ownPipeClose(v);
            }
        }
    }
    for (&s.procs) |*p| {
        if (!p.used or p.node != node or p.parent != proc) continue;
        p.orphan = true;
    }
    s.collectOrphans();
}

/// Orphans (`Proc.orphan`) that have ended, and that no other task waits
/// for all the same (the test may hold any
/// process's child): their slots are free.
fn collectOrphans(s: *Sim) void {
    for (&s.procs, 0..) |*p, slot| {
        if (!p.used or !p.orphan) continue;
        const t = &s.tasks[p.task];
        if (t.state != .finished or t.awaiter != null) continue;
        const task = p.task;
        s.procReap(slot);
        s.freeTask(task);
    }
}

/// `SutAllocator.running`: the running task's process.
fn runningThunk(ctx: *anyopaque) usize {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    return procBit(s.currentNode(), s.currentProc());
}

fn procBit(node: NodeId, proc: u8) usize {
    return @as(usize, node) * procs_per_node + proc;
}

/// Tasks of process `proc` were dropped: the memory it allocated is
/// nobody's to free, and cannot be told from the rest of the heap it is
/// in, so that heap (its node's, or another's it was given the allocator
/// of) is not leak-checked for the rest of the run
/// (`SutAllocator.crash_kept`). A process that allocated nothing changes
/// nothing.
pub fn memoryKept(s: *Sim, node: NodeId, proc: u8) void {
    for (s.nodes) |*n| {
        if (n.heap.procs_allocated.isSet(procBit(node, proc))) n.heap.crash_kept = true;
    }
}

/// Kills process `proc` (from 1) of `node`, as `SIGKILL` would: its tasks
/// and threads are dropped where they are, and its exit closes its
/// descriptors (`startReaper`), so its locks go and its peers see its
/// sockets close; until that has run the process is still alive
/// (`processAlive`), as a Linux process is until its exit is done. The
/// node's file system and page cache, and its other processes, are
/// untouched. Called from a task of another process.
pub fn killProcess(s: *Sim, node: NodeId, proc: u8) void {
    assert(node < s.nodes.len);
    if (proc == 0) @panic("tardis: killProcess of a node's own process (0): crash the node instead");
    const t = &s.tasks[s.current];
    if (t.node == node and t.proc == proc) @panic("tardis: killProcess called from a task of the process being killed");
    if (s.signals_used) s.signals[userSlot(node, proc)] = .{};
    if (programOf(proc) != null) {
        if (s.processRuns(node, proc)) s.endBySignal(node, proc, signal_mod.Signal.KILL.term());
        return;
    }
    if (syscalls.supported) sysproc.endingOther(s, node, proc, signal_mod.Signal.KILL.term());
    defer if (syscalls.supported) s.endForked();
    const dropped = s.dropTasksOf(node, proc);
    if (dropped) s.memoryKept(node, proc);
    // One exit: a process killed again while its exit runs, or already
    // gone, has nothing more to close.
    if (dropped and !s.processHasOther(node, proc, 0)) s.startReaper(node, proc);
    s.record(.note, node, proc, @intFromBool(dropped), "process killed");
    s.sawEnd(s.current, node);
}

/// The tasks of `first`'s process are in no group any more whose memory is
/// from `low` to `high`.
pub fn leaveGroups(s: *Sim, first: TaskId, low: u64, high: u64) void {
    const is = &s.tasks[first];
    for (s.tasks) |*t| if (t.node == is.node and t.proc == is.proc) if (t.group) |g| {
        if (@intFromPtr(g) >= low and @intFromPtr(g) < high) t.group = null;
    };
}

/// `dropTasks` for the tasks of one process, with its threads, but its
/// exit (`startReaper`). True if it dropped any that had not finished.
fn dropTasksOf(s: *Sim, node: NodeId, proc: u8) bool {
    // The waits its tasks are in end first: a lock a dropped thread held
    // must not be handed to a waiter of its own process.
    sysemu.dropProcessWaits(node, proc);
    var any = false;
    for (s.tasks, 0..) |*t, i| {
        if (i == 0 or i == s.current or i == s.control) continue;
        if (t.state == .free or t.state == .finished or t.reaper or t.block == .exiting) continue;
        if (t.node != node or t.proc != proc) continue;
        const g = t.group orelse continue;
        t.group = null;
        g.state -|= 1;
        if (g.state == 0) {
            g.token.store(null, .release);
            s.wakeGroupWaiters(g);
        }
    }
    for (s.tasks, 0..) |*t, i| {
        if (i == 0 or i == s.current or i == s.control) continue;
        if (t.state == .free or t.reaper or t.block == .exiting) continue;
        if (t.node != node or t.proc != proc) continue;
        if (t.state != .finished) any = true;
        s.forgetAwaiter(@intCast(i));
        s.noteDropped(t);
        systhread.dropTask(s, @intCast(i));
        syssignal.ended(s, @intCast(i));
        sysuring.taskEnded(@intCast(i));
        t.state = .free;
        s.runq.remove(@intCast(i));
    }
    s.rebuildFreeList();
    return any;
}

/// Registers `name` in virtual DNS as node `node`'s address.
pub fn addHost(s: *Sim, name: []const u8, node: NodeId) void {
    assert(node < s.nodes.len);
    if (name.len > host_name_bytes_max) @panic("tardis: host name too long");
    if (s.hosts_len == s.hosts.len) @panic("tardis: too many hosts (raise limits.hosts_max)");
    const h = &s.hosts[s.hosts_len];
    @memcpy(h.name[0..name.len], name);
    h.name_len = @intCast(name.len);
    h.node = node;
    s.hosts_len += 1;
}

pub fn advanceTime(s: *Sim, delta_ns: u64) void {
    s.sleepUntil(s.now_ns + delta_ns, false);
}

pub const LeakReport = struct {
    tasks: u32,
    handles: u32,
    allocations: u64,
    sockets: u32 = 0,
    /// The nodes counted (those with no live daemon), one bit each.
    nodes: u128 = 0,

    pub fn any(r: LeakReport) bool {
        return r.tasks != 0 or r.handles != 0 or r.allocations != 0 or r.sockets != 0;
    }
};

/// Records each allocation's size and stack in every node's heap (`on`),
/// or stops: for the run a leak report makes again.
pub fn trackAllocations(s: *Sim, on: bool) void {
    for (s.nodes) |*n| n.heap.track(on);
}

/// Whether allocations are being recorded (`trackAllocations`).
pub fn trackingAllocations(s: *const Sim) bool {
    return s.nodes.len > 0 and s.nodes[0].heap.tracking;
}

/// Live resources at the end of the test body. Daemon tasks are never
/// counted. A node with a live daemon is skipped entirely, since its
/// daemons own that node's handles, sockets and heap legitimately; every
/// other node (and node 0's heap, which backs `env.allocator`) must be clean.
/// A crashed node's heap is wiped, so a crash does not strand allocations;
/// one the body lived on through is kept, and not counted (`crash_kept`).
pub fn leaks(s: *Sim, exclude: TaskId) LeakReport {
    var r: LeakReport = .{ .tasks = 0, .handles = 0, .allocations = 0 };
    var daemon_nodes: u128 = 0;
    for (s.tasks, 0..) |*t, i| {
        if (i == 0 or i == s.current or i == exclude) continue;
        if (t.state == .free) continue;
        if (t.daemon) {
            // One that has ended, and that nobody awaited, runs nothing.
            if (t.state != .finished) daemon_nodes |= @as(u128, 1) << @intCast(t.node);
        } else {
            r.tasks += 1;
        }
    }
    for (s.nodes, 0..) |*node, i| {
        if (daemon_nodes & (@as(u128, 1) << @intCast(i)) != 0) continue;
        r.nodes |= @as(u128, 1) << @intCast(i);
        r.handles += node.vfs.openHandleCount() + s.pipes.openEndsOn(@intCast(i));
        if (!node.heap.crash_kept) r.allocations += node.heap.live_count;
        r.sockets += s.net.openCountOn(@intCast(i));
    }
    return r;
}

/// The running task's decisions between `keyScope(n)` and `end` are keyed
/// by `n` and their order since, as if a child task made them: one scope
/// more or less, or another draw in one, changes no decision of another.
/// Numbers from 0x8000_0000 up do not meet the children's.
pub const KeyScope = struct {
    s: *Sim,
    task: TaskId,
    keys: decide.KeyContext,
    children: u32,

    pub fn end(k: *const KeyScope) void {
        const t = &k.s.tasks[k.task];
        t.keys = k.keys;
        t.children = k.children;
    }
};

pub fn keyScope(s: *Sim, n: u32) KeyScope {
    const t = &s.tasks[s.current];
    const k: KeyScope = .{ .s = s, .task = s.current, .keys = t.keys, .children = t.children };
    t.keys = k.keys.child(n);
    t.children = 0;
    return k;
}

/// A scope of its own for each call a task makes, as if the call were a
/// child it spawned.
pub fn callScope(s: *Sim) KeyScope {
    const t = &s.tasks[s.current];
    const n = t.children;
    t.children += 1;
    return s.keyScope(n);
}

pub fn generator(s: *Sim) fuzz.Generator {
    return .{
        .decider = &s.decider,
        .allocator = s.fuzz_arena.allocator(),
        .slice_len_max = s.config.limits.fuzz_slice_len_max,
    };
}

// ===========================================================================
// Fault helpers

/// `proc` 0: the whole node crashes; otherwise only that process of it
/// dies, and only its own file operations are counted.
pub const CrashArm = struct {
    node: NodeId,
    left: u32,
    mode: CrashMode,
    proc: u8 = 0,
    /// Operations counted so far.
    passed: u32 = 0,
    /// The keys `left` (from 0 to `within - 1`) and `mode` were drawn
    /// with; null when they were given.
    left_key: ?u64 = null,
    within: u32 = 0,
    mode_key: ?u64 = null,
    /// `Nemesis.recovery_crashes` armed it, not the test.
    chaos: bool = false,
};

/// `Env.crashAt`: node `node` crashes as a task of it (not the body, not
/// the driver) begins a file operation, after `after` such operations
/// have begun (drawn from 0 to `within - 1` when null), in `mode` (drawn
/// when null). With `proc` not 0, only that process of the node dies, at
/// its own `after`-th operation, as `killProcess` would kill it (`mode`
/// is then not drawn: nothing but the process is lost). Replaces a crash
/// armed before and not yet come.
pub fn armCrash(s: *Sim, node: NodeId, proc: u8, after: ?u32, within: u32, mode: ?CrashMode) void {
    assert(node < s.nodes.len);
    var arm: CrashArm = .{ .node = node, .left = undefined, .mode = undefined, .proc = proc, .within = @max(within, 1) };
    const keyed = s.decider.ctx != null;
    arm.left = after orelse blk: {
        const n = s.decider.range(.fault, 0, arm.within - 1);
        if (keyed) arm.left_key = s.decider.last_key;
        break :blk @intCast(n);
    };
    arm.mode = if (proc != 0) .process_crash else mode orelse blk: {
        const power = s.decider.boolean(.fault);
        if (keyed) arm.mode_key = s.decider.last_key;
        break :blk if (power) .power_loss else .process_crash;
    };
    s.crash_at = arm;
    const left = arm.left;
    const m = arm.mode;
    s.record(.note, node, left, @as(u64, @backingInt(m)) | @as(u64, proc) << 8, "crash armed");
}

/// Whether the crash armed is chaos's own.
pub fn chaosArmed(s: *const Sim) bool {
    return if (s.crash_at) |c| c.chaos else false;
}

/// Takes back a crash chaos armed that has yet to come.
pub fn disarmChaos(s: *Sim) void {
    if (s.chaosArmed()) s.crash_at = null;
}

/// Whether a crash armed by `armCrash` has yet to come.
pub fn crashArmed(s: *const Sim) bool {
    return s.crash_at != null;
}

/// A file operation begins in the running task: the armed crash counts it,
/// and comes now if it is due.
fn crashCountdown(s: *Sim) void {
    const c = &(s.crash_at orelse return);
    if (s.current == 0 or s.current == s.control) return;
    // Nor the harness's (chaos's nemesis): the work is what crashes, on
    // the body's tasks or on `spawnOn`'s.
    if (s.tasks[s.current].harness) return;
    if (s.tasks[s.current].node != c.node) return;
    if (c.proc != 0 and s.tasks[s.current].proc != c.proc) return;
    if (s.op_log) |l| s.logCrashPoint(l, c);
    c.passed += 1;
    if (c.left > 0) {
        c.left -= 1;
        return;
    }
    if (c.proc != 0) s.crashProcessFromTask(c.node, c.proc);
    s.crashFromTask(c.node, c.mode);
}

/// Directed exploration: the armed crash could come, or comes, at the
/// operation the running task begins.
fn logCrashPoint(s: *Sim, l: *directed.OpLog, c: *const CrashArm) void {
    const site = if (s.recording()) |r| r.site(s.tasks[s.current].rec_pending) else null;
    // What a power loss would leave is looked up only where one can be made
    // to come, which is what `Directed.observeCrashes` asks it for: the
    // crash comes here, or its place was drawn and could be this one; and
    // it is a power loss, or that was drawn.
    const here = c.left == 0 or (c.left_key != null and c.passed < c.within);
    const power = c.proc == 0 and (c.mode == .power_loss or c.mode_key != null);
    l.addCrash(.{
        .site = site orelse directed.no_site,
        .stack = if (site != null) s.callStack(l) else 0,
        .node = c.node,
        .proc = c.proc,
        .count = c.passed,
        .within = c.within,
        .left_key = c.left_key,
        .mode = c.mode,
        .mode_key = c.mode_key,
        .keep_key = s.crashKeepKey(c.node),
        .risk = if (here and power and l.crashes_len < l.crashes.len) s.nodes[c.node].vfs.atRisk(s.losesMetadata()) else null,
        // The process's death is all of it; a node's crash says what it
        // kept (`crashVfs`).
        .came = if (c.left == 0 and c.proc != 0) .process else null,
    }, c.left == 0 and c.proc == 0);
}

/// Process `proc` of `node` dies in the middle of the running task's
/// operation (the task is one of it): its other tasks and threads are
/// dropped, and so is this one, and its exit closes what it had open, as
/// after `killProcess`. The node and its other processes run on. Does not
/// return to the operation.
fn crashProcessFromTask(s: *Sim, node: NodeId, proc: u8) noreturn {
    s.crash_at = null;
    if (programOf(proc) != null) {
        s.endBySignal(node, proc, signal_mod.Signal.KILL.term());
        unreachable; // the running task is one of it
    }
    const id = s.current;
    _ = s.dropTasksOf(node, proc);
    s.memoryKept(node, proc);
    s.record(.note, node, proc, 1, "process crashed");
    // Its exit, a task of its own: the process has no other now.
    s.startReaper(node, proc);
    const t = &s.tasks[id];
    if (t.group) |g| {
        t.group = null;
        g.state -|= 1;
        if (g.state == 0) {
            g.token.store(null, .release);
            s.wakeGroupWaiters(g);
        }
    }
    t.in_call = syscalls.parkedInCall(syscalls.selectorSave());
    s.noteDropped(t);
    systhread.dropTask(s, id);
    s.freeTask(id);
    s.reschedule();
    unreachable; // a dropped task is never resumed
}

/// The node crashes in the middle of the running task's operation: its
/// tasks are dropped, this one too, the body is spared, and the node
/// reboots. Does not return to the operation.
fn crashFromTask(s: *Sim, node: NodeId, mode: CrashMode) noreturn {
    s.crash_at = null;
    s.crashOwnNode(node, mode);
}

fn crashOwnNode(s: *Sim, node: NodeId, mode: CrashMode) noreturn {
    const id = s.current;
    s.crashNodeSparing(node, mode, s.control);
    s.crash_count += 1;
    // The task itself, as `dropTasks` drops the others; its stack is left
    // once the switch below is made, and a later spawn reuses it.
    const t = &s.tasks[id];
    if (t.group) |g| {
        t.group = null;
        g.state -|= 1;
        if (g.state == 0) {
            g.token.store(null, .release);
            s.wakeGroupWaiters(g);
        }
    }
    // Inside a system call of system-call mode, as a switch would note.
    t.in_call = syscalls.parkedInCall(syscalls.selectorSave());
    s.noteDropped(t);
    s.freeTask(id);
    // The body lives on, and finds the node as it is now.
    if (s.control != 0) s.sawEnd(s.control, node);
    s.reschedule();
    unreachable; // a dropped task is never resumed
}

/// A limit of `Options.limits` that an operation can fail on.
pub const Limit = enum(u5) {
    tasks_max,
    heap_bytes_max,
    vfs_pages_max,
    vfs_file_pages_max,
    vfs_inodes_max,
    vfs_dentries_max,
    vfs_handles_max,
    net_sockets_max,
    // System-call mode's own tables: fixed sizes, not `Options.limits`.
    sys_descriptors,
    sys_pipes,
    sys_epoll_sets,
    sys_epoll_entries,
    sys_unix_sockets,
    sys_unix_backlog,
    sys_sockets,
    sys_duplicates,
    sys_lock_ranges,
    sys_lock_waiters,
    sys_mapped_files,
    sys_mappings,
    sys_threads,
    sys_thread_bases,
    sys_signal_processes,
    sys_rings,
    sys_ring_requests,
    sys_ring_completions,
    sys_ring_buffers,
    sys_watches,

    /// One of system-call mode's tables, whose size is fixed: a test
    /// cannot raise it. (The `Options.limits` variants are the first;
    /// a new one goes before `sys_descriptors`.)
    fn fixed(l: Limit) bool {
        return @backingInt(l) >= @backingInt(Limit.sys_descriptors);
    }

    comptime {
        // One variant names both tables of duplicates.
        std.debug.assert(sysnet.aliases_max == sysemu.dups_max);
    }

    /// Its place in `Options.limits` (or, for a fixed table, what it holds),
    /// and what failing on it looks like.
    fn describe(l: Limit) struct { []const u8, []const u8 } {
        return switch (l) {
            .tasks_max => .{ "tasks_max", "no task could be started (`io.concurrent`, a group's `concurrent` and `Env.spawnOn` fail with ConcurrencyUnavailable, starting a process with SystemResources; `io.async` runs the function in its caller; a request of io_uring that waits in a futex or for a process has a task of its own, and none is left to do others)" },
            .heap_bytes_max => .{ "heap_bytes_max", "an allocation through `env.allocator` failed with OutOfMemory" },
            .vfs_pages_max => .{ "vfs.pages_max", "the disk is full: a write failed with NoSpaceLeft" },
            .vfs_file_pages_max => .{ "vfs.file_pages_max", "a file cannot grow past this many 4 KiB pages: a write or a truncate failed with FileTooBig" },
            .vfs_inodes_max => .{ "vfs.inodes_max", "no file could be made: it failed with NoSpaceLeft" },
            .vfs_dentries_max => .{ "vfs.dentries_max", "no name could be added to a directory: it failed with NoSpaceLeft" },
            .vfs_handles_max => .{ "vfs.handles_max", "no file could be opened: it failed with ProcessFdQuotaExceeded" },
            .net_sockets_max => .{ "net.sockets_max", "no socket could be made (the limit is the whole network's, not a node's): it failed with SystemResources" },
            .sys_descriptors => .{ "pipe, socket pair, eventfd, timerfd, epoll and Unix-domain socket descriptors", "no more could be made: the call failed with EMFILE" },
            .sys_pipes => .{ "pipes (two to a socket pair or a connection)", "no pipe could be made: the call failed with EMFILE" },
            .sys_epoll_sets => .{ "epoll sets", "`epoll_create` failed with EMFILE" },
            .sys_epoll_entries => .{ "descriptors in one epoll set", "`epoll_ctl` failed with ENOSPC" },
            .sys_unix_sockets => .{ "Unix-domain sockets not connected", "`socket` failed with EMFILE" },
            .sys_unix_backlog => .{ "connections a Unix-domain listener holds unaccepted", "a `connect` waited, or failed with EAGAIN, where the listener's backlog had room" },
            .sys_sockets => .{ "IPv4 sockets", "`socket` or `accept` failed with EMFILE" },
            .sys_duplicates => .{ "duplicates (`dup`) of files, and of sockets", "`dup` failed with EMFILE" },
            .sys_lock_ranges => .{ "locked ranges (`flock` and byte-range locks)", "a lock failed with ENOLCK" },
            .sys_lock_waiters => .{ "tasks waiting for a lock", "a lock that would wait failed with ENOLCK" },
            .sys_mapped_files => .{ "files mapped into memory at once", "the `mmap` was a stray call" },
            .sys_mappings => .{ "shared mappings remembered for `msync`", "a mapping was made, but an `msync` of it will not find its file" },
            .sys_threads => .{ "threads the code started (`clone`)", "`clone` failed with EAGAIN (`pthread_create` with EAGAIN, Rust's `thread::spawn` panics)" },
            .sys_thread_bases => .{ "thread pointers of started threads, over every simulator of the process", "`clone` failed with EAGAIN" },
            .sys_signal_processes => .{ "processes that ask for signals, or their timers, by system call", "`sigaction`, `kill` or `sigaltstack` failed with ENOMEM, or a timer with EAGAIN" },
            .sys_rings => .{ "`io_uring` instances", "`io_uring_setup` failed with ENOMEM" },
            .sys_ring_requests => .{ "`io_uring` requests that are not complete", "`io_uring_enter` took fewer than were submitted" },
            .sys_ring_completions => .{ "`io_uring` completions for which their ring has no room", "a completion was lost, and counted in the ring's `overflow`" },
            .sys_ring_buffers => .{ "buffers, or groups of them, for the kernel to pick from in `io_uring`", "buffers could not be registered: ENOMEM" },
            .sys_watches => .{ "`inotify` watches (and 16 instances, and 64 removed files still open)", "a watch failed with ENOSPC, an instance with EMFILE, or events of a removed file were lost" },
        };
    }

    fn value(l: Limit, limits: Limits) u64 {
        return switch (l) {
            .tasks_max => limits.tasks_max,
            .heap_bytes_max => limits.heap_bytes_max,
            .vfs_pages_max => limits.vfs.pages_max,
            .vfs_file_pages_max => limits.vfs.file_pages_max,
            .vfs_inodes_max => limits.vfs.inodes_max,
            .vfs_dentries_max => limits.vfs.dentries_max,
            .vfs_handles_max => limits.vfs.handles_max,
            .net_sockets_max => limits.net.sockets_max,
            .sys_descriptors => sysfd.slots_max,
            .sys_pipes => sysfd.pipes_max,
            .sys_epoll_sets => sysfd.epolls_max,
            .sys_epoll_entries => sysfd.interest_max,
            .sys_unix_sockets => sysfd.unix_max,
            .sys_unix_backlog => sysfd.backlog_cap,
            .sys_sockets => sysnet.slots_max,
            .sys_duplicates => sysemu.dups_max,
            .sys_lock_ranges => sysemu.ofd_max,
            .sys_lock_waiters => sysemu.waiters_max,
            .sys_mapped_files => sysemu.backings_max,
            .sys_mappings => sysemu.mappings_max,
            .sys_threads => systhread.threads_max,
            .sys_thread_bases => syscalls.thread_bases_max,
            .sys_signal_processes => syssignal.procs_max,
            .sys_rings => sysuring.rings_max,
            .sys_ring_requests => sysuring.requests_max,
            .sys_ring_completions => sysuring.waiting_max,
            .sys_ring_buffers => sysuring.buffers_max,
            .sys_watches => sysnotify.watches_max,
        };
    }
};

/// An operation failed because a limit of the simulation was reached, not
/// because of anything the run drew, so that a failure it causes does not
/// look like the code's own: the trace notes it once per run, standard
/// error names it the first time this simulator reaches it, and the report
/// of a failed run names every limit the run reached (`printLimitsHit`).
pub fn limitHit(s: *Sim, limit: Limit, node: NodeId) void {
    const bit = @as(u32, 1) << @backingInt(limit);
    if (s.limits_hit & bit != 0) return;
    s.limits_hit |= bit;
    s.limits_reached |= bit;
    // In the trace, so a run and its repeat agree; not a step of its own
    // for exploration, which the failed operation already is.
    s.traceOnly(.note, node, @backingInt(limit), limit.value(s.config.limits), "limit reached");
    if (s.config.report and s.limits_printed & bit == 0) {
        s.limits_printed |= bit;
        s.printLimit(limit, node);
    }
}

/// Limits a run on another simulator reached (a worker's, a forked
/// child's, which do not print): named here, once each, as `limitHit`
/// names this simulator's own.
pub fn noteLimits(s: *Sim, mask: u32) void {
    s.limits_reached |= mask;
    if (!s.config.report) return;
    for (std.enums.values(Limit)) |l| {
        const bit = @as(u32, 1) << @backingInt(l);
        if (mask & bit == 0 or s.limits_printed & bit != 0) continue;
        s.limits_printed |= bit;
        s.printLimit(l, null);
    }
}

/// `node` null: reached on another simulator, whose node is not known.
fn printLimit(s: *const Sim, limit: Limit, node: ?NodeId) void {
    const name, const what = limit.describe();
    var buf: [32]u8 = undefined;
    const where = if (node) |n| std.fmt.bufPrint(&buf, "on node {d}", .{n}) catch unreachable else "in a run on another thread or process";
    if (limit.fixed()) {
        // The table is the whole run's, over all its nodes; `node` is the
        // one that asked.
        std.debug.print("tardis: system-call mode's table of {s} ({d}) is full (the run's, over all nodes; asked for {s}): {s}. It is a fixed limit of the simulation, not of the system it stands for, and not one a test can raise\n", .{ name, limit.value(s.config.limits), where, what });
        return;
    }
    std.debug.print("tardis: Options.limits.{s} ({d}) reached {s}: {s}. It is a limit of the simulation, not of the system it stands for: raise it if the code needs more\n", .{ name, limit.value(s.config.limits), where, what });
}

/// For the report of a failed run: the limits it reached, if any.
pub fn printLimitsHit(s: *const Sim) void {
    if (s.limits_hit == 0) return;
    for (std.enums.values(Limit)) |l| {
        if (s.limits_hit & (@as(u32, 1) << @backingInt(l)) == 0) continue;
        const name, _ = l.describe();
        if (l.fixed()) {
            std.debug.print("tardis: this run filled system-call mode's table of {s} ({d}), a fixed limit of the simulation\n", .{ name, l.value(s.config.limits) });
            continue;
        }
        std.debug.print("tardis: this run reached Options.limits.{s} ({d}), a limit of the simulation\n", .{ name, l.value(s.config.limits) });
    }
}

fn vfsLimitThunk(ctx: *anyopaque, v: *const vfs_mod.Vfs, kind: vfs_mod.LimitKind) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    const node: NodeId = for (s.nodes, 0..) |*n, i| {
        if (&n.vfs == v) break @intCast(i);
    } else 0;
    s.limitHit(switch (kind) {
        .pages_max => .vfs_pages_max,
        .file_pages_max => .vfs_file_pages_max,
        .inodes_max => .vfs_inodes_max,
        .dentries_max => .vfs_dentries_max,
        .handles_max => .vfs_handles_max,
    }, node);
}

/// An operation was refused by a limit the test set: noted in the trace
/// the first time in a run, for whoever reads it, and nothing more (it is
/// the system's limit, not the simulation's).
fn vfsResourceThunk(ctx: *anyopaque, v: *const vfs_mod.Vfs, kind: vfs_mod.ResourceKind, max: u64, device: u8) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    // One note a run for each kind, and one more for a device's own limit.
    const bit = @as(u16, 1) << (@as(u4, @backingInt(kind)) + @as(u4, if (device != 0) 8 else 0));
    if (s.resources_noted & bit != 0) return;
    s.resources_noted |= bit;
    const node: NodeId = for (s.nodes, 0..) |*n, i| {
        if (&n.vfs == v) break @intCast(i);
    } else 0;
    s.traceOnly(.note, node, @backingInt(kind), max, if (device != 0) "device limit reached" else "resource limit reached");
}

/// What a node has open besides files and directories: its sockets (one
/// not yet accepted is nobody's descriptor) and its ends of pipes. They
/// count against `ResourceLimits.open_files` (revision 190).
fn vfsOthersThunk(ctx: *anyopaque, v: *const vfs_mod.Vfs) i64 {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    const node: NodeId = for (s.nodes, 0..) |*n, i| {
        if (&n.vfs == v) break @intCast(i);
    } else return 0;
    // System-call mode's own: a socket nothing has bound or connected
    // yet, a pipe, a socket pair, an event, a timer or an epoll
    // descriptor, a Unix-domain socket, a `/proc` file.
    // (Its tables are the thread's, and keep what an earlier run in that
    // mode left: asked only in a run of the mode.)
    var n: i64 = s.net.openCountOn(node) + s.pipes.openEndsOn(node);
    // A duplicate's number is one more, as Linux counts every number, and
    // what is only in a message on its way is one less.
    if (s.config.emulate_syscalls) n += sysnet.freshOn(node) + sysfd.openOn(node) +
        sysemu.extraNumbersOn(s, node) + sysnet.extraNumbersOn(node) + sysfd.extraNumbersOn(node);
    for (s.tasks) |*t| {
        if (t.state != .runnable and t.state != .blocked) continue;
        if (t.node == node and t.fd_made) n -= 1;
    }
    return n;
}

/// System-call mode (`sysnet.zig`): the running task's call acts on a
/// socket that has its descriptor, from here until `fdHold(false)`.
pub fn fdHold(s: *Sim, on: bool) void {
    const t = &s.tasks[s.current];
    if (on) {
        t.fd_held += 1;
    } else {
        t.fd_held -= 1;
        if (t.fd_held == 0) t.fd_made = false;
    }
}

/// ... and its descriptor now names the connection made for it.
pub fn fdSettled(s: *Sim) void {
    s.tasks[s.current].fd_made = false;
}

/// Whether the test's limit of open files lets the running task's node
/// have `count` more descriptors that are not files: asked before a
/// socket or a pipe is made. The error is the operation's own for a
/// process at its limit, or `SystemResources` where it has none.
fn descriptorsFree(s: *Sim, comptime E: type, count: u32) ?E {
    // A socket of system-call mode was counted when `socket` or `accept`
    // took its descriptor.
    if (s.tasks[s.current].fd_held != 0) return null;
    s.vfs.openFilesFree(count) catch {
        if (comptime fault.hasError(E, "ProcessFdQuotaExceeded")) return @field(E, "ProcessFdQuotaExceeded");
        return @field(E, "SystemResources");
    };
    return null;
}

/// One draw of a rate of the resource class, where the operation has the
/// error and the rate is set (so that a check that sets none draws what
/// it drew before).
fn resourceFault(s: *Sim, comptime E: type, comptime name: []const u8, ppm: decide.Ppm, op: fault.OpKind) ?E {
    if (comptime fault.hasError(E, name)) {
        if (ppm != 0 and s.plan.isEnabled(.resource) and s.decider.chanceOf(.fault, .resource, ppm)) {
            s.record(.fault, @backingInt(op), 0, 0, name);
            return @field(E, name);
        }
    }
    return null;
}

/// `faults.no_space_ppm` at an operation that makes a name (a file, a
/// directory, a link): the disk has no room for it. Asked after
/// `injected`, with the operation's own kind. Not drawn when `sub_path`
/// names something that is there (null: the operation makes a name of
/// its own, an atomic create's temporary file): Linux looks the name
/// up before it takes any room, so a create of a file that exists, or a
/// `mkdir -p` of a directory that does, is never out of space.
fn noSpace(s: *Sim, comptime E: type, dir: Dir, sub_path: ?[]const u8, op: fault.OpKind) ?E {
    if (s.config.faults.no_space_ppm == 0) return null;
    if (sub_path) |path| {
        if (s.dirInode(dir)) |parent| {
            if (s.vfs.lookupEx(parent, path, false)) |_| return null else |_| {}
        } else |_| {}
    }
    return s.resourceFault(E, "NoSpaceLeft", s.config.faults.no_space_ppm, op);
}

fn netLimitThunk(ctx: *anyopaque, node: NodeId) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    s.limitHit(.net_sockets_max, node);
}

fn heapLimitThunk(ctx: *anyopaque, node: u8) void {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    s.limitHit(.heap_bytes_max, node);
}

fn injected(s: *Sim, comptime E: type, op: fault.OpKind) ?E {
    // A rule's short transfer is for the transfer this lets through; a
    // fault or a crash here ends the operation without one.
    const short = s.rule_short;
    s.rule_short = null;
    switch (op) {
        .open, .read, .write, .sync, .metadata => if (s.crash_at != null) s.crashCountdown(),
        else => {},
    }
    if (s.plan.takeTargeted(op)) |err| {
        s.record(.fault, @backingInt(op), 1, 0, @errorName(err));
        return fault.castError(E, err);
    }
    const probabilistic = switch (op) {
        .read, .write, .sync => true,
        else => false,
    };
    if (probabilistic and s.plan.isEnabled(.io_error) and s.decider.chanceOf(.fault, .io_error, s.config.faults.io_error_ppm)) {
        s.record(.fault, @backingInt(op), 0, 0, "InputOutput");
        return fault.castError(E, error.InputOutput);
    }
    // A disk that is full, a process at its limit of open files (revision
    // 189): only where the operation has the error, and drawn only when
    // the rate is set.
    const f = &s.config.faults;
    if (op == .write) if (s.resourceFault(E, "NoSpaceLeft", f.no_space_ppm, op)) |e| return e;
    if (op == .open or op == .accept or op == .connect) if (s.resourceFault(E, "ProcessFdQuotaExceeded", f.fd_quota_ppm, op)) |e| return e;
    s.rule_short = short;
    return null;
}

// ---------------------------------------------------------------------------
// Rules on operations (`rules.zig`, `Env.calls`; revision 177)

/// The recorder, while it records a run.
inline fn recording(s: *Sim) ?*rules_mod.Recorder {
    const r = s.call_recorder orelse return null;
    return if (r.live) r else null;
}

/// The matching context of an operation of `kind` by the running task, or
/// null when no rule names the kind (the common case: no rule at all)
/// and nothing records.
fn ruleOp(s: *Sim, kind: rules_mod.Kind) ?rules_mod.Table.Op {
    return s.ruleOpFor(kind, true);
}

/// `counts`: a rule's counts may change by this operation (false: it is
/// made for the recording alone, which is no state of the run).
fn ruleOpFor(s: *Sim, kind: rules_mod.Kind, counts: bool) ?rules_mod.Table.Op {
    const named = s.rules.names(kind);
    if (!named and s.recording() == null) return null;
    const t = &s.tasks[s.current];
    if (t.rules_quiet != 0 or t.harness) return null;
    // A rule's counts are state that later steps depend on: no step that
    // reaches one commutes with another, and no two such states merge.
    // (A recording is no such state: it only counts.)
    if (named and counts) s.touchGlobal();
    return .{ .kind = kind, .node = s.tasks[s.current].node, .fold = s.vfs.persona.caseInsensitive() };
}

/// `sub` from `dir`, as a path from the node's root, into `out`; null when
/// the directory is gone or the path does not fit.
fn rulePathInto(s: *Sim, out: []u8, dir: Dir, sub: []const u8) ?[]const u8 {
    var tmp: [512]u8 = undefined;
    const back = s.vfs.persona.backslashSeparator();
    const absolute = sub.len > 0 and (sub[0] == '/' or (back and sub[0] == '\\'));
    var len: usize = 0;
    if (!absolute) {
        const ino = s.dirInode(dir) catch return null;
        const base = s.vfs.dirPath(ino, &tmp) orelse return null;
        if (base.len > out.len) return null;
        if (base.len > 1) {
            @memcpy(out[0..base.len], base);
            len = base.len;
        }
    }
    var it = std.mem.tokenizeAny(u8, sub, if (back) "/\\" else "/");
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            while (len > 0 and out[len - 1] != '/') len -= 1;
            if (len > 0) len -= 1;
            continue;
        }
        if (len + 1 + c.len > out.len) return null;
        out[len] = '/';
        @memcpy(out[len + 1 ..][0..c.len], c);
        len += 1 + c.len;
    }
    if (len == 0) {
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

fn ruleDelay(s: *Sim, kind: rules_mod.Kind, ns: u64) void {
    s.record(.note, @backingInt(kind), ns, 0, "rule delay");
    if (ns > 0) s.sleepUntil(s.now_ns + ns, false);
}

fn ruleFail(s: *Sim, comptime E: type, kind: rules_mod.Kind, err: anyerror) E {
    s.record(.note, @backingInt(kind), 0, 0, @errorName(err));
    return fault.castError(E, err);
}

/// An operation on a path: a rule's delay now (nothing is looked up yet),
/// then a rule's failure.
fn rulesAtPath(s: *Sim, comptime E: type, kind: rules_mod.Kind, dir: Dir, sub: []const u8) ?E {
    return s.rulesAtPaths(E, kind, dir, sub, null);
}

/// The same, for an operation that names two paths (a rename: its source
/// and its destination); a rule matches if either matches.
fn rulesAtPaths(s: *Sim, comptime E: type, kind: rules_mod.Kind, dir: Dir, sub: []const u8, other: ?struct { Dir, []const u8 }) ?E {
    var op = s.ruleOp(kind) orelse return null;
    var buf: [512]u8 = undefined;
    var buf2: [512]u8 = undefined;
    op.path = s.rulePathInto(&buf, dir, sub);
    if (other) |o| op.path2 = s.rulePathInto(&buf2, o[0], o[1]);
    if (s.rules.take(op, .delay_ns, s.ruleDraw())) |a| s.ruleDelay(kind, a.delay_ns);
    if (s.rules.take(op, .fail, s.ruleDraw())) |a| {
        s.noteFailed(op);
        return s.ruleFail(E, kind, a.fail);
    }
    s.expectPend(op);
    return null;
}

/// An operation on a handle, before the handle is looked up for it: a
/// rule's delay. The operation looks its handle up afresh afterwards, so a
/// crash or a close during the wait is seen (a handle value closed and
/// given out again meanwhile is not told apart, as for `ioLatency`).
fn rulesDelayHandle(s: *Sim, kind: rules_mod.Kind, file: File) void {
    var op = s.ruleOp(kind) orelse return;
    op.handle_bits = if (s.fileHandle(file)) |h| h.rules else |_| 0;
    if (s.rules.take(op, .delay_ns, s.ruleDraw())) |a| s.ruleDelay(kind, a.delay_ns);
}

fn rulesFailHandle(s: *Sim, comptime E: type, kind: rules_mod.Kind, h: *const vfs_mod.Handle) ?E {
    var op = s.ruleOp(kind) orelse return null;
    op.handle_bits = h.rules;
    op.rec = h.rec;
    if (s.rules.take(op, .fail, s.ruleDraw())) |a| {
        s.noteFailed(op);
        return s.ruleFail(E, kind, a.fail);
    }
    s.expectPend(op);
    // A short transfer: kept for the read or write that follows with no
    // step between, which counts it against the short rules when it asks
    // for more than one byte (`shortLen`).
    // (Only with a rule of the kind: a recording alone gives an `op` too.)
    if ((kind == .read or kind == .write) and s.rules.names(kind)) s.rule_short = op;
    return null;
}

/// The state of `Config.omit` for an operation of the code under test.
inline fn omitting(s: *Sim) ?*omit_mod.State {
    const o = if (s.omit) |*o| o else return null;
    const t = &s.tasks[s.current];
    return if (t.rules_quiet != 0 or t.harness) null else o;
}

/// Whether this operation is left out: it does nothing and says it
/// succeeded. Asked once an operation, after its fault points.
pub fn omits(s: *Sim, kind: omit_mod.Kind, h: *const vfs_mod.Handle) bool {
    return s.omitsMark(kind, h.omit);
}

/// `omits`, of what a handle with the mark `mark` was open on.
pub fn omitsMark(s: *Sim, kind: omit_mod.Kind, mark: u16) bool {
    const o = s.omitting() orelse return false;
    return s.leftOut(o.atHandle(kind, mark, s.vfs.persona.caseInsensitive()));
}

/// An operation left out was not made: no expectation or recording counts it.
fn leftOut(s: *Sim, out: bool) bool {
    if (out) {
        const t = &s.tasks[s.current];
        t.expect_pending = 0;
        t.rec_pending = rules_mod.Recorder.nothing;
    }
    return out;
}

/// `omitsAt` of a delete, once it is known to succeed: what is at `sub` is
/// of the kind it deletes. (A directory that is not empty fails later, as
/// it would.)
fn omitsDelete(s: *Sim, dir: Dir, sub: []const u8, of_dir: bool) bool {
    if (s.omit == null) return false;
    const parent = s.dirInode(dir) catch return false;
    const ino = s.vfs.lookupEx(parent, sub, false) catch return false;
    if ((s.vfs.inodes[ino].kind == .dir) != of_dir or (of_dir and s.vfs.hasChildren(ino))) return false;
    return s.omitsAt(.delete, dir, sub);
}

fn omitsRename(s: *Sim, old_dir: Dir, old_sub: []const u8, new_dir: Dir, new_sub: []const u8) bool {
    return s.omit != null and s.pathNamesSomething(old_dir, old_sub) and s.omitsAt(.rename, new_dir, new_sub);
}

fn omitsAt(s: *Sim, kind: omit_mod.Kind, dir: Dir, sub: []const u8) bool {
    const o = s.omitting() orelse return false;
    var buf: [512]u8 = undefined;
    return s.leftOut(o.atPath(kind, s.rulePathInto(&buf, dir, sub), s.vfs.persona.caseInsensitive()));
}

/// `tardis.sync`'s locks: whether the one taken from `address` is left out.
pub fn omitsLock(s: *Sim, address: usize, lock: usize) bool {
    const o = s.omitting() orelse return false;
    return o.atLock(address, lock, @intCast(s.current));
}

/// ... and whether the running task only thinks it holds it.
pub fn omittedLock(s: *Sim, lock: usize) bool {
    const o = if (s.omit) |*o| o else return false;
    return o.unlocked(lock, @intCast(s.current));
}

fn ruleDraw(s: *Sim) rules_mod.Table.Draw {
    return .{ .d = &s.decider, .per_rule = &s.tasks[s.current].rule_draws };
}

/// A file opened by `sub` from `dir`: which rules of handle kinds its path
/// matches, kept on the handle.
fn ruleMarkHandle(s: *Sim, value: u32, dir: Dir, sub: []const u8) void {
    const marked = s.rules.anyHandlePath();
    const rec = s.recording();
    if (!marked and rec == null and s.omit == null) return;
    if (marked) s.touchGlobal();
    const h = s.vfs.handle(value) catch return;
    var buf: [512]u8 = undefined;
    const p = s.rulePathInto(&buf, dir, sub) orelse return;
    if (marked) h.rules = s.rules.handleBits(p, s.vfs.persona.caseInsensitive());
    if (s.omit) |*o| h.omit = o.mark(p, s.vfs.persona.caseInsensitive());
    if (rec) |r| h.rec = r.pathGroup(s.tasks[s.current].node, p, s.vfs.persona.caseInsensitive());
}

/// The running task's count of the emulator's own operations under way
/// (`Task.rules_quiet`).
pub fn rulesQuiet(s: *Sim) *u8 {
    return &s.tasks[s.current].rules_quiet;
}

const Peer = struct { node: ?u8, port: ?u16 };
const no_peer: Peer = .{ .node = null, .port = null };

/// A stream socket's peer, for matching rules (revision 179). On loopback
/// the peer's node is this node.
fn streamPeer(s: *Sim, handle: ionet.Socket.Handle) Peer {
    const slot = s.streamSlot(handle) orelse return no_peer;
    const so = &s.net.sockets[slot];
    return .{ .node = so.peer_node, .port = so.peer_port };
}

/// A datagram send's destination: its first message's (none for no message).
fn datagramPeer(s: *Sim, handle: ionet.Socket.Handle, messages: []const ionet.OutgoingMessage) Peer {
    const slot = s.dgramSlot(handle) orelse return no_peer;
    if (messages.len == 0) return no_peer;
    const a = messages[0].address.*;
    if (a == .ip6 and !s.config.net.ipv6) return no_peer;
    const to = s.net.destination(s.net.sockets[slot].node, a);
    return .{ .node = if (to) |d| d.node else null, .port = a.getPort() };
}

/// A network operation: a rule's delay now, then a rule's failure.
/// `pend`: its expectations are counted when its entry point returns
/// (`expecting`); a send or a receive's are counted at its completion
/// (`expectOperation`).
fn rulesAtNet(s: *Sim, comptime E: type, kind: rules_mod.Kind, peer_node: ?u8, port: ?u16, pend: bool) ?E {
    var op = s.ruleOp(kind) orelse return null;
    op.peer_node = peer_node;
    op.port = port;
    if (s.rules.take(op, .delay_ns, s.ruleDraw())) |a| s.ruleDelay(kind, a.delay_ns);
    if (s.rules.take(op, .fail, s.ruleDraw())) |a| {
        // A send or a receive is logged when it ends (`logNetOp`).
        if (pend) s.noteFailed(op);
        return s.ruleFail(E, kind, a.fail);
    }
    if (pend) s.expectPend(op);
    return null;
}

fn rulesAtLookup(s: *Sim, comptime E: type, name: []const u8) ?E {
    var op = s.ruleOp(.lookup) orelse return null;
    op.path = name;
    op.fold = true;
    if (s.rules.take(op, .delay_ns, s.ruleDraw())) |a| s.ruleDelay(.lookup, a.delay_ns);
    if (s.rules.take(op, .fail, s.ruleDraw())) |a| {
        s.noteFailed(op);
        return s.ruleFail(E, .lookup, a.fail);
    }
    s.expectPend(op);
    return null;
}

/// A stream send or receive about to begin, alone: a short rule that acts
/// makes its first transfer that moves bytes move half.
fn ruleShortNet(s: *Sim, kind: rules_mod.Kind, peer: anytype) void {
    // Not for a recording alone: a short rule registered while this
    // transfer waits does not reach it, recorded or not.
    if (!s.rules.names(kind)) return;
    var op = s.ruleOp(kind) orelse return;
    op.peer_node = peer.node;
    op.port = peer.port;
    s.tasks[s.current].net_short_op = op;
}

/// The running task's stream transfer is about to move more than one byte:
/// whether a short rule makes it move half. Counted once per operation.
fn takeNetShort(s: *Sim) bool {
    const t = &s.tasks[s.current];
    const op = t.net_short_op orelse return false;
    t.net_short_op = null;
    // A later step than the one that began the operation: rule counts are
    // state other steps depend on.
    s.touchGlobal();
    if (s.rules.take(op, .short, s.ruleDraw())) |_| {
        s.record(.note, @backingInt(op.kind), 0, 0, "rule short");
        return true;
    }
    return false;
}

/// Another program holds the files `pattern` matches on the running
/// task's node, for `ns` from now (`Calls.heldByAnother`).
pub fn addHold(s: *Sim, pattern: []const u8, ns: u64) void {
    s.touchGlobal();
    s.holds.prune(s.now_ns);
    if (ns == 0) return;
    s.holds.add(s.tasks[s.current].node, pattern, s.now_ns +| ns);
}

/// How long `std.Io` goes on trying on Windows when a file is in use:
/// 14 tries, with a sleep of 0, 1, 2, 4 ... 2048 ms between them
/// (`max_windows_kernel_bug_retries` in `std.Io.Threaded`), 4.095 s.
const windows_busy_sleeps = 13;

/// The running task's operation opens the file at `sub` anew: the error
/// it fails with when another program holds that file (revision 186; a
/// sharing violation, which only NTFS has), or null. Only a file that
/// exists is held; `follow`: the operation opens what a link at the end
/// of the path names, not the link. `retries`: `std.Io` tries again as it
/// does on Windows, so the task sleeps here (a cancel ends that), and the
/// operation goes through if the program lets go, or the file goes, in
/// time; the caller looks the path up afresh. A system call has no such
/// loop: refused at once.
fn heldByAnother(s: *Sim, comptime E: type, dir: Dir, sub: []const u8, retries: bool, follow: bool, refusal: vfs_mod.Error) ?E {
    if (s.holds.len == 0) return null;
    if (s.tasks[s.current].harness or s.tasks[s.current].rules_quiet != 0) return null;
    // The holds are state another task may add to, and time ends them.
    s.touchGlobal();
    s.holds.prune(s.now_ns);
    const node = s.tasks[s.current].node;
    var buf: [512]u8 = undefined;
    const p = s.rulePathInto(&buf, dir, sub) orelse return null;
    if (!s.heldNow(dir, sub, follow, node, p)) return null;
    s.record(.note, 0, 0, 0, "held by another program");
    if (!retries or s.config.emulate_syscalls) return vfsError(E, refusal);
    var attempt: u6 = 0;
    while (attempt < windows_busy_sleeps) : (attempt += 1) {
        const sleep_ms = (@as(u64, 1) << attempt) >> 1;
        if (comptime fault.hasError(E, "Canceled")) {
            if (sleep_ms != 0) s.sleepUntil(s.now_ns + sleep_ms * std.time.ns_per_ms, true);
            s.cancelPoint() catch return @field(E, "Canceled");
        } else if (sleep_ms != 0) s.sleepUntil(s.now_ns + sleep_ms * std.time.ns_per_ms, false);
        if (!s.heldNow(dir, sub, follow, node, p)) {
            s.holds.prune(s.now_ns);
            // The operation happens now, not when it was first tried.
            s.syncClock();
            return null;
        }
    }
    return vfsError(E, refusal);
}

fn pathNamesSomething(s: *Sim, dir: Dir, sub: []const u8) bool {
    const parent = s.dirInode(dir) catch return false;
    _ = s.vfs.lookupEx(parent, sub, false) catch return false;
    return true;
}

/// Whether a file is at `sub` now and a hold of `node` matches its path `p`.
fn heldNow(s: *Sim, dir: Dir, sub: []const u8, follow: bool, node: NodeId, p: []const u8) bool {
    const parent = s.dirInode(dir) catch return false;
    const ino = s.vfs.lookupEx(parent, sub, follow) catch return false;
    if (s.vfs.inodes[ino].kind != .file) return false;
    return s.holds.held(node, p, true, s.now_ns);
}

/// A system call the simulation left unanswered, made by the running
/// task: what a rule answers it (revision 183). The harness's tasks get
/// no answer.
pub fn strayAnswer(s: *Sim, number: u64) ?u64 {
    if (s.strays.len == 0 or s.tasks[s.current].harness) return null;
    // The answers are state another task may change: no step that asks
    // commutes with one that registers.
    s.touchGlobal();
    const value = s.strays.answer(number) orelse return null;
    s.record(.note, number, value, 0, "stray call answered");
    return value;
}

/// Registers an answer for a stray call or a stray file (`Env.calls`).
pub fn addStray(s: *Sim, number: ?u64, value: u64, path: []const u8, contents: []const u8) void {
    s.touchGlobal();
    if (number) |n| s.strays.addNumber(n, value) else s.strays.addFile(path, contents);
}

/// Registers a rule (`Env.calls`).
pub fn addRule(s: *Sim, kind: rules_mod.Kind, m: rules_mod.Match, action: rules_mod.Action, count: rules_mod.Count) void {
    s.touchGlobal();
    _ = s.rules.add(kind, m, action, count);
}

/// Registers an expectation (`Env.calls`; revision 182), and the entry
/// its order names, if any.
pub fn addExpect(s: *Sim, kind: rules_mod.Kind, m: rules_mod.Match, e: rules_mod.Expect, after: ?struct { rules_mod.Kind, rules_mod.Match }) void {
    s.touchGlobal();
    var x = e;
    if (after) |a| x.after = s.rules.add(a[0], a[1], .{ .expect = .{ .per_boot = e.per_boot, .witness = true } }, .{});
    _ = s.rules.add(kind, m, .{ .expect = x }, .{});
}

/// The running task's operation passed its fail point: the expectations
/// it matches wait for it to succeed.
fn expectPend(s: *Sim, op: rules_mod.Table.Op) void {
    if (s.recording()) |r| s.tasks[s.current].rec_pending = r.note(op);
    if (s.rules.expects == 0) return;
    s.tasks[s.current].expect_pending |= s.rules.expectBits(op);
}

/// An operation succeeded, matched by the expectations `bits`.
fn expectCommit(s: *Sim, bits: u32) void {
    // Counts are state later steps depend on, and this may be a later
    // step than the one that matched.
    s.touchGlobal();
    if (s.rules.commit(bits)) |b| s.expectBroke(b);
}

/// What tells one broken expectation from another when a failure is
/// shrunk: which, and how (0: none).
pub fn expectFindingKey(s: *Sim) u64 {
    const b = s.expect_broken orelse return 0;
    return decide.mix(@as(u64, b.index) + 1, @backingInt(b.why)) | 1;
}

/// The body returned: expectations counted too few times.
pub fn expectEnd(s: *Sim) void {
    if (s.rules.expects == 0) return;
    if (s.rules.endCheck()) |b| s.expectBroke(b);
}

fn expectBroke(s: *Sim, b: rules_mod.Table.Broken) void {
    const r = &s.rules.rules[b.index];
    s.record(.note, @backingInt(r.kind), b.index, @backingInt(b.why), "expectation failed");
    if (s.expect_broken != null) return;
    s.expect_broken = b;
    if (!s.config.report) return;
    const e = r.action.expect;
    var buf: [400]u8 = undefined;
    var buf2: [400]u8 = undefined;
    const what = s.rules.describe(b.index, &buf);
    switch (b.why) {
        .order => std.debug.print("tardis: expectation failed: a {s} succeeded with no {s} succeeding {s}\n", .{ what, s.rules.describe(e.after, &buf2), if (e.each) "since the previous one" else "before it" }),
        .too_many => std.debug.print("tardis: expectation failed: {s} succeeded {d} times{s}, more than the {d} expected\n", .{ what, b.count, if (e.per_boot) " in one boot" else "", e.at_most }),
        .too_few => std.debug.print("tardis: expectation failed: {s} succeeded {d} times{s}, fewer than the {d} expected\n", .{ what, b.count, if (e.per_boot) " in the run's last boot" else "", e.at_least }),
    }
    if (b.why != .too_few) std.debug.print("tardis: the operation was task {d}'s, on node {d}, at {d} ns\n", .{ s.current, s.tasks[s.current].node, s.now_ns });
}

/// An operation's entry point, wrapped so that the expectations its fail
/// point matched are counted if it returns without an error (revision
/// 182). Nothing more than a branch without expectations.
fn expecting(comptime f: anytype) @TypeOf(f) {
    const F = @typeInfo(@TypeOf(f)).@"fn";
    const P = F.param_types;
    const R = F.return_type.?;
    return switch (P.len) {
        2 => struct {
            fn g(a: P[0].?, b: P[1].?) R {
                return expectAround(simOf(a), f, .{ a, b });
            }
        }.g,
        3 => struct {
            fn g(a: P[0].?, b: P[1].?, c: P[2].?) R {
                return expectAround(simOf(a), f, .{ a, b, c });
            }
        }.g,
        4 => struct {
            fn g(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?) R {
                return expectAround(simOf(a), f, .{ a, b, c, d });
            }
        }.g,
        5 => struct {
            fn g(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?) R {
                return expectAround(simOf(a), f, .{ a, b, c, d, e });
            }
        }.g,
        6 => struct {
            fn g(a: P[0].?, b: P[1].?, c: P[2].?, d: P[3].?, e: P[4].?, h: P[5].?) R {
                return expectAround(simOf(a), f, .{ a, b, c, d, e, h });
            }
        }.g,
        else => @compileError("expecting: arity"),
    };
}

inline fn simOf(a: anytype) *Sim {
    return if (@TypeOf(a) == *Sim) a else fromUserdata(a);
}

inline fn expectAround(s: *Sim, comptime f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    // Saved and restored: what an operation matched is its own, whatever
    // runs inside it. Not skipped without expectations: one registered
    // while the operation waits before its fail point (a rule's delay,
    // latency) counts it.
    const saved = s.tasks[s.current].expect_pending;
    const saved_rec = s.tasks[s.current].rec_pending;
    s.tasks[s.current].expect_pending = 0;
    s.tasks[s.current].rec_pending = rules_mod.Recorder.nothing;
    const from = s.drawsSoFar();
    const r = @call(.auto, f, args);
    const t = &s.tasks[s.current];
    const bits = t.expect_pending;
    const group = t.rec_pending;
    t.expect_pending = saved;
    t.rec_pending = saved_rec;
    if (s.op_log != null) if (s.call_recorder.?.site(group)) |site| {
        var code: u16 = 0;
        if (r) |_| {} else |err| {
            const end = comptime fault.hasError(@TypeOf(err), "EndOfStream");
            if (!end or err != error.EndOfStream) code = @intFromError(err);
        }
        s.logOp(site, code, from, true);
    };
    if (bits != 0 or group[0] != rules_mod.Recorder.none or group[1] != rules_mod.Recorder.none) {
        var succeeded = true;
        if (r) |_| {} else |err| {
            // The end of a file is a read that succeeded with nothing, as
            // a positional read's 0 and a system call's are.
            succeeded = false;
            if (comptime fault.hasError(@TypeOf(err), "EndOfStream")) {
                if (err == error.EndOfStream) succeeded = true;
            }
        }
        if (succeeded) {
            if (bits != 0) s.expectCommit(bits);
            if (s.recording()) |rec| rec.succeeded(group);
        }
    }
    return r;
}

/// System-call mode (`sysnet.zig`): the send or receive that follows waits
/// for the call to say whether the program got it (a connected datagram
/// socket drops what came from elsewhere). Returns what to give
/// `expectRelease`.
pub fn expectHold(s: *Sim) Held {
    const t = &s.tasks[s.current];
    const saved: Held = .{ .bits = t.expect_pending, .group = t.rec_pending };
    t.expect_pending = 0;
    t.rec_pending = rules_mod.Recorder.nothing;
    t.expect_held = true;
    return saved;
}

pub const Held = struct { bits: u32, group: rules_mod.Recorder.Pair };

/// ... and the call's word: `keep`, the operation counts.
pub fn expectRelease(s: *Sim, saved: Held, keep: bool) void {
    const t = &s.tasks[s.current];
    const bits = t.expect_pending;
    const group = t.rec_pending;
    t.expect_pending = saved.bits;
    t.rec_pending = saved.group;
    t.expect_held = false;
    if (keep and bits != 0) s.expectCommit(bits);
    if (keep) if (s.recording()) |rec| rec.succeeded(group);
}

/// A send or a receive completed: counted against the expectations it
/// matches if it succeeded.
fn expectOperation(s: *Sim, operation: Io.Operation, result: Io.Operation.Result) void {
    if (s.rules.expects == 0 and s.recording() == null) return;

    const kind: rules_mod.Kind, const peer: Peer = switch (operation) {
        .net_read => |op| blk: {
            _ = result.net_read catch return;
            break :blk .{ .recv, s.streamPeer(op.socket_handle) };
        },
        .net_write => |op| blk: {
            _ = result.net_write catch return;
            break :blk .{ .send, s.streamPeer(op.socket_handle) };
        },
        .net_receive => |op| blk: {
            if (result.net_receive[0] != null or result.net_receive[1] == 0) return;
            const port: ?u16 = if (s.dgramSlot(op.socket_handle)) |slot| s.net.sockets[slot].local_port else null;
            break :blk .{ .recv, .{ .node = null, .port = port } };
        },
        .net_send => |op| blk: {
            // Some messages went out before an error: it sent.
            if (result.net_send[0] != null and result.net_send[1] == 0) return;
            break :blk .{ .send, s.datagramPeer(op.socket_handle, op.messages) };
        },
        else => return,
    };
    // Without expectations nothing of the run's is counted here, as when
    // nothing records.
    var o = s.ruleOpFor(kind, s.rules.expects != 0) orelse return;
    o.peer_node = peer.node;
    o.port = peer.port;
    const t = &s.tasks[s.current];
    if (s.recording()) |rec| {
        const group = rec.note(o);
        if (t.expect_held) t.rec_pending = group else rec.succeeded(group);
    }
    const bits = if (s.rules.expects == 0) 0 else s.rules.expectBits(o);
    if (bits == 0) return;
    if (t.expect_held) t.expect_pending |= bits else s.expectCommit(bits);
}

/// Keyed draws of the run so far (0 when they are not logged).
fn drawsSoFar(s: *const Sim) u32 {
    return if (s.domain_log) |l| @intCast(l.len) else 0;
}

/// Directed exploration: an operation of the running task at `site` ended
/// with `err` (0: it succeeded), its draws those since `from`; `whole`:
/// they are its own (not a batch's).
fn logOp(s: *Sim, site: u16, err: u16, from: u32, whole: bool) void {
    const l = s.op_log orelse return;
    const cut = !whole or if (s.domain_log) |d| d.overflowed else true;
    l.add(.{ .site = site, .err = err, .from = from, .to = s.drawsSoFar(), .path = s.tasks[s.current].keys.path, .cut = cut, .stack = s.callStack(l) });
}

/// The running task is in the system call with this frame, or (null) in none
/// any more. True if that is of use to somebody.
pub fn noteCallContext(s: *Sim, context: ?*anyopaque) bool {
    const l = s.op_log orelse return false;
    if (l.places == null) return false;
    s.tasks[s.current].call_context = context;
    return true;
}

/// Directed exploration by line (`Options.directed.lines`): the running
/// task's stack; 0 when that is not asked for or there is none.
fn callStack(s: *Sim, l: *directed.OpLog) u16 {
    const p = l.places orelse return 0;
    if (!std.debug.sys_can_stack_trace or !std.options.allow_stack_tracing) return 0;
    var buf: [places_mod.depth_max]usize = undefined;
    // As an allocation's stack is taken (`alloc.zig`).
    const saved = syscalls.untrap();
    defer syscalls.selectorRestore(saved);
    // Walking the stack takes room on it, which a small one does not have.
    const stack = s.tasks[s.current].stack;
    const here = @frameAddress();
    const lowest = @intFromPtr(stack.ptr);
    // (The body's own task has none here: it is on the check's.)
    if (stack.len > 0) {
        const enough = if (here >= lowest and here < lowest + stack.len)
            here - lowest >= places_mod.room
        else
            syscalls.roomBelow(here, places_mod.room);
        if (!enough) {
            p.no_room +|= 1;
            return 0;
        }
    }
    const t = syscalls.callerStack(s.tasks[s.current].call_context, &buf);
    return p.note(t);
}

/// An operation a rule is about to fail: noted for its site alone (a
/// recording does not count it), so that directed exploration sees it.
fn noteFailed(s: *Sim, op: rules_mod.Table.Op) void {
    if (s.op_log == null) return;
    const r = s.recording() orelse return;
    s.tasks[s.current].rec_pending = r.noteUncounted(op);
}

/// Directed exploration: a send or a receive ended, however it ended.
/// `whole`: the draws since `from` are its own.
fn logNetOp(s: *Sim, operation: Io.Operation, result: Io.Operation.Result, from: u32, whole: bool) void {
    if (s.op_log == null) return;
    const r = s.recording() orelse return;
    const kind: rules_mod.Kind, const peer: Peer, const err: ?anyerror = switch (operation) {
        .net_read => |op| .{ .recv, s.streamPeer(op.socket_handle), if (result.net_read) |_| null else |e| e },
        .net_write => |op| .{ .send, s.streamPeer(op.socket_handle), if (result.net_write) |_| null else |e| e },
        .net_receive => |op| .{ .recv, .{ .node = null, .port = if (s.dgramSlot(op.socket_handle)) |slot| s.net.sockets[slot].local_port else null }, result.net_receive[0] },
        // Some messages went out before an error: it sent.
        .net_send => |op| .{ .send, s.datagramPeer(op.socket_handle, op.messages), if (result.net_send[1] > 0) null else result.net_send[0] },
        else => return,
    };
    var o = s.ruleOpFor(kind, false) orelse return;
    o.peer_node = peer.node;
    o.port = peer.port;
    const site = r.site(r.noteUncounted(o)) orelse return;
    s.logOp(site, if (err) |e| @intFromError(e) else 0, from, whole);
}

/// Common prologue for operations that may be canceled.
fn enter(s: *Sim, comptime E: type) E!void {
    if (comptime fault.hasError(E, "Canceled")) {
        s.cancelPoint() catch return @field(E, "Canceled");
    }
    s.maybeYield();
}

/// The latencies in `[lo, hi]` a draw at `now_ns` chooses among
/// (`Options.latency_classes`): the least, the greatest, and one just
/// before, at and just after each time something is already due: a task's
/// deadline, a message's arrival, a connection's fault. Null when there are
/// more than fit.
fn latencyClasses(ctx: *anyopaque, now_ns: u64, lo: u64, hi: u64, out: []u64) ?usize {
    const s: *Sim = @ptrCast(@alignCast(ctx));
    // What is due on any node decides what this step may do.
    s.touchGlobal();
    var c: LatencyClasses = .{ .now_ns = now_ns, .lo = lo, .hi = hi, .out = out };
    c.add(lo);
    c.add(hi);
    for (s.tasks, 0..) |*t, id| {
        if (t.state == .blocked and t.deadline_ns != null) c.due(s.timers[id]);
    }
    s.net.eachDue(&c, LatencyClasses.due);
    if (c.full) return null;
    std.mem.sort(u64, out[0..c.len], {}, std.sort.asc(u64));
    return c.len;
}

const LatencyClasses = struct {
    now_ns: u64,
    lo: u64,
    hi: u64,
    out: []u64,
    len: usize = 0,
    full: bool = false,

    fn add(c: *LatencyClasses, d: u64) void {
        if (d < c.lo or d > c.hi) return;
        for (c.out[0..c.len]) |x| if (x == d) return;
        if (c.len == c.out.len) {
            c.full = true;
            return;
        }
        c.out[c.len] = d;
        c.len += 1;
    }

    fn due(c: *LatencyClasses, at_ns: u64) void {
        if (at_ns <= c.now_ns or at_ns == no_timer) return;
        const d = at_ns - c.now_ns;
        c.add(d - 1);
        // The tie: what two things due at once do next can interleave.
        c.add(d);
        c.add(d +| 1);
    }
};

fn ioLatency(s: *Sim) void {
    const extra = s.nodes[s.currentNode()].disk_extra_ns;
    if (extra != 0) s.sleepUntil(s.now_ns + extra, false);
    const f = s.config.faults;
    if (f.io_latency_max_ns == 0) return;
    if (!s.plan.isEnabled(.latency)) return;
    const d = s.decider.latency(.latency, s.now_ns, f.io_latency_min_ns, f.io_latency_max_ns);
    if (d == 0) return;
    s.sleepUntil(s.now_ns + d, false);
}

/// Possibly shortens a transfer of `n` bytes.
fn shortLen(s: *Sim, n: usize) usize {
    if (s.rule_short) |op| {
        s.rule_short = null;
        if (n > 1) if (s.rules.take(op, .short, s.ruleDraw())) |_| {
            s.record(.note, @backingInt(op.kind), n, n / 2, "rule short");
            return n / 2;
        };
    }
    if (n <= 1) return n;
    if (!s.plan.isEnabled(.short_io)) return n;
    if (!s.decider.chanceOf(.fault, .short_io, s.config.faults.short_io_ppm)) return n;
    return @intCast(s.decider.range(.fault, 1, n - 1));
}

fn vfsError(comptime E: type, err: vfs_mod.Error) E {
    return switch (err) {
        error.InvalidHandle => fault.castError(E, error.Unexpected),
        else => fault.castError(E, err),
    };
}

// ===========================================================================
// Handles

fn handleValue(h: File.Handle) u32 {
    if (is_windows) return @truncate(@intFromPtr(h));
    return @bitCast(@as(i32, @intCast(h)));
}

fn toHandle(v: u32) File.Handle {
    if (is_windows) return @ptrFromInt(@as(usize, v));
    return @intCast(v);
}

/// Resolves a directory handle. Handles TARDIS did not issue (for example
/// `Dir.cwd()`) refer to the root.
fn dirInode(s: *Sim, dir: Dir) vfs_mod.Error!vfs_mod.InodeId {
    const v = handleValue(dir.handle);
    if (v == vfs_mod.root_handle_value) return vfs_mod.root_inode;
    const h = s.vfs.handle(v) catch |err| {
        const slot_plus = v & 0xFFFF;
        const epoch = v >> 16;
        const ours = slot_plus >= 1 and slot_plus <= s.vfs.handles.len and epoch >= 1 and epoch <= 0x3FFF;
        if (ours) return err;
        return vfs_mod.root_inode;
    };
    if (s.vfs.inodes[h.inode].kind != .dir) return error.NotDir;
    return h.inode;
}

fn fileHandle(s: *Sim, file: File) vfs_mod.Error!*vfs_mod.Handle {
    return s.vfs.handle(handleValue(file.handle));
}

pub fn rootDir() Dir {
    return .{ .handle = toHandle(vfs_mod.root_handle_value) };
}

pub const fileOf = makeFile;
fn makeFile(v: u32) File {
    return .{ .handle = toHandle(v), .flags = .{ .nonblocking = false } };
}

fn intOrVoid(comptime T: type, v: u64) T {
    return switch (@typeInfo(T)) {
        .void => {},
        .int => @intCast(@min(v, std.math.maxInt(T))),
        else => @compileError("unexpected stat field type"),
    };
}

fn makeStat(s: *Sim, ino: vfs_mod.InodeId) File.Stat {
    const i = &s.vfs.inodes[ino];
    const t: Io.Timestamp = .{ .nanoseconds = @as(i96, s.config.epoch_offset_ns) + i.mtime_ns };
    const is_dir = i.kind == .dir;
    return .{
        .inode = intOrVoid(File.INode, @as(u64, ino) + 1),
        .nlink = intOrVoid(File.NLink, i.cur_links),
        .size = if (is_dir) 0 else i.cur_len_bytes,
        .permissions = s.permissionsOf(ino),
        .kind = fileKind(i.kind),
        .atime = null,
        .mtime = t,
        .ctime = t,
        .block_size = vfs_mod.page_bytes,
    };
}

fn syncClock(s: *Sim) void {
    s.vfs.now_ns = s.now_ns;
}

// ===========================================================================
// VTable

const vtable: Io.VTable = blk: {
    var v = Io.failing.vtable.*;
    v.async = async;
    v.concurrent = concurrent;
    v.await = await;
    v.cancel = cancel;
    v.groupAsync = groupAsync;
    v.groupConcurrent = groupConcurrent;
    v.groupAwait = groupAwait;
    v.groupCancel = groupCancel;
    v.recancel = recancel;
    v.swapCancelProtection = swapCancelProtection;
    v.checkCancel = checkCancel;
    v.futexWait = futexWait;
    v.futexWaitUncancelable = futexWaitUncancelable;
    v.futexWake = futexWake;
    v.operate = operate;
    v.dirCreateDir = dirCreateDir;
    v.dirCreateDirPath = dirCreateDirPath;
    v.dirCreateDirPathOpen = dirCreateDirPathOpen;
    v.dirOpenDir = dirOpenDir;
    v.dirStat = dirStat;
    v.dirStatFile = dirStatFile;
    v.dirAccess = dirAccess;
    v.dirCreateFile = dirCreateFile;
    v.dirOpenFile = dirOpenFile;
    v.dirClose = dirClose;
    v.dirDeleteFile = dirDeleteFile;
    v.dirDeleteDir = dirDeleteDir;
    v.dirRename = dirRename;
    v.dirRenamePreserve = dirRenamePreserve;
    v.dirCreateFileAtomic = dirCreateFileAtomic;
    v.dirSetPermissions = dirSetPermissions;
    v.dirSetFilePermissions = dirSetFilePermissions;
    v.fileSetPermissions = fileSetPermissions;
    v.dirSetOwner = dirSetOwner;
    v.dirSetFileOwner = dirSetFileOwner;
    v.fileSetOwner = fileSetOwner;
    v.fileStat = fileStat;
    v.fileLength = fileLength;
    v.fileClose = fileClose;
    v.fileWritePositional = fileWritePositional;
    v.fileReadPositional = fileReadPositional;
    v.fileSeekBy = fileSeekBy;
    v.fileSeekTo = fileSeekTo;
    v.fileSync = fileSync;
    v.fileSetLength = fileSetLength;
    v.now = now;
    v.clockResolution = clockResolution;
    v.sleep = sleep;
    v.random = random;
    v.randomSecure = randomSecure;
    v.dirRead = dirRead;
    v.fileLock = fileLock;
    v.fileTryLock = fileTryLock;
    v.fileUnlock = fileUnlock;
    v.fileDowngradeLock = fileDowngradeLock;
    v.netListenIp = netListenIp;
    v.netAccept = netAccept;
    v.netConnectIp = netConnectIp;
    v.netClose = netClose;
    v.netShutdown = netShutdown;
    v.netWriteFile = netWriteFile;
    v.netLookup = netLookup;
    v.netBindIp = netBindIp;
    v.batchAwaitAsync = batchAwaitAsync;
    v.batchAwaitConcurrent = batchAwaitConcurrent;
    v.batchCancel = batchCancel;
    v.dirHardLink = dirHardLink;
    v.fileHardLink = fileHardLink;
    v.dirSymLink = dirSymLink;
    v.dirReadLink = dirReadLink;
    v.processSpawn = processSpawn;
    v.childWait = childWait;
    v.childKill = childKill;
    v.processReplace = processReplace;
    v.fileIsTty = fileIsTty;
    v.fileSupportsAnsiEscapeCodes = fileSupportsAnsiEscapeCodes;
    v.fileEnableAnsiEscapeCodes = fileEnableAnsiEscapeCodes;
    // Every entry that is still std's own refuses the call. Each is wrapped
    // so that the run remembers which one it was (plan3.md D1).
    @setEvalBranchQuota(100_000);
    const table = @typeInfo(Io.VTable).@"struct";
    for (table.field_names, table.field_types) |name, T| {
        if (refusalIsQuiet(name)) continue;
        const theirs = @field(Io.failing.vtable.*, name);
        if (@field(v, name) == theirs) @field(v, name) = refusing(name, T, theirs);
    }
    break :blk v;
};

/// The same calls for a run whose tasks' orders are compared
/// (`History.How.tasks`): one that does not tell what it uses comes
/// after all its node did, and what the caller gave it is used.
const telling_vtable: Io.VTable = blk: {
    @setEvalBranchQuota(100_000);
    var v = vtable;
    const table = @typeInfo(Io.VTable).@"struct";
    for (table.field_names, table.field_types) |name, T| {
        @field(v, name) = telling(name, T, @field(vtable, name));
    }
    break :blk v;
};

/// The calls that tell what they use themselves, or use nothing but the
/// caller's own.
fn tellsAll(name: []const u8) bool {
    const names = [_][]const u8{
        "async",                     "concurrent",  "await",
        "cancel",                    "groupAsync",  "groupConcurrent",
        "groupAwait",                "groupCancel", "recancel",
        "swapCancelProtection",      "checkCancel", "futexWait",
        "futexWaitUncancelable",     "futexWake",   "now",
        "clockResolution",           "sleep",       "random",
        "randomSecure",              "fileIsTty",   "fileSupportsAnsiEscapeCodes",
        "fileEnableAnsiEscapeCodes",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn telling(comptime name: []const u8, comptime P: type, comptime orig: anytype) P {
    const info = @typeInfo(@typeInfo(P).pointer.child).@"fn";
    const R = info.return_type.?;
    const p = info.param_types;
    if (p.len == 0 or p[0].? != ?*anyopaque) return orig;
    return switch (p.len) {
        1 => &struct {
            fn f(u: ?*anyopaque) R {
                const c = Call(tellsAll(name)).begin(u, .{});
                defer c.end(.{});
                return orig(u);
            }
        }.f,
        2 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?) R {
                const c = Call(tellsAll(name)).begin(u, .{a});
                defer c.end(.{a});
                return orig(u, a);
            }
        }.f,
        3 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?) R {
                const c = Call(tellsAll(name)).begin(u, .{ a, b });
                defer c.end(.{ a, b });
                return orig(u, a, b);
            }
        }.f,
        4 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c_: p[3].?) R {
                const c = Call(tellsAll(name)).begin(u, .{ a, b, c_ });
                defer c.end(.{ a, b, c_ });
                return orig(u, a, b, c_);
            }
        }.f,
        5 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c_: p[3].?, d: p[4].?) R {
                const c = Call(tellsAll(name)).begin(u, .{ a, b, c_, d });
                defer c.end(.{ a, b, c_, d });
                return orig(u, a, b, c_, d);
            }
        }.f,
        6 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c_: p[3].?, d: p[4].?, e: p[5].?) R {
                const c = Call(tellsAll(name)).begin(u, .{ a, b, c_, d, e });
                defer c.end(.{ a, b, c_, d, e });
                return orig(u, a, b, c_, d, e);
            }
        }.f,
        7 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c_: p[3].?, d: p[4].?, e: p[5].?, g: p[6].?) R {
                const c = Call(tellsAll(name)).begin(u, .{ a, b, c_, d, e, g });
                defer c.end(.{ a, b, c_, d, e, g });
                return orig(u, a, b, c_, d, e, g);
            }
        }.f,
        else => @compileError("std.Io." ++ name ++ " takes more arguments than `telling` wraps"),
    };
}

/// A call into the simulator by a task whose orders are compared: it uses
/// all its node has when it begins, when it ends, and at each step
/// between (`reschedule`).
///
/// `tells`: the call does that itself (`tellsAll`).
fn Call(comptime tells: bool) type {
    return struct {
        s: *Sim,

        fn begin(userdata: ?*anyopaque, args: anytype) @This() {
            const c: @This() = .{ .s = fromUserdata(userdata) };
            c.uses(args);
            c.s.enterOrders();
            if (!tells) if (c.s.ordersNow()) |o| {
                o.calls[c.s.current] += 1;
            };
            return c;
        }

        fn end(c: @This(), args: anytype) void {
            if (!tells) if (c.s.ordersNow()) |o| {
                o.calls[c.s.current] -|= 1;
            };
            c.uses(args);
            c.s.leaveOrders();
        }

        fn uses(c: @This(), args: anytype) void {
            if (tells) return;
            const o = c.s.ordersNow() orelse return;
            o.use(c.s.current, Orders.key(.node, c.s.currentNode()), true);
            inline for (args) |a| used(o, c.s.current, a);
        }

        /// The memory the caller gave: all it points to, one step deep, and
        /// the buffers of a list of them.
        fn used(o: *Orders, task: TaskId, a: anytype) void {
            switch (@typeInfo(@TypeOf(a))) {
                .pointer => |p| switch (p.size) {
                    .slice => {
                        o.memory(task, @intFromPtr(a.ptr), a.len * @sizeOf(p.child), !p.attrs.@"const");
                        if (@typeInfo(p.child) == .pointer and @typeInfo(p.child).pointer.size == .slice) for (a) |b| used(o, task, b);
                    },
                    .one => if (@typeInfo(p.child) != .@"opaque" and @typeInfo(p.child) != .@"fn") o.memory(task, @intFromPtr(a), @sizeOf(p.child), !p.attrs.@"const"),
                    else => {},
                },
                .optional => if (a) |b| used(o, task, b),
                else => {},
            }
        }
    };
}

/// No simulated file is a terminal. (`std.Io.failing` has `unreachable`
/// for these three, which a program that asks would run into.)
fn fileIsTty(userdata: ?*anyopaque, file: File) Io.Cancelable!bool {
    _ = userdata;
    _ = file;
    return false;
}

fn fileSupportsAnsiEscapeCodes(userdata: ?*anyopaque, file: File) Io.Cancelable!bool {
    _ = userdata;
    _ = file;
    return false;
}

fn fileEnableAnsiEscapeCodes(userdata: ?*anyopaque, file: File) File.EnableAnsiEscapeCodesError!void {
    _ = userdata;
    _ = file;
    return error.NotTerminalDevice;
}

/// Entries left to `std.Io.failing` that are not wrapped. For three the
/// answer there is a fine answer for a simulated program ("stderr is
/// busy", "no progress pipe"). The two `fileWriteFile` entries answer
/// "unimplemented" and std then copies by reading and writing, which is
/// simulated: `Dir.copyFile` works, and the program never called them.
fn refusalIsQuiet(comptime name: []const u8) bool {
    for ([_][]const u8{ "crashHandler", "tryLockStderr", "progressParentFile", "fileWriteFileStreaming", "fileWriteFilePositional" }) |quiet| {
        if (std.mem.eql(u8, name, quiet)) return true;
    }
    return false;
}

/// Entries that are `unreachable` in `std.Io.failing`. Most cannot be
/// called without an earlier call having succeeded (a memory map that was
/// never created, a child that was never spawned); `lockStderr` and
/// `netInterfaceName` can. Under the simulator each panics by name where
/// std would be undefined behaviour in a release build. The list is kept
/// by hand: an entry that a later Zig makes `unreachable` is not on it
/// until someone adds it.
fn refusalPanics(comptime name: []const u8) bool {
    for ([_][]const u8{
        "lockStderr",           "unlockStderr",
        "fileMemoryMapDestroy", "fileMemoryMapSetLength",
        "fileMemoryMapRead",    "fileMemoryMapWrite",
        "netInterfaceName",
    }) |name_panics| {
        if (std.mem.eql(u8, name, name_panics)) return true;
    }
    return false;
}

/// `orig` (an entry of `std.Io.failing`) behind a function that first notes
/// `name` in the simulator.
fn refusing(comptime name: []const u8, comptime P: type, comptime orig: anytype) P {
    const info = @typeInfo(@typeInfo(P).pointer.child).@"fn";
    const R = info.return_type.?;
    const p = info.param_types;
    if (p.len == 0 or p[0].? != ?*anyopaque) return orig;
    return switch (p.len) {
        1 => &struct {
            fn f(u: ?*anyopaque) R {
                noteRefused(u, name);
                return orig(u);
            }
        }.f,
        2 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?) R {
                noteRefused(u, name);
                return orig(u, a);
            }
        }.f,
        3 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?) R {
                noteRefused(u, name);
                return orig(u, a, b);
            }
        }.f,
        4 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c: p[3].?) R {
                noteRefused(u, name);
                return orig(u, a, b, c);
            }
        }.f,
        5 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c: p[3].?, d: p[4].?) R {
                noteRefused(u, name);
                return orig(u, a, b, c, d);
            }
        }.f,
        6 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c: p[3].?, d: p[4].?, e: p[5].?) R {
                noteRefused(u, name);
                return orig(u, a, b, c, d, e);
            }
        }.f,
        7 => &struct {
            fn f(u: ?*anyopaque, a: p[1].?, b: p[2].?, c: p[3].?, d: p[4].?, e: p[5].?, g: p[6].?) R {
                noteRefused(u, name);
                return orig(u, a, b, c, d, e, g);
            }
        }.f,
        else => @compileError("std.Io." ++ name ++ " takes more arguments than `refusing` wraps"),
    };
}

fn noteRefused(userdata: ?*anyopaque, comptime name: []const u8) void {
    if (comptime refusalPanics(name)) @panic("tardis: the program called std.Io." ++ name ++ ", which the simulator does not model");
    const s: *Sim = @ptrCast(@alignCast(userdata.?));
    s.refused_calls +|= 1;
    for (s.refused[0..s.refused_len]) |have| {
        if (have.ptr == name.ptr) return;
    }
    if (s.refused_len == s.refused.len) return;
    s.refused[s.refused_len] = name;
    s.refused_len += 1;
}

/// The names of the unmodelled `std.Io` calls this run has made so far (at
/// most the first four distinct ones).
pub fn refusedCalls(s: *const Sim) []const []const u8 {
    return s.refused[0..s.refused_len];
}

/// One line for a failure report, when the run made such a call.
pub fn printRefused(s: *const Sim) void {
    if (s.refused_len == 0) return;
    std.debug.print("tardis: this run called std.Io operations the simulator does not model ({d} call{s}):", .{ s.refused_calls, if (s.refused_calls == 1) "" else "s" });
    for (s.refusedCalls()) |name| std.debug.print(" {s}", .{name});
    std.debug.print("{s}. Each got the answer std.Io.failing gives it (an error; setting timestamps does nothing and succeeds) and reached nothing real.\n", .{if (s.refused_len == s.refused.len) " (and maybe others)" else ""});
}

// --- tasks -----------------------------------------------------------------

fn async(
    userdata: ?*anyopaque,
    result: []u8,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) ?*Io.AnyFuture {
    const s = fromUserdata(userdata);
    const fits = fitsBuffer(context.len, context_alignment) and fitsBuffer(result.len, result_alignment);
    const inline_run = !fits or s.decider.chanceOf(.schedule, .async_inline, s.config.async_inline_ppm);
    if (!inline_run) {
        if (s.spawn(.{ .future = start }, context, null, result.len)) |id| {
            s.maybeYield();
            return @ptrCast(&s.tasks[id]);
        }
    }
    s.record(.spawn, 0, 2, 0, "inline");
    s.startInline(start, .{ context.ptr, result.ptr });
    return null;
}

fn concurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    result_alignment: std.mem.Alignment,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque, result: *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const s = fromUserdata(userdata);
    if (!fitsBuffer(context.len, context_alignment) or !fitsBuffer(result_len, result_alignment))
        return error.ConcurrencyUnavailable;
    const id = s.spawn(.{ .future = start }, context, null, result_len) orelse return error.ConcurrencyUnavailable;
    s.maybeYield();
    return @ptrCast(&s.tasks[id]);
}

fn taskIdOf(s: *Sim, any_future: *Io.AnyFuture) TaskId {
    const t: *Task = @ptrCast(@alignCast(any_future));
    const id: TaskId = @intCast((@intFromPtr(t) - @intFromPtr(s.tasks.ptr)) / @sizeOf(Task));
    assert(&s.tasks[id] == t);
    return id;
}

fn awaitTask(s: *Sim, id: TaskId, result: []u8) void {
    const t = &s.tasks[id];
    if (s.ordersNow()) |o| o.use(s.current, Orders.key(.sync, seam.futureKey(id)), true);
    while (t.state != .finished) {
        assert(t.state != .free); // awaiting an abandoned task
        t.awaiter = s.current;
        s.block(.{ .await_task = id }, null, false);
    }
    @memcpy(result, t.result_buf[0..result.len]);
    s.orderMemory(@intFromPtr(result.ptr), result.len, true);
    s.weakFence();
    s.secSync(.acquire, s.current, seam.futureKey(id));
    s.freeTask(id);
}

fn await(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    _ = result_alignment;
    const s = fromUserdata(userdata);
    s.awaitTask(s.taskIdOf(any_future), result);
}

fn cancel(userdata: ?*anyopaque, any_future: *Io.AnyFuture, result: []u8, result_alignment: std.mem.Alignment) void {
    _ = result_alignment;
    const s = fromUserdata(userdata);
    const id = s.taskIdOf(any_future);
    s.orderAll();
    s.requestCancel(id);
    s.awaitTask(id, result);
}

fn groupAdd(s: *Sim, g: *Io.Group) void {
    s.orderMemory(@intFromPtr(g), @sizeOf(Io.Group), true);
    g.state += 1;
    g.token.store(@ptrCast(s), .release);
}

fn groupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) void {
    const s = fromUserdata(userdata);
    const fits = fitsBuffer(context.len, context_alignment);
    if (fits and !s.decider.chanceOf(.schedule, .async_inline, s.config.async_inline_ppm)) {
        if (s.spawn(.{ .group = start }, context, group, 0)) |_| {
            s.groupAdd(group);
            s.maybeYield();
            return;
        }
    }
    s.record(.spawn, 0, 3, 0, "inline");
    s.startInline(start, .{context.ptr});
}

fn groupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    context: []const u8,
    context_alignment: std.mem.Alignment,
    start: *const fn (context: *const anyopaque) void,
) Io.ConcurrentError!void {
    const s = fromUserdata(userdata);
    if (!fitsBuffer(context.len, context_alignment)) return error.ConcurrencyUnavailable;
    _ = s.spawn(.{ .group = start }, context, group, 0) orelse return error.ConcurrencyUnavailable;
    s.groupAdd(group);
    s.maybeYield();
}

fn cancelGroupMembers(s: *Sim, g: *Io.Group) void {
    s.orderAll();
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .free or t.state == .finished) continue;
        if (t.group != g) continue;
        s.requestCancel(@intCast(i));
    }
}

fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
    _ = token;
    const s = fromUserdata(userdata);
    var canceled = false;
    s.orderMemory(@intFromPtr(group), @sizeOf(Io.Group), true);
    while (group.state > 0) {
        if (!canceled) {
            s.cancelPoint() catch {
                canceled = true;
                s.cancelGroupMembers(group);
            };
        }
        if (group.state == 0) break;
        s.block(.{ .group = group }, null, !canceled);
    }
    s.weakFence();
    s.secSync(.acquire, s.current, @intFromPtr(group));
    group.token.store(null, .release);
    if (canceled) return error.Canceled;
}

fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
    _ = token;
    const s = fromUserdata(userdata);
    s.cancelGroupMembers(group);
    while (group.state > 0) s.block(.{ .group = group }, null, false);
    s.weakFence();
    s.secSync(.acquire, s.current, @intFromPtr(group));
    group.token.store(null, .release);
}

fn recancel(userdata: ?*anyopaque) void {
    const s = fromUserdata(userdata);
    s.tasks[s.current].cancel_requested = true;
}

fn swapCancelProtection(userdata: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
    const s = fromUserdata(userdata);
    const t = &s.tasks[s.current];
    const old = t.cancel_protection;
    t.cancel_protection = new;
    return old;
}

fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    s.maybeYield();
}

// --- futex -----------------------------------------------------------------

/// The current node's clock reading for global virtual time `g`.
fn localTime(s: *const Sim, g: u64) i128 {
    const drift = s.nodes[s.currentNode()].drift_ppm;
    return @as(i128, g) + @divTrunc(@as(i128, g) * drift, decide.ppm_one);
}

/// Global virtual nanoseconds that elapse while the current node's clock
/// advances by `local_delta`.
pub fn globalDelta(s: *const Sim, local_delta: i128) u64 {
    if (local_delta <= 0) return 0;
    const drift = s.nodes[s.currentNode()].drift_ppm;
    const den: i128 = @as(i128, decide.ppm_one) + drift;
    const g = @divFloor(local_delta * decide.ppm_one + den - 1, den);
    return @intCast(@min(g, std.math.maxInt(u64) - s.now_ns));
}

fn deadlineFrom(s: *Sim, timeout: Io.Timeout) ?u64 {
    switch (timeout) {
        .none => return null,
        .duration => |d| return s.now_ns + s.globalDelta(d.raw.nanoseconds),
        .deadline => |d| {
            var ns: i128 = d.raw.nanoseconds;
            if (d.clock == .real) ns -= @as(i128, s.config.epoch_offset_ns) + s.nodes[s.currentNode()].real_offset_ns;
            return s.now_ns + s.globalDelta(ns - s.localTime(s.now_ns));
        },
    }
}

fn futexWaitImpl(s: *Sim, ptr: *const u32, expected: u32, deadline_ns: ?u64, ends: enum { woken, canceled, signaled }) void {
    if (s.ordersNow()) |o| {
        o.memory(s.current, @intFromPtr(ptr), 4, false);
        o.use(s.current, Orders.key(.futex, @intFromPtr(ptr)), true);
    }
    if (@atomicLoad(u32, ptr, .acquire) != expected) {
        s.maybeYield();
        return;
    }
    if (s.plan.isEnabled(.spurious_wakeup) and s.decider.chanceOf(.fault, .spurious_wakeup, s.config.faults.spurious_wakeup_ppm)) {
        s.record(.futex_wait, 0, 1, 0, "spurious");
        s.maybeYield();
        return;
    }
    s.record(.futex_wait, 0, 0, 0, "");
    const t = &s.tasks[s.current];
    t.signal_block = ends == .signaled;
    s.block(.{ .futex = @intFromPtr(ptr) }, deadline_ns, ends == .canceled);
    t.signal_block = false;
}

/// A `futex` wait made by system call (`sysemu.zig`): never a cancelation
/// point (the kernel's is not one, and a cancel spent on a libc that loops
/// on `EINTR` would be lost), and it says whether its deadline ended it,
/// as the kernel does: a task a wake picked returns woken even if its
/// deadline has also passed. A signal ends it (`.signaled`), unless a wake
/// picked it first.
pub fn futexWaitSyscall(s: *Sim, ptr: *const u32, expected: u32, timeout: Io.Timeout) enum { woken, timed_out, signaled } {
    const deadline_ns = if (s.deadlineFrom(timeout)) |d| syssignal.waitsUntil(s, d) else null;
    const t = &s.tasks[s.current];
    t.woke_by_timeout = false;
    s.futexWaitImpl(ptr, expected, deadline_ns, .signaled);
    if (t.signaled == .wakes) {
        t.signaled = .ended;
        return .signaled;
    }
    return if (t.woke_by_timeout) .timed_out else .woken;
}

fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: Io.Timeout) Io.Cancelable!void {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    s.tasks[s.current].woke_by_futex = false;
    s.futexWaitImpl(ptr, expected, s.deadlineFrom(timeout), .canceled);
    // A wake this task used up is not also its cancelation (revision 187).
    // std's own wait never is both: on Linux, macOS and the BSDs it returns
    // from the system call without an error and the cancel request stays
    // for the next cancelation point. Were it both, a task woken by an
    // `Io.Mutex.unlock` and canceled before it ran would give up with the
    // lock free and the wake spent, and the next waiter would sleep for
    // ever. The caller looks at its word again: the lock is taken if it is
    // free, and the next wait is the cancelation point.
    if (s.tasks[s.current].woke_by_futex) return;
    try s.cancelPoint();
}

fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
    const s = fromUserdata(userdata);
    s.futexWaitImpl(ptr, expected, null, .woken);
}

fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    const s = fromUserdata(userdata);
    _ = s.futexWakeNoYield(ptr, max_waiters);
    s.maybeYield();
}

/// Wakes up to `max_waiters` tasks waiting on `ptr`, and gives no other
/// task a turn: what system-call mode's `FUTEX_WAKE_OP` needs to wake on
/// two words in one step, as Linux's does under both locks. The number
/// woken.
pub fn futexWakeNoYield(s: *Sim, ptr: *const u32, max_waiters: u32) u32 {
    const addr = @intFromPtr(ptr);
    if (s.ordersNow()) |o| o.use(s.current, Orders.key(.futex, addr), true);
    var woken: u32 = 0;
    while (woken < max_waiters) {
        var count: u64 = 0;
        for (s.tasks) |*t| {
            if (t.state == .blocked and t.block == .futex and t.block.futex == addr) count += 1;
        }
        if (count == 0) break;
        var pick = s.decider.pick(count);
        if (s.history) |h| if (h.how == .whole) s.historyGlobal(pick);
        for (s.tasks, 0..) |*t, i| {
            if (t.state != .blocked or t.block != .futex or t.block.futex != addr) continue;
            if (pick == 0) {
                t.woke_by_futex = true;
                s.wake(@intCast(i));
                break;
            }
            pick -= 1;
        }
        woken += 1;
    }
    s.record(.futex_wake, woken, max_waiters, 0, "");
    return woken;
}

// --- time and randomness ---------------------------------------------------

fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
    const s = fromUserdata(userdata);
    var t: i128 = s.localTime(s.now_ns);
    if (clock == .real) t += @as(i128, s.config.epoch_offset_ns) + s.nodes[s.currentNode()].real_offset_ns;
    if (s.ordersNow()) |o| o.note(s.current, @truncate(@as(u128, @bitCast(t))));
    return .{ .nanoseconds = @intCast(t) };
}

fn clockResolution(userdata: ?*anyopaque, clock: Io.Clock) Io.Clock.ResolutionError!Io.Duration {
    _ = userdata;
    _ = clock;
    return .{ .nanoseconds = 1 };
}

fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    const deadline = s.deadlineFrom(timeout);
    s.record(.sleep, if (deadline) |d| d -| s.now_ns else std.math.maxInt(u64), 0, 0, "");
    s.block(.sleep, deadline, true);
    try s.cancelPoint();
}

/// `sleep` by system call: one made again after a signal goes on for what
/// was left.
pub fn sleepSyscall(s: *Sim, timeout: Io.Timeout) Io.Cancelable!void {
    try s.cancelPoint();
    const deadline = if (s.deadlineFrom(timeout)) |d| syssignal.waitsUntil(s, d) else null;
    s.record(.sleep, if (deadline) |d| d -| s.now_ns else std.math.maxInt(u64), 0, 0, "");
    s.block(.sleep, deadline, true);
    try s.cancelPoint();
}

fn random(userdata: ?*anyopaque, buffer: []u8) void {
    const s = fromUserdata(userdata);
    s.decider.fill(.random, buffer);
    s.orderMemory(@intFromPtr(buffer.ptr), buffer.len, true);
    s.record(.random, buffer.len, 0, 0, "");
}

fn randomSecure(userdata: ?*anyopaque, buffer: []u8) Io.RandomSecureError!void {
    random(userdata, buffer);
}

// --- directories -----------------------------------------------------------

const dirCreateDir = expecting(dirCreateDirRaw);
fn dirCreateDirRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirError!void {
    const s = fromUserdata(userdata);
    const E = Dir.CreateDirError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .mkdir, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, dir, sub_path, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    _ = s.vfs.makeDirAs(parent, sub_path, modeFor(permissions, 0o777)) catch |err| return vfsError(E, err);
    s.record(.mkdir, 0, 0, 0, sub_path);
}

const dirCreateDirPath = expecting(dirCreateDirPathRaw);
fn dirCreateDirPathRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions) Dir.CreateDirPathError!Dir.CreatePathStatus {
    const s = fromUserdata(userdata);
    const E = Dir.CreateDirPathError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .mkdir, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, dir, sub_path, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    const r = s.vfs.makePathAs(parent, sub_path, modeFor(permissions, 0o777), false) catch |err| return vfsError(E, err);
    s.record(.mkdir, 1, 0, 0, sub_path);
    return switch (r.status) {
        .existed => .existed,
        .created => .created,
    };
}

const dirCreateDirPathOpen = expecting(dirCreateDirPathOpenRaw);
fn dirCreateDirPathOpenRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: Dir.Permissions, options: Dir.OpenOptions) Dir.CreateDirPathOpenError!Dir {
    const s = fromUserdata(userdata);
    const E = Dir.CreateDirPathOpenError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .mkdir, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, dir, sub_path, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    const r = s.vfs.makePathAs(parent, sub_path, modeFor(permissions, 0o777), true) catch |err| return vfsError(E, err);
    // The directories are made and the open is refused, as `mkdir` and
    // then `open` at the limit.
    if (s.resourceFault(E, "ProcessFdQuotaExceeded", s.config.faults.fd_quota_ppm, .open)) |e| {
        s.record(.mkdir, 1, 0, 0, sub_path);
        return e;
    }
    if (options.iterate) s.vfs.need(r.inode, .{ .read = true }) catch |err| return vfsError(E, err);
    const h = s.openHandle(r.inode, true, false) catch |err| return vfsError(E, err);
    s.ruleMarkHandle(h, dir, sub_path);
    s.record(.mkdir, 2, h, 0, sub_path);
    if (options.iterate) s.openedByTask(h);
    return .{ .handle = toHandle(h) };
}

const dirOpenDir = expecting(dirOpenDirRaw);
fn dirOpenDirRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.OpenOptions) Dir.OpenError!Dir {
    const s = fromUserdata(userdata);
    const E = Dir.OpenError;
    try s.enter(E);
    if (s.rulesAtPath(E, .open_dir, dir, sub_path)) |e| return e;
    if (s.injected(E, .open)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    const ino = s.vfs.lookup(parent, sub_path) catch |err| return vfsError(E, err);
    if (s.vfs.inodes[ino].kind != .dir) return vfsError(E, error.NotDir);
    // Listed, it must be readable; to be only gone through (`O_PATH`), not.
    if (options.iterate) s.vfs.need(ino, .{ .read = true }) catch |err| return vfsError(E, err);
    const h = s.openHandle(ino, true, false) catch |err| return vfsError(E, err);
    s.ruleMarkHandle(h, dir, sub_path);
    s.record(.open, h, 1, 0, sub_path);
    // (To be only gone through it is an `O_PATH`, of which nobody hears.)
    if (options.iterate) s.openedByTask(h);
    return .{ .handle = toHandle(h) };
}

fn dirStat(userdata: ?*anyopaque, dir: Dir) Dir.StatError!Dir.Stat {
    const s = fromUserdata(userdata);
    const E = Dir.StatError;
    try s.enter(E);
    const ino = s.dirInode(dir) catch |err| return vfsError(E, err);
    return s.makeStat(ino);
}

const dirStatFile = expecting(dirStatFileRaw);
fn dirStatFileRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.StatFileOptions) Dir.StatFileError!File.Stat {
    const s = fromUserdata(userdata);
    const E = Dir.StatFileError;
    try s.enter(E);
    if (s.rulesAtPath(E, .stat, dir, sub_path)) |e| return e;
    // On Windows a stat by path opens the file (an `access` does not).
    // A system call's stat opens nothing, and never says busy.
    if (!s.config.emulate_syscalls) if (s.heldByAnother(E, dir, sub_path, true, options.follow_symlinks, error.FileBusy)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.secVfs(.stat, parent, sub_path);
    const ino = s.vfs.lookupEx(parent, sub_path, options.follow_symlinks) catch |err| switch (err) {
        // On macOS std reports a stat through a regular file as not
        // found (differential test, first run on real APFS).
        error.NotDir => return if (s.vfs.persona == .macos_apfs) error.FileNotFound else vfsError(E, err),
        else => return vfsError(E, err),
    };
    s.record(.stat, ino, 0, 0, sub_path);
    return s.makeStat(ino);
}

const dirAccess = expecting(dirAccessRaw);
fn dirAccessRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.AccessOptions) Dir.AccessError!void {
    const s = fromUserdata(userdata);
    const E = Dir.AccessError;
    try s.enter(E);
    if (s.rulesAtPath(E, .stat, dir, sub_path)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.secVfs(.access, parent, sub_path);
    const ino = s.vfs.lookup(parent, sub_path) catch |err| switch (err) {
        // `access` has no "not a directory": std reports a path through
        // a file as not found (differential test, `diff_fs_test.zig`).
        error.NotDir => return error.FileNotFound,
        else => return vfsError(E, err),
    };
    s.vfs.need(ino, .{ .read = options.read, .write = options.write, .execute = options.execute }) catch |err| return vfsError(E, err);
}

const dirCreateFile = expecting(dirCreateFileRaw);
fn dirCreateFileRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.CreateFileOptions) File.OpenError!File {
    const s = fromUserdata(userdata);
    const E = File.OpenError;
    const want: vfs_mod.Want = s.create_want orelse .{ .read = options.read, .write = true };
    s.create_want = null;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .create, dir, sub_path)) |e| return e;
    if (s.injected(E, .open)) |e| return e;
    if (s.noSpace(E, dir, sub_path, .open)) |e| return e;
    // An exclusive create of a file that exists fails as that.
    if (!options.exclusive) if (s.heldByAnother(E, dir, sub_path, true, true, error.FileBusy)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.secPath(.create, sub_path);
    const lock_first = options.lock != .none and s.vfs.persona.locksInOpen();
    // No file is made or truncated by a create that cannot open it.
    s.vfs.handlesFree(1) catch |err| return vfsError(E, err);
    const ino = s.vfs.createFile(parent, sub_path, .{ .exclusive = options.exclusive, .truncate = options.truncate and !lock_first, .mode = modeFor(options.permissions, 0o666), .want = want }) catch |err|
        return vfsError(E, err);
    const h = s.openHandle(ino, options.read, true) catch |err| return vfsError(E, err);
    s.ruleMarkHandle(h, dir, sub_path);
    s.record(.create, h, ino, 0, sub_path);
    s.openedByTask(h);
    if (s.vfs.truncated and s.tasks[s.current].emulating == 0) s.notifyHandle(h, sysnotify.in_modify, false);
    const file = makeFile(h);
    if (options.lock != .none) try s.lockOpened(E, file, options.lock, options.lock_nonblocking);
    if (lock_first and options.truncate) {
        errdefer fileClose(userdata, &.{file});
        const opened = s.fileHandle(file) catch |err| return vfsError(E, err);
        // Now, not when the wait for the lock began.
        s.syncClock();
        s.vfs.setLength(opened.inode, 0) catch |err| return vfsError(E, err);
        s.record(.set_length, opened.inode, 0, 0, "");
    }
    return file;
}

const dirOpenFile = expecting(dirOpenFileRaw);
fn dirOpenFileRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.OpenFileOptions) File.OpenError!File {
    const s = fromUserdata(userdata);
    const E = File.OpenError;
    try s.enter(E);
    if (s.rulesAtPath(E, .open, dir, sub_path)) |e| return e;
    if (s.injected(E, .open)) |e| return e;
    // (Not following a link at the end opens the link itself, which nobody holds.)
    if (s.heldByAnother(E, dir, sub_path, true, options.follow_symlinks, error.FileBusy)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.secPath(.open, sub_path);
    s.secVfs(.open, parent, sub_path);
    const ino = s.vfs.lookup(parent, sub_path) catch |err| return vfsError(E, err);
    const is_dir = s.vfs.inodes[ino].kind == .dir;
    if (is_dir and (!options.allow_directory or options.mode != .read_only)) return vfsError(E, error.IsDir);
    if (!options.path_only) s.vfs.need(ino, .{ .read = options.mode != .write_only, .write = options.mode != .read_only }) catch |err| return vfsError(E, err);
    const h = s.openHandle(ino, options.mode != .write_only, options.mode != .read_only) catch |err|
        return vfsError(E, err);
    s.ruleMarkHandle(h, dir, sub_path);
    s.record(.open, h, ino, 0, sub_path);
    if (!options.path_only) s.openedByTask(h);
    const file = makeFile(h);
    if (options.lock != .none) try s.lockOpened(E, file, options.lock, options.lock_nonblocking);
    return file;
}

/// The lock an open asked for (`OpenFileOptions.lock`): a call of its own
/// after the open, as std makes it on Linux and Windows, which closes the
/// file if it cannot have the lock.
fn lockOpened(s: *Sim, comptime E: type, file: File, lock: File.Lock, nonblocking: bool) E!void {
    errdefer fileClose(s, &.{file});
    if (nonblocking) {
        if (!try fileTryLock(s, file, lock)) return error.WouldBlock;
    } else try fileLock(s, file, lock);
}

fn dirClose(userdata: ?*anyopaque, dirs: []const Dir) void {
    const s = fromUserdata(userdata);
    for (dirs) |d| {
        const v = handleValue(d.handle);
        if (v == vfs_mod.root_handle_value) continue;
        // A directory opened as a file can hold a lock, and a process's end
        // closes it here.
        var unlocks = false;
        if (s.vfs.handle(v)) |h| {
            unlocks = h.lock != .none and h.refs == 1;
            if (unlocks) s.secFileLock(h.inode, false);
            if (h.proc == s.currentProc()) h.proc = 0;
        } else |_| {}
        if (programOf(s.currentProc())) |slot| closedOwn(&s.procs[slot], v);
        s.record(.close, v, 1, 0, "");
        s.notifyClose(v);
        s.vfs.closeHandle(v);
        if (unlocks) s.wakeBlocked(.lock);
    }
}

const dirDeleteFile = expecting(dirDeleteFileRaw);
fn dirDeleteFileRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8) Dir.DeleteFileError!void {
    const s = fromUserdata(userdata);
    const E = Dir.DeleteFileError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .delete, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    // A delete does not try again.
    if (s.heldByAnother(E, dir, sub_path, false, false, error.FileBusy)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    if (s.omitsDelete(dir, sub_path, false)) return;
    s.secPath(.delete, sub_path);
    s.vfs.deleteFile(parent, sub_path) catch |err| return vfsError(E, err);
    s.record(.delete, 0, 0, 0, sub_path);
}

const dirDeleteDir = expecting(dirDeleteDirRaw);
fn dirDeleteDirRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8) Dir.DeleteDirError!void {
    const s = fromUserdata(userdata);
    const E = Dir.DeleteDirError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .delete, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.omitsDelete(dir, sub_path, true)) return;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.vfs.deleteDir(parent, sub_path) catch |err| return vfsError(E, err);
    s.record(.delete, 1, 0, 0, sub_path);
}

const dirRename = expecting(dirRenameRaw);
fn dirRenameRaw(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenameError!void {
    const s = fromUserdata(userdata);
    const E = Dir.RenameError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPaths(E, .rename, old_dir, old_sub_path, .{ new_dir, new_sub_path })) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    // A rename to a name that is not there needs room for it in the
    // directory (the source is looked up first, as Linux does).
    if (s.config.faults.no_space_ppm != 0 and s.pathNamesSomething(old_dir, old_sub_path)) {
        if (s.noSpace(E, new_dir, new_sub_path, .metadata)) |e| return e;
    }
    // The source is opened first; a held file renamed over refuses access.
    // (Only once the source is open: one that is not there fails as that.)
    if (s.heldByAnother(E, old_dir, old_sub_path, true, false, error.FileBusy)) |e| return e;
    if (s.holds.len != 0 and s.pathNamesSomething(old_dir, old_sub_path)) {
        if (s.heldByAnother(E, new_dir, new_sub_path, true, false, error.AccessDenied)) |e| return e;
    }
    const old_parent = s.dirInode(old_dir) catch |err| return vfsError(E, err);
    const new_parent = s.dirInode(new_dir) catch |err| return vfsError(E, err);
    if (s.omitsRename(old_dir, old_sub_path, new_dir, new_sub_path)) return;
    s.secPath(.rename, old_sub_path);
    s.secPath(.rename, new_sub_path);
    s.vfs.rename(old_parent, old_sub_path, new_parent, new_sub_path) catch |err| return vfsError(E, err);
    s.record(.rename, 0, 0, 0, old_sub_path);
}

// Owners and permission bits. Without `Options.permissions` a change of
// them is accepted and changes nothing: the target must exist, and the call
// is traced, so code that sets modes (private files, `+x`) runs.

fn changeMode(s: *Sim, comptime E: type, ino: vfs_mod.InodeId, permissions: File.Permissions, label: []const u8) E!void {
    if (!s.modelsPermissions()) return s.record(.chmod, ino, 0, 0, label);
    s.syncClock();
    s.vfs.changeMode(ino, modeFor(permissions, s.vfs.inodes[ino].attrs.mode | 0o200)) catch |err| return vfsError(E, err);
    s.record(.chmod, ino, s.vfs.inodes[ino].attrs.mode, 1, label);
}

fn changeOwner(s: *Sim, comptime E: type, ino: vfs_mod.InodeId, owner: ?File.Uid, group: ?File.Gid, label: []const u8) E!void {
    if (!s.modelsPermissions()) return s.record(.chmod, ino, 0, 0, label);
    s.syncClock();
    s.vfs.changeOwner(ino, idOf(owner), idOf(group)) catch |err| return vfsError(E, err);
    const a = s.vfs.inodes[ino].attrs;
    s.record(.chmod, ino, a.uid, @as(u64, 2) << 32 | a.gid, label);
}

/// A user's or group's number, on hosts that have them.
fn idOf(id: anytype) ?u32 {
    const v = id orelse return null;
    return if (@typeInfo(@TypeOf(v)) == .int) @intCast(v) else null;
}

fn dirSetPermissions(userdata: ?*anyopaque, dir: Dir, permissions: Dir.Permissions) Dir.SetPermissionsError!void {
    const s = fromUserdata(userdata);
    const E = Dir.SetPermissionsError;
    try s.enter(E);
    const ino = s.dirInode(dir) catch |err| return vfsError(E, err);
    try s.changeMode(E, ino, permissions, "");
    s.notifyAttributes(ino, vfs_mod.no_entry);
}

const dirSetFilePermissions = expecting(dirSetFilePermissionsRaw);
fn dirSetFilePermissionsRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, permissions: File.Permissions, options: Dir.SetFilePermissionsOptions) Dir.SetFilePermissionsError!void {
    const s = fromUserdata(userdata);
    const E = Dir.SetFilePermissionsError;
    try s.enter(E);
    if (s.rulesAtPath(E, .chmod, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    const follow = options.follow_symlinks or !s.modelsPermissions();
    const ino = s.vfs.lookupEx(parent, sub_path, follow) catch |err| switch (err) {
        // std has no "not a directory" here: not found, as for `access`.
        error.NotDir => return error.FileNotFound,
        else => return vfsError(E, err),
    };
    // A link has no bits of its own to change.
    if (s.vfs.inodes[ino].kind == .symlink) return vfsError(E, error.OperationUnsupported);
    const entry = s.vfs.last_entry;
    try s.changeMode(E, ino, permissions, sub_path);
    s.notifyAttributes(ino, entry);
}

fn fileSetPermissions(userdata: ?*anyopaque, file: File, permissions: File.Permissions) File.SetPermissionsError!void {
    const s = fromUserdata(userdata);
    const E = File.SetPermissionsError;
    try s.enter(E);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    try s.changeMode(E, h.inode, permissions, "");
    s.notifyHandle(handleValue(file.handle), sysnotify.in_attrib, false);
}

fn dirSetOwner(userdata: ?*anyopaque, dir: Dir, owner: ?File.Uid, group: ?File.Gid) Dir.SetOwnerError!void {
    const s = fromUserdata(userdata);
    const E = Dir.SetOwnerError;
    try s.enter(E);
    const ino = s.dirInode(dir) catch |err| return vfsError(E, err);
    try s.changeOwner(E, ino, owner, group, "");
    s.notifyAttributes(ino, vfs_mod.no_entry);
}

const dirSetFileOwner = expecting(dirSetFileOwnerRaw);
fn dirSetFileOwnerRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, owner: ?File.Uid, group: ?File.Gid, options: Dir.SetFileOwnerOptions) Dir.SetFileOwnerError!void {
    const s = fromUserdata(userdata);
    const E = Dir.SetFileOwnerError;
    try s.enter(E);
    if (s.rulesAtPath(E, .chmod, dir, sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    const ino = s.vfs.lookupEx(parent, sub_path, options.follow_symlinks) catch |err| switch (err) {
        error.NotDir => return error.FileNotFound,
        else => return vfsError(E, err),
    };
    const entry = s.vfs.last_entry;
    try s.changeOwner(E, ino, owner, group, sub_path);
    s.notifyAttributes(ino, entry);
}

fn fileSetOwner(userdata: ?*anyopaque, file: File, owner: ?File.Uid, group: ?File.Gid) File.SetOwnerError!void {
    const s = fromUserdata(userdata);
    const E = File.SetOwnerError;
    try s.enter(E);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    try s.changeOwner(E, h.inode, owner, group, "");
    s.notifyHandle(handleValue(file.handle), sysnotify.in_attrib, false);
}

/// Like `dirRename`, but fails with `error.PathAlreadyExists` instead of
/// replacing an existing destination.
const dirRenamePreserve = expecting(dirRenamePreserveRaw);
fn dirRenamePreserveRaw(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8) Dir.RenamePreserveError!void {
    const s = fromUserdata(userdata);
    const E = Dir.RenamePreserveError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPaths(E, .rename, old_dir, old_sub_path, .{ new_dir, new_sub_path })) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    // A rename to a name that is not there needs room for it in the
    // directory (the source is looked up first, as Linux does).
    if (s.config.faults.no_space_ppm != 0 and s.pathNamesSomething(old_dir, old_sub_path)) {
        if (s.noSpace(E, new_dir, new_sub_path, .metadata)) |e| return e;
    }
    if (s.heldByAnother(E, old_dir, old_sub_path, true, false, error.FileBusy)) |e| return e;
    const old_parent = s.dirInode(old_dir) catch |err| return vfsError(E, err);
    const new_parent = s.dirInode(new_dir) catch |err| return vfsError(E, err);
    // The source is looked up first, as Linux does.
    _ = s.vfs.lookupEx(old_parent, old_sub_path, false) catch |err| return vfsError(E, err);
    if (s.vfs.lookupEx(new_parent, new_sub_path, false)) |_| {
        return error.PathAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return vfsError(E, err),
    }
    if (s.omitsRename(old_dir, old_sub_path, new_dir, new_sub_path)) return;
    s.vfs.rename(old_parent, old_sub_path, new_parent, new_sub_path) catch |err| return vfsError(E, err);
    s.record(.rename, 1, 0, 0, old_sub_path);
}

/// `Dir.createFileAtomic`: a named temporary file (16 hex digits) in the
/// destination's directory, materialized later by `File.Atomic.replace`
/// (a rename) or `File.Atomic.link` (`dirRenamePreserve`). There are no
/// unnamed files (`O_TMPFILE`) in the simulation, so a crash before the
/// rename leaves the temporary file behind, as on systems without them.
const dirCreateFileAtomic = expecting(dirCreateFileAtomicRaw);
fn dirCreateFileAtomicRaw(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, options: Dir.CreateFileAtomicOptions) Dir.CreateFileAtomicError!File.Atomic {
    const s = fromUserdata(userdata);
    const E = Dir.CreateFileAtomicError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .create, dir, sub_path)) |e| return e;
    if (s.injected(E, .open)) |e| return e;
    if (s.noSpace(E, dir, null, .open)) |e| return e;
    const base = std.fs.path.basename(sub_path);
    const parent_path = sub_path[0 .. sub_path.len - base.len];
    var parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    var target_dir = dir;
    var close_dir = false;
    // Nothing is made by a create that cannot open what it makes.
    s.vfs.handlesFree(if (parent_path.len > 0) 2 else 1) catch |err| return vfsError(E, err);
    if (parent_path.len > 0) {
        const trimmed = std.mem.trimEnd(u8, parent_path, "/\\");
        parent = if (options.make_path)
            (s.vfs.makePath(parent, trimmed) catch |err| return vfsError(E, err)).inode
        else
            s.vfs.lookup(parent, trimmed) catch |err| return vfsError(E, err);
        if (s.vfs.inodes[parent].kind != .dir) return vfsError(E, error.NotDir);
        const dh = s.openHandle(parent, true, false) catch |err| return vfsError(E, err);
        s.ruleMarkHandle(dh, dir, trimmed);
        target_dir = .{ .handle = toHandle(dh) };
        close_dir = true;
    }
    errdefer if (close_dir) s.vfs.closeHandle(handleValue(target_dir.handle));
    var name_value = s.decider.next(.random);
    while (true) : (name_value +%= 1) {
        const name = std.fmt.hex(name_value);
        const ino = s.vfs.createFile(parent, &name, .{ .exclusive = true, .truncate = false, .mode = modeFor(options.permissions, 0o666) }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return vfsError(E, err),
        };
        const h = s.openHandle(ino, true, true) catch |err| return vfsError(E, err);
        s.ruleMarkHandle(h, dir, sub_path);
        s.record(.create, h, ino, 0, &name);
        s.openedByTask(h);
        return .{
            .file = makeFile(h),
            .file_basename_hex = name_value,
            .file_open = true,
            .file_exists = true,
            .dir = target_dir,
            .close_dir_on_deinit = close_dir,
            .dest_sub_path = base,
        };
    }
}

// --- files -----------------------------------------------------------------

fn fileStat(userdata: ?*anyopaque, file: File) File.StatError!File.Stat {
    const s = fromUserdata(userdata);
    const E = File.StatError;
    try s.enter(E);
    if (isPipe(file)) {
        const v = handleValue(file.handle);
        if (pipe_mod.numberOf(v)) |n| {
            if (sysemu.inodeOfNumber(s, n)) |inode| return s.makeStat(inode);
        } else if (v != pipe_mod.null_value and s.pipes.decode(v) == null) return vfsError(E, error.InvalidHandle);
        const t: Io.Timestamp = .{ .nanoseconds = @as(i96, s.config.epoch_offset_ns) + @as(i96, s.now_ns) };
        return .{
            .inode = intOrVoid(File.INode, 0),
            .nlink = intOrVoid(File.NLink, 1),
            .size = 0,
            .permissions = .default_file,
            .kind = .named_pipe,
            .atime = null,
            .mtime = t,
            .ctime = t,
            .block_size = vfs_mod.page_bytes,
        };
    }
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    return s.makeStat(h.inode);
}

fn fileLength(userdata: ?*anyopaque, file: File) File.LengthError!u64 {
    const s = fromUserdata(userdata);
    const E = File.LengthError;
    try s.enter(E);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    return s.vfs.inodes[h.inode].cur_len_bytes;
}

fn fileClose(userdata: ?*anyopaque, files: []const File) void {
    const s = fromUserdata(userdata);
    for (files) |f| {
        const v = handleValue(f.handle);
        // A program's own close of a standard stream: its exit has
        // nothing left to close there.
        if (programOf(s.currentProc())) |slot| closedOwn(&s.procs[slot], v);
        if (pipe_mod.numberOf(v)) |n| {
            sysemu.closeStream(s, n);
            continue;
        }
        if (pipe_mod.Pipes.isPipeValue(v)) {
            s.ownPipeClose(v);
            continue;
        }
        if (s.fileHandle(f)) |h| {
            if (h.proc == s.currentProc()) h.proc = 0;
            if (h.lock != .none and h.refs == 1) s.secFileLock(h.inode, false);
        } else |_| {}
        s.record(.close, v, 0, 0, "");
        s.notifyClose(v);
        s.vfs.closeHandle(v);
    }
    s.wakeBlocked(.lock);
}

/// Writes `header`, then `data[0..n-1]`, then `data[n-1]` repeated `splat`
/// times, at `offset`. Returns bytes written (possibly short).
fn writeVectors(s: *Sim, comptime E: type, ino: vfs_mod.InodeId, header: []const u8, data: []const []const u8, splat: usize, offset: u64) E!usize {
    var total: usize = header.len;
    if (data.len > 0) {
        for (data[0 .. data.len - 1]) |d| total += d.len;
        total += data[data.len - 1].len * splat;
    }
    const limit = s.shortLen(total);
    // Segment k: 0 = header, 1..data.len-1 = data[k-1], then `splat` copies of the last element.
    const segment_count: usize = if (data.len == 0) 1 else data.len + splat;
    var written: usize = 0;
    var k: usize = 0;
    while (k < segment_count and written < limit) : (k += 1) {
        const seg: []const u8 = if (k == 0) header else data[@min(k - 1, data.len - 1)];
        if (seg.len == 0) continue;
        const want = @min(seg.len, limit - written);
        s.secEgress(s.fileSink(ino), seg[0..want]);
        const n = s.vfs.write(ino, offset + written, seg[0..want]) catch |err| {
            if (written > 0) break;
            return vfsError(E, err);
        };
        written += n;
        if (n < want) break;
    }
    s.stats.disk_write_bytes += written;
    return written;
}

const fileWritePositional = expecting(fileWritePositionalRaw);
fn fileWritePositionalRaw(userdata: ?*anyopaque, file: File, header: []const u8, data: []const []const u8, splat: usize, offset: u64) File.WritePositionalError!usize {
    const s = fromUserdata(userdata);
    const E = File.WritePositionalError;
    try s.enter(E);
    // A pipe has no position: std's reader and writer then stream.
    if (isPipe(file)) return fault.castError(E, error.Unseekable);
    s.ioLatency();
    s.rulesDelayHandle(.write, file);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    if (!h.writable) return vfsError(E, error.NotOpenForWriting);
    if (s.lockViolation(file)) return fault.castError(E, error.LockViolation);
    const ino = h.inode;
    if (s.rulesFailHandle(E, .write, h)) |e| return e;
    if (s.injected(E, .write)) |e| return e;
    if (s.omits(.write, h)) return vectorsLen(header, data, splat);
    s.syncClock();
    // An appending descriptor (system-call mode) writes at the end
    // whatever offset it is given, as `pwrite` does on Linux.
    const at = if (h.append) s.vfs.inodes[ino].cur_len_bytes else offset;
    const n = try s.writeVectors(E, ino, header, data, splat, at);
    s.record(.write, ino, at, n, "");
    if (n > 0) s.notifyHandle(handleValue(file.handle), sysnotify.in_modify, true);
    return n;
}

/// Whether this run may put a page wrong or flip a bit it reads.
fn damagesDisk(s: *const Sim) bool {
    return s.config.faults.damagesDisk() or s.rules.damages;
}

/// A page a `sync` put wrong (`Sim.damaged`), and the one it was written
/// over, for the mappings of system-call mode.
pub const Damaged = struct { page: usize, onto: ?usize };

/// A file about to be synced: one of its changed pages may be put wrong
/// (`FaultOptions.disk_lost_ppm` and the two after it, `Calls.damage`).
/// The current page is changed, and the `sync` makes it durable so.
fn damageBeforeSync(s: *Sim, h: *const vfs_mod.Handle, ino: vfs_mod.InodeId) void {
    if (s.vfs.inodes[ino].kind != .file) return;
    const changed = s.vfs.changedPages(ino);
    if (changed == 0) return;
    const f = &s.config.faults;
    const on = f.damagesDisk() and s.plan.isEnabled(.disk_damage);
    const how: rules_mod.Damage = s.damageRule(.sync, h) orelse
        if (on and f.disk_lost_ppm != 0 and s.decider.chanceOf(.fault, .disk_damage, f.disk_lost_ppm)) .lost else if (on and f.disk_misplaced_ppm != 0 and s.decider.chanceOf(.fault, .disk_damage, f.disk_misplaced_ppm)) .misplaced else if (on and f.disk_flip_ppm != 0 and s.decider.chanceOf(.fault, .disk_damage, f.disk_flip_ppm)) .flipped else return;
    const page = s.vfs.changedPage(ino, @intCast(s.decider.uniform(.fault, changed)));
    const pages = s.vfs.filePages(ino);
    var onto: ?usize = null;
    // No page is free to do it with: the disk behaves.
    switch (how) {
        .lost => s.vfs.revertPage(ino, page) catch return,
        .misplaced => {
            if (pages > 1) {
                const k: usize = @intCast(s.decider.uniform(.fault, pages - 1));
                onto = if (k >= page) k + 1 else k;
                s.vfs.copyPage(ino, page, onto.?) catch return;
            }
            s.vfs.revertPage(ino, page) catch {};
        },
        .flipped => s.vfs.flipBit(ino, page, @intCast(s.decider.uniform(.fault, s.vfs.bytesInPage(ino, page) * 8))) catch return,
    }
    s.damaged = .{ .page = page, .onto = onto };
    s.record(.fault, ino, page, if (onto) |o| o else page, switch (how) {
        .lost => "disk: page lost",
        .misplaced => "disk: page misplaced",
        .flipped => "disk: bit flipped",
    });
}

/// The damage rule due for an operation on `h`, if any.
fn damageRule(s: *Sim, kind: rules_mod.Kind, h: *const vfs_mod.Handle) ?rules_mod.Damage {
    if (!s.rules.damages) return null;
    var op = s.ruleOp(kind) orelse return null;
    op.handle_bits = h.rules;
    return if (s.rules.take(op, .damage, s.ruleDraw())) |a| a.damage else null;
}

/// A read of a file about to return `n` bytes: one bit of them may be
/// wrong (`FaultOptions.read_flip_ppm`, `Calls.flip`).
fn damageRead(s: *Sim, h: *const vfs_mod.Handle, ino: vfs_mod.InodeId, data: []const []u8, n: usize) void {
    if (n == 0) return;
    const ppm = s.config.faults.read_flip_ppm;
    if (s.damageRule(.read, h) == null and
        !(ppm != 0 and s.plan.isEnabled(.disk_damage) and s.decider.chanceOf(.fault, .disk_damage, ppm))) return;
    const bit = s.decider.uniform(.fault, @as(u64, n) * 8);
    var at: usize = @intCast(bit / 8);
    for (data) |d| {
        if (at < d.len) {
            d[at] ^= @as(u8, 1) << @intCast(bit % 8);
            break;
        }
        at -= d.len;
    }
    s.record(.fault, ino, bit, n, "disk: bit flipped in a read");
}

fn readVectors(s: *Sim, ino: vfs_mod.InodeId, data: []const []u8, offset: u64) usize {
    var total: usize = 0;
    for (data) |d| total += d.len;
    const limit = s.shortLen(total);
    var done: usize = 0;
    for (data) |d| {
        if (done >= limit) break;
        const want = @min(d.len, limit - done);
        const n = s.vfs.read(ino, offset + done, d[0..want]);
        done += n;
        if (n < want) break;
    }
    s.secIngress(s.fileSink(ino), data, done);
    s.stats.disk_read_bytes += done;
    return done;
}

const fileReadPositional = expecting(fileReadPositionalRaw);
fn fileReadPositionalRaw(userdata: ?*anyopaque, file: File, data: []const []u8, offset: u64) File.ReadPositionalError!usize {
    const s = fromUserdata(userdata);
    const E = File.ReadPositionalError;
    try s.enter(E);
    // A pipe has no position: std's reader and writer then stream.
    if (isPipe(file)) return fault.castError(E, error.Unseekable);
    s.ioLatency();
    s.rulesDelayHandle(.read, file);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    if (!h.readable) return vfsError(E, error.NotOpenForReading);
    if (s.lockViolation(file)) return fault.castError(E, error.LockViolation);
    const ino = h.inode;
    if (s.vfs.inodes[ino].kind == .dir) return vfsError(E, error.IsDir);
    if (s.rulesFailHandle(E, .read, h)) |e| return e;
    if (s.injected(E, .read)) |e| return e;
    const n = s.readVectors(ino, data, offset);
    if (s.damagesDisk()) s.damageRead(h, ino, data, n);
    s.record(.read, ino, offset, n, "");
    if (n > 0) s.notifyHandle(handleValue(file.handle), sysnotify.in_access, true);
    return n;
}

fn fileSeekBy(userdata: ?*anyopaque, file: File, relative_offset: i64) File.SeekError!void {
    const s = fromUserdata(userdata);
    const E = File.SeekError;
    try s.enter(E);
    if (isPipe(file)) return fault.castError(E, error.Unseekable);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    const pos: i64 = @as(i64, @intCast(h.pos)) + relative_offset;
    if (pos < 0) return fault.castError(E, error.Unseekable);
    h.pos = @intCast(pos);
}

fn fileSeekTo(userdata: ?*anyopaque, file: File, absolute_offset: u64) File.SeekError!void {
    const s = fromUserdata(userdata);
    const E = File.SeekError;
    try s.enter(E);
    if (isPipe(file)) return fault.castError(E, error.Unseekable);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    h.pos = absolute_offset;
}

fn fileSync(userdata: ?*anyopaque, file: File) File.SyncError!void {
    return fromUserdata(userdata).syncFile(file, false);
}

/// `fdatasync`, which `std.Io` does not have: system-call mode calls it.
/// As a file's `sync` in every way but what it commits (`Vfs.dataSync`).
pub fn fileDataSync(s: *Sim, file: File) File.SyncError!void {
    return s.syncFile(file, true);
}

const syncFile = expecting(syncFileRaw);
fn syncFileRaw(s: *Sim, file: File, data_only: bool) File.SyncError!void {
    const E = File.SyncError;
    try s.enter(E);
    s.ioLatency();
    s.rulesDelayHandle(.sync, file);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    const ino = h.inode;
    if (s.rulesFailHandle(E, .sync, h)) |e| return e;
    if (s.injected(E, .sync)) |e| return e;
    if (s.omits(.sync, h)) return;
    s.syncClock();
    s.damaged = null;
    if (s.damagesDisk()) s.damageBeforeSync(h, ino);
    if (data_only) s.vfs.dataSync(ino) else s.vfs.sync(ino);
    s.stats.disk_syncs += 1;
    s.record(.sync, ino, s.vfs.journalPending(), 0, "");
}

/// The bytes a write asks for.
fn vectorsLen(header: []const u8, data: []const []const u8, splat: usize) usize {
    var n = header.len;
    for (data, 1..) |d, i| n += d.len * (if (i == data.len) splat else 1);
    return n;
}

const fileSetLength = expecting(fileSetLengthRaw);
fn fileSetLengthRaw(userdata: ?*anyopaque, file: File, length: u64) File.SetLengthError!void {
    const s = fromUserdata(userdata);
    const E = File.SetLengthError;
    try s.enter(E);
    s.rulesDelayHandle(.set_length, file);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    if (!h.writable) return vfsError(E, error.NotOpenForWriting);
    if (s.lockViolation(file)) return fault.castError(E, error.LockViolation);
    const ino = h.inode;
    if (s.rulesFailHandle(E, .set_length, h)) |e| return e;
    if (s.injected(E, .write)) |e| return e;
    if (s.omits(.set_length, h)) return;
    s.syncClock();
    s.vfs.setLength(ino, length) catch |err| return vfsError(E, err);
    s.record(.set_length, ino, length, 0, "");
    if (!h.opening) s.notifyHandle(handleValue(file.handle), sysnotify.in_modify, false);
}

const readStreaming = expecting(readStreamingRaw);
fn readStreamingRaw(s: *Sim, op: Io.Operation.FileReadStreaming) Io.Operation.FileReadStreaming.Result {
    const E = Io.Operation.FileReadStreaming.Error;
    s.maybeYield();
    s.ioLatency();
    s.rulesDelayHandle(.read, op.file);
    const h = s.fileHandle(op.file) catch |err| return vfsError(E, err);
    if (!h.readable) return vfsError(E, error.NotOpenForReading);
    if (s.lockViolation(op.file)) return fault.castError(E, error.LockViolation);
    const ino = h.inode;
    if (s.vfs.inodes[ino].kind == .dir) return vfsError(E, error.IsDir);
    if (s.rulesFailHandle(E, .read, h)) |e| return e;
    if (s.injected(E, .read)) |e| return e;
    var total: usize = 0;
    for (op.data) |d| total += d.len;
    const pos = h.pos;
    const n = s.readVectors(ino, op.data, pos);
    if (s.damagesDisk()) s.damageRead(h, ino, op.data, n);
    s.record(.read, ino, pos, n, "stream");
    if (n > 0) s.notifyHandle(handleValue(op.file.handle), sysnotify.in_access, true);
    if (n == 0 and total > 0) return error.EndOfStream;
    h.pos = pos + n;
    return n;
}

const writeStreaming = expecting(writeStreamingRaw);
fn writeStreamingRaw(s: *Sim, op: Io.Operation.FileWriteStreaming) Io.Operation.FileWriteStreaming.Result {
    const E = Io.Operation.FileWriteStreaming.Error;
    s.maybeYield();
    s.ioLatency();
    s.rulesDelayHandle(.write, op.file);
    const h = s.fileHandle(op.file) catch |err| return vfsError(E, err);
    if (!h.writable) return vfsError(E, error.NotOpenForWriting);
    if (s.lockViolation(op.file)) return fault.castError(E, error.LockViolation);
    const ino = h.inode;
    if (s.rulesFailHandle(E, .write, h)) |e| return e;
    if (s.injected(E, .write)) |e| return e;
    if (s.omits(.write, h)) {
        const n = vectorsLen(op.header, op.data, op.splat);
        h.pos += n;
        return n;
    }
    s.syncClock();
    const pos = if (h.append) s.vfs.inodes[ino].cur_len_bytes else h.pos;
    const n = try s.writeVectors(E, ino, op.header, op.data, op.splat, pos);
    h.pos = pos + n;
    s.record(.write, ino, pos, n, "stream");
    if (n > 0) s.notifyHandle(handleValue(op.file.handle), sysnotify.in_modify, true);
    return n;
}

// --- wake helpers ------------------------------------------------------------

fn wakeBlocked(s: *Sim, tag: std.meta.Tag(Block)) void {
    for (s.tasks, 0..) |*t, i| {
        if (t.state == .blocked and std.meta.activeTag(t.block) == tag) s.wake(@intCast(i));
    }
}

/// Network state changed: every task waiting on the network re-checks.
fn netWakeAll(s: *Sim) void {
    sysfd.networkChanged();
    s.wakeBlocked(.net);
}

// --- directory listing -----------------------------------------------------

/// Bytes at the start of `Dir.Reader.buffer` holding the listing order.
const dir_reader_state_bytes = 2 * @sizeOf(u32);

/// Lists entries in an order drawn per listing (real directories promise no
/// order), so code that depends on readdir order is caught.
fn dirRead(userdata: ?*anyopaque, r: *Dir.Reader, entries: []Dir.Entry) Dir.Reader.Error!usize {
    const s = fromUserdata(userdata);
    const E = Dir.Reader.Error;
    try s.enter(E);
    const dir_ino = s.dirInode(r.dir) catch |err| return vfsError(E, err);
    const slots: u32 = @intCast(s.vfs.dentrySlots());
    assert(r.buffer.len > dir_reader_state_bytes);
    const state: *[2]u32 = @ptrCast(r.buffer[0..dir_reader_state_bytes]);
    s.orderMemory(@intFromPtr(r.buffer.ptr), r.buffer.len, true);
    // A reader that has read nothing has no order yet. That is one in
    // `.reset`, and also one std made already `.reading`
    // (`Dir.iterateAssumeFirstIteration`, which `Dir.deleteTree` uses):
    // its buffer is as the caller left it. Read as an order, those bytes
    // gave a stride that could share a factor with the number of slots,
    // so some entries were never returned, the directory never looked
    // empty, and `deleteTree` went round for ever (revision 187).
    switch (r.state) {
        .finished => return 0,
        .reset, .reading => if (r.state == .reset or r.index == 0) {
            // Visit slot (offset + k * stride) mod slots for k = 0..slots-1.
            var stride: u32 = @intCast(s.decider.range(.fault, 1, slots));
            while (std.math.gcd(stride, slots) != 1) stride += 1;
            state[0] = @intCast(s.decider.uniform(.fault, slots));
            state[1] = stride;
            r.index = 0;
            r.state = .reading;
        },
    }
    var name_pos: usize = dir_reader_state_bytes;
    var n: usize = 0;
    while (r.index < slots and n < entries.len) {
        const pos = (state[0] + @as(u64, r.index) * state[1]) % slots;
        if (s.vfs.childAt(dir_ino, pos)) |c| {
            if (name_pos + c.name.len > r.buffer.len) break;
            const name = r.buffer[name_pos..][0..c.name.len];
            @memcpy(name, c.name);
            name_pos += c.name.len;
            entries[n] = .{
                .name = name,
                .kind = fileKind(c.kind),
                .inode = intOrVoid(File.INode, @as(u64, c.inode) + 1),
            };
            n += 1;
        }
        r.index += 1;
    }
    if (r.index >= slots) r.state = .finished;
    s.record(.dir_read, dir_ino, n, 0, "");
    s.notifyHandle(handleValue(r.dir.handle), sysnotify.in_access, true);
    return n;
}

// --- file locks ------------------------------------------------------------

fn toLockKind(l: File.Lock) vfs_mod.LockKind {
    return switch (l) {
        .none => .none,
        .shared => .shared,
        .exclusive => .exclusive,
    };
}

fn setLock(s: *Sim, file: File, kind: vfs_mod.LockKind) void {
    const h = s.fileHandle(file) catch return;
    const was = h.lock;
    h.lock = kind;
    s.record(.lock, handleValue(file.handle), @backingInt(kind), 0, "");
    if (@backingInt(kind) < @backingInt(was)) s.wakeBlocked(.lock);
}

fn fileLock(userdata: ?*anyopaque, file: File, lock: File.Lock) File.LockError!void {
    const s = fromUserdata(userdata);
    const E = File.LockError;
    try s.enter(E);
    const v = handleValue(file.handle);
    _ = s.fileHandle(file) catch |err| return vfsError(E, err);
    const want = toLockKind(lock);
    const first = s.fileHandle(file) catch |err| return vfsError(E, err);
    if (want != .none and s.omits(.file_lock, first)) return;
    const taking = want != .none and first.lock == .none;
    const ino = first.inode;
    if (taking) s.secFileLock(ino, true);
    errdefer if (taking) s.secFileLock(ino, false);
    while (want != .none) {
        const until = s.outerLockUntil(ino, want == .exclusive);
        if (until == null and !s.vfs.lockConflicts(v, want)) break;
        s.record(.lock, v, @backingInt(want), 1, "wait");
        s.block(.lock, if (until == std.math.maxInt(u64)) null else until, true);
        try s.cancelPoint();
        _ = s.fileHandle(file) catch |err| return vfsError(E, err);
    }
    s.setLock(file, want);
}

fn fileTryLock(userdata: ?*anyopaque, file: File, lock: File.Lock) File.LockError!bool {
    const s = fromUserdata(userdata);
    const E = File.LockError;
    try s.enter(E);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    const want = toLockKind(lock);
    if (want != .none and s.omits(.file_lock, h)) return true;
    if (want != .none and s.vfs.lockConflicts(handleValue(file.handle), want)) return false;
    if (want != .none and s.outerLockUntil(h.inode, want == .exclusive) != null) return false;
    s.setLock(file, want);
    return true;
}

fn fileUnlock(userdata: ?*anyopaque, file: File) void {
    const s = fromUserdata(userdata);
    if (s.fileHandle(file)) |h| {
        if (h.lock != .none) s.secFileLock(h.inode, false);
    } else |_| {}
    s.setLock(file, .none);
}

/// A file lock taken or dropped by the current task, for the security
/// layer's lock order (plan2.md §4.2).
fn secFileLock(s: *Sim, ino: vfs_mod.InodeId, held: bool) void {
    const a = s.sec orelse return;
    a.provider.file_lock(a.ctx, s.currentNode(), ino, held);
}

fn fileDowngradeLock(userdata: ?*anyopaque, file: File) File.DowngradeLockError!void {
    const s = fromUserdata(userdata);
    const E = File.DowngradeLockError;
    try s.enter(E);
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    if (h.lock == .exclusive) s.setLock(file, .shared);
}

/// Windows locks are mandatory: I/O through another handle fails while a
/// handle holds an exclusive lock.
fn lockViolation(s: *Sim, file: File) bool {
    if (!s.persona.mandatoryLocks()) return false;
    if (s.vfs.lockedByOther(handleValue(file.handle))) return true;
    const h = s.fileHandle(file) catch return false;
    // Through a lock of its own none is held outside.
    return s.outerLockUntil(h.inode, false) != null;
}

/// Until when a program outside the test has a lock on `ino` that is in
/// the way of one of this kind; null: none has.
pub fn outerLockUntil(s: *Sim, ino: vfs_mod.InodeId, exclusive: bool) ?u64 {
    if (s.vfs.outer_len == 0) return null;
    // Time ends it, and another task may add one.
    s.touchGlobal();
    return s.vfs.outerBlocks(ino, exclusive, s.now_ns);
}

fn anyOuterLock(s: *const Sim) bool {
    for (s.nodes) |*n| if (n.vfs.outer_len != 0) return true;
    return false;
}

/// `Env.lockedByAnother`.
pub fn lockedByAnother(s: *Sim, path: []const u8, exclusive: bool, ns: u64) (vfs_mod.Error || error{ LockedInTest, TooManyLocks })!void {
    s.touchGlobal();
    _ = try s.seedFile(path, "");
    const who = s.vfs.who;
    defer s.vfs.who = who;
    s.vfs.who = null;
    const ino = try s.vfs.lookupEx(vfs_mod.root_inode, std.mem.trimStart(u8, path, "/"), true);
    if (s.vfs.inodes[ino].kind != .file) return error.IsDir;
    for (s.vfs.handles) |*h| {
        if (h.used and h.inode == ino and h.lock != .none and (exclusive or h.lock == .exclusive)) return error.LockedInTest;
    }
    if (syscalls.supported and sysemu.anyLock(s.currentNode(), ino, exclusive)) return error.LockedInTest;
    if (ns == 0) return;
    s.vfs.outerAdd(.{ .ino = ino, .exclusive = exclusive, .until_ns = s.now_ns +| ns }, s.now_ns) orelse return error.TooManyLocks;
    s.record(.note, ino, ns, @intFromBool(exclusive), "locked by another program");
}

// --- network ---------------------------------------------------------------

const NetStack = net_mod.Stack;

/// The socket `bind` or `listen` makes for `address` on the current node.
/// `v6_only`: null for what the system does by default.
fn stackFor(s: *Sim, address: ionet.IpAddress, v6_only: ?bool) error{ AddressFamilyUnsupported, AddressUnavailable }!NetStack {
    if (address == .ip6 and !s.config.net.ipv6) return error.AddressFamilyUnsupported;
    return net_mod.Net.stackOf(s.currentNode(), address, v6_only orelse s.v6OnlyByDefault()) orelse error.AddressUnavailable;
}

/// Whether an IPv6 socket is `IPV6_V6ONLY` unless told otherwise: Windows
/// and FreeBSD have it so, Linux and macOS do not.
pub fn v6OnlyByDefault(s: *const Sim) bool {
    if (s.config.emulate_syscalls) return false; // the code is a Linux program
    return s.persona == .windows_ntfs or s.persona == .freebsd_zfs;
}

/// No host at all: `0.0.0.0` or `::`, or IPv4's as an IPv6 socket has it.
fn unspecifiedHost(address: ionet.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| std.mem.allEqual(u8, &a.bytes, 0),
        .ip6 => |a| std.mem.allEqual(u8, if (net_mod.Net.mapped(a.bytes) != null) a.bytes[12..] else &a.bytes, 0),
    };
}

/// Where a socket of `stack` on `node` sends what is for `address`.
fn destinationFrom(s: *Sim, node: NodeId, stack: NetStack, address: ionet.IpAddress) error{ AddressFamilyUnsupported, NetworkUnreachable }!net_mod.Destination {
    if (address == .ip6 and (!stack.v6 or !s.config.net.ipv6)) return error.AddressFamilyUnsupported;
    const to = s.net.destination(node, address) orelse return error.NetworkUnreachable;
    // `0.0.0.0` and `::` are the machine itself everywhere but on Windows,
    // which refuses them.
    if (s.persona == .windows_ntfs and !s.config.emulate_syscalls and unspecifiedHost(address)) return error.NetworkUnreachable;
    // From a loopback address nothing leaves the machine (Linux: `EINVAL`).
    if (to.node != node and stack.fromLoopback(to)) return error.NetworkUnreachable;
    if (!stack.v6) return to;
    // Linux: an IPv6-only socket has no way to an IPv4 address, and one
    // bound to an IPv4 address none to IPv6.
    if (!to.wire6 and stack.v6_only) return error.NetworkUnreachable;
    if (to.wire6 and !stack.takes6) return error.AddressFamilyUnsupported;
    return to;
}

/// Sleeps for one modeled one-way network latency, `from` to `to` (not
/// cancelable).
fn netDelay(s: *Sim, from: NodeId, to: NodeId) void {
    const d = s.net.drawLatency(&s.decider, s.config.net, s.now_ns, from, to);
    if (d > 0) s.sleepUntil(s.now_ns +| d, false);
}

/// The same for a packet of a handshake: the caller may be canceled while
/// it is on its way, and gives up at `deadline`.
fn handshakeDelay(s: *Sim, from: NodeId, to: NodeId, deadline: u64) error{ Canceled, Timeout }!void {
    return s.handshakeUntil(s.handshakeAt(from, to), deadline);
}

/// When it arrives.
fn handshakeAt(s: *Sim, from: NodeId, to: NodeId) u64 {
    return s.now_ns +| s.net.drawLatency(&s.decider, s.config.net, s.now_ns, from, to);
}

fn handshakeUntil(s: *Sim, at: u64, deadline: u64) error{ Canceled, Timeout }!void {
    if (at > s.now_ns) s.sleepUntil(@max(s.now_ns, @min(at, deadline)), true);
    try s.cancelPoint();
    if (at > deadline) return error.Timeout;
}

fn netFaultError(comptime E: type, f: net_mod.Fault) E {
    return switch (f) {
        .none => unreachable,
        .reset => fault.castError(E, error.ConnectionResetByPeer),
        .timed_out => fault.castError(E, error.ConnectionTimedOut),
    };
}

fn maybeInjectReset(s: *Sim, slot: u16) void {
    if (!s.plan.isEnabled(.net_reset)) return;
    if (!s.decider.chanceOf(.fault, .net_reset, s.config.faults.net_reset_ppm)) return;
    s.net.resetConnection(slot, s.now_ns, &s.decider, s.config.net);
    s.record(.net_fault, slot, 0, 0, "reset");
    s.netWakeAll();
}

fn streamSlot(s: *Sim, handle: ionet.Socket.Handle) ?u16 {
    const slot = s.net.decode(handleValue(handle)) catch return null;
    if (s.net.sockets[slot].kind != .stream) return null;
    return slot;
}

fn netListenIp(userdata: ?*anyopaque, address: *const ionet.IpAddress, options: ionet.IpAddress.ListenOptions) ionet.IpAddress.ListenError!ionet.Socket {
    return fromUserdata(userdata).listenStream(address, options, null);
}

/// `v6_only` as `stackFor`.
pub fn listenStream(s: *Sim, address: *const ionet.IpAddress, options: ionet.IpAddress.ListenOptions, v6_only: ?bool) ionet.IpAddress.ListenError!ionet.Socket {
    const E = ionet.IpAddress.ListenError;
    try s.enter(E);
    s.secCapability(.net_listen, &.{});
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (options.protocol != .tcp) return error.ProtocolUnsupportedByAddressFamily;
    const stack = try s.stackFor(address.*, v6_only);
    const node = s.currentNode();
    var here = address.*;
    if (here.getPort() == 0) here.setPort(s.net.ephemeralPort(node, false, stack) orelse return error.AddressInUse);
    const port = here.getPort();
    if (s.descriptorsFree(E, 1)) |e| return e;
    const slot = try s.net.listen(node, port, options.kernel_backlog, stack);
    s.net.sockets[slot].proc = s.opener();
    const v = s.net.encode(slot);
    s.record(.net_listen, node, port, v, "");
    return .{ .handle = toHandle(v), .address = here };
}

const netAccept = expecting(netAcceptRaw);
fn netAcceptRaw(userdata: ?*anyopaque, server: ionet.Socket.Handle, options: ionet.Server.AcceptOptions) ionet.Server.AcceptError!ionet.Socket {
    _ = options;
    const s = fromUserdata(userdata);
    const E = ionet.Server.AcceptError;
    try s.enter(E);
    const listening_port: ?u16 = if (!s.rules.names(.accept)) null else if (s.net.decode(handleValue(server))) |l| s.net.sockets[l].local_port else |_| null;
    if (s.rulesAtNet(E, .accept, null, listening_port, true)) |e| return e;
    if (s.injected(E, .accept)) |e| return e;
    // Linux takes the descriptor number before it waits for a connection,
    // and leaves the connection queued when there is none. Nothing holds
    // a number here while the task waits, so it is asked again when a
    // connection is there: what the node's other tasks opened meanwhile
    // counts, and the limit is never passed.
    if (s.descriptorsFree(E, 1)) |e| return e;
    while (true) {
        const l = s.net.decode(handleValue(server)) catch return error.SocketNotListening;
        const ls = &s.net.sockets[l];
        if (ls.kind != .listener or ls.shut_recv) return error.SocketNotListening;
        if (ls.backlog_len != 0) if (s.descriptorsFree(E, 1)) |e| return e;
        if (s.net.popBacklog(l)) |sv| {
            const ss = &s.net.sockets[sv];
            ss.proc = s.opener();
            const v = s.net.encode(sv);
            s.record(.net_accept, ss.node, ss.peer_node, v, "");
            return .{ .handle = toHandle(v), .address = net_mod.Net.name(ss.stack.v6, ss.wire6, ss.loopback, ss.peer_node, ss.peer_port) };
        }
        s.block(.net, null, true);
        try s.cancelPoint();
    }
}

fn netConnectIp(userdata: ?*anyopaque, address: *const ionet.IpAddress, options: ionet.IpAddress.ConnectOptions) ionet.IpAddress.ConnectError!ionet.Socket {
    const s = fromUserdata(userdata);
    const E = ionet.IpAddress.ConnectError;
    try s.enter(E);
    return s.connectStream(address, options, null, false);
}

/// `netConnectIp` for a non-blocking `connect` of system-call mode, whose
/// attempt is made in the call when the way is open: `options.timeout`
/// bounds the wait for the way, not the handshake.
pub fn connectNow(s: *Sim, address: *const ionet.IpAddress, options: ionet.IpAddress.ConnectOptions) ionet.IpAddress.ConnectError!ionet.Socket {
    try s.enter(ionet.IpAddress.ConnectError);
    return s.connectStream(address, options, null, true);
}

// --- stream sockets of system-call mode (`sysnet.zig`) ---------------------
//
// A kernel's stream socket has a state `std.Io` does not: bound to a port
// before `listen` or `connect`. These give it to system-call mode.

/// Stops a listener in place, keeping its port reserved (system-call mode:
/// Linux's `shutdown(SHUT_RD)` of a listener). Waiting connections are
/// reset and a waiting `accept` fails.
pub fn unlisten(s: *Sim, handle: ionet.Socket.Handle) void {
    const slot = s.net.decode(handleValue(handle)) catch return;
    if (s.net.sockets[slot].kind != .listener) return;
    s.net.unlisten(slot, s.now_ns, &s.decider, s.config.net);
    s.touchGlobal();
    s.netWakeAll();
}

// --- threads of system-call mode (`systhread.zig`) ----------------------------

/// A task for a thread the code under test started with `clone`. It is on
/// the parent's node and ends by `exitThread`.
pub fn spawnThread(s: *Sim, start: *const fn (context: *const anyopaque) void, context: []const u8) ?TaskId {
    return s.spawn(.{ .daemon = start }, context, null, 0);
}

/// The current task, a thread, has exited: it never runs again. `clear`
/// is the word the kernel zeroes and wakes for whoever joins the thread
/// (`CLONE_CHILD_CLEARTID`). The wake and the end are one step: a joiner
/// that ran between them would find the thread's task still there.
pub fn exitThread(s: *Sim, clear: ?*u32) noreturn {
    if (clear) |word| {
        @atomicStore(u32, word, 0, .seq_cst);
        var woken: u32 = 0;
        for (s.tasks, 0..) |*t, i| {
            if (t.state == .blocked and t.block == .futex and t.block.futex == @intFromPtr(word)) {
                s.wake(@intCast(i));
                woken += 1;
            }
        }
        s.record(.futex_wake, woken, woken, 0, "");
    }
    s.finishCurrent();
}

/// `sched_yield`: another runnable task runs, if there is one.
pub fn yieldNow(s: *Sim) void {
    s.atomicFlush();
    if (s.watches_armed > 0) s.watchStep();
    if (s.runq.count > 1) s.reschedule();
}

/// A scheduling point, as any simulated operation is.
pub fn yieldPoint(s: *Sim) void {
    s.enterOrders();
    defer s.leaveOrders();
    s.maybeYield();
}

/// Wakes the tasks waiting on the network (system-call mode: a `shutdown`
/// that only sysnet records still ends a `poll` or a read).
pub fn wakeNetwork(s: *Sim) void {
    s.touchGlobal();
    s.netWakeAll();
}

/// System-call mode's `MSG_PEEK` on a connected stream: copies what has
/// arrived into `out` and leaves it to be read. Null when nothing has
/// arrived (the caller waits, or lets a read answer an end or a fault).
pub fn streamPeek(s: *Sim, handle: ionet.Socket.Handle, out: []u8) ?usize {
    const slot = s.streamSlot(handle) orelse return null;
    const n = s.net.peekStream(slot, out, s.now_ns);
    if (n == 0) return null;
    s.record(.net_read, slot, n, 0, "peek");
    return n;
}

/// System-call mode's `poll`: a connected stream's readiness.
pub fn streamReadable(s: *Sim, handle: ionet.Socket.Handle) bool {
    const slot = s.streamSlot(handle) orelse return true;
    return s.net.streamReadable(slot, s.now_ns);
}

pub fn streamWritable(s: *Sim, handle: ionet.Socket.Handle) bool {
    const slot = s.streamSlot(handle) orelse return true;
    return s.net.streamWritable(slot, s.now_ns);
}

/// A listener has a connection waiting, or was shut down.
pub fn listenerReady(s: *Sim, handle: ionet.Socket.Handle) bool {
    const slot = s.net.decode(handleValue(handle)) catch return true;
    const l = &s.net.sockets[slot];
    return l.kind != .listener or l.shut_recv or l.backlog_len > 0;
}

/// Waits until the network changes or `deadline_ns` passes (system-call
/// mode's `poll`). A wait that cannot end is a deadlock, as for any
/// blocked task.
pub fn waitNetwork(s: *Sim, deadline_ns: ?u64) Io.Cancelable!void {
    s.block(.net, deadline_ns, true);
    try s.cancelPoint();
}

/// The connected stream was reset by its peer (system-call mode: Linux
/// then counts the socket closed).
pub fn streamReset(s: *Sim, handle: ionet.Socket.Handle) bool {
    const slot = s.streamSlot(handle) orelse return false;
    return s.net.isReset(slot, s.now_ns);
}

/// System-call mode reported the stream's reset to the program itself
/// (a send's check, `SO_ERROR`): the model then ends reads and breaks
/// writes, as after any other report.
pub fn streamFaultReported(s: *Sim, handle: ionet.Socket.Handle) void {
    const slot = s.streamSlot(handle) orelse return;
    s.net.faultReported(slot);
}

/// The error Linux reports for a reset stream: `EPIPE` when the peer's FIN
/// came first (the socket was in CLOSE_WAIT), else `ECONNRESET`.
pub fn streamResetIsPipe(s: *Sim, handle: ionet.Socket.Handle) bool {
    const slot = s.streamSlot(handle) orelse return false;
    return s.net.finArrived(slot, s.now_ns);
}

/// `bind` of a stream socket: reserves the port (an ephemeral one for 0).
pub fn bindStream(s: *Sim, address: ionet.IpAddress, v6_only: ?bool) ionet.IpAddress.BindError!ionet.Socket {
    const E = ionet.IpAddress.BindError;
    try s.enter(E);
    s.secCapability(.net_listen, &.{});
    const stack = try s.stackFor(address, v6_only);
    const node = s.currentNode();
    var here = address;
    if (here.getPort() == 0) here.setPort(s.net.ephemeralPort(node, false, stack) orelse return error.AddressInUse);
    const port = here.getPort();
    if (s.descriptorsFree(E, 1)) |e| return e;
    const slot = try s.net.bindStream(node, port, stack);
    const v = s.net.encode(slot);
    s.record(.net_bind, node, port, v, "stream");
    return .{ .handle = toHandle(v), .address = here };
}

/// `listen` of a bound stream socket, on its port.
pub fn listenBound(s: *Sim, handle: ionet.Socket.Handle, backlog: u31) ionet.IpAddress.ListenError!void {
    const E = ionet.IpAddress.ListenError;
    try s.enter(E);
    const slot = s.net.decode(handleValue(handle)) catch return error.Unexpected;
    if (s.net.sockets[slot].kind != .bound) return error.Unexpected;
    s.net.listenBound(slot, backlog);
    s.record(.net_listen, s.net.sockets[slot].node, s.net.sockets[slot].local_port, handleValue(handle), "bound");
}

/// `connect` of a bound stream socket: the connection takes its port.
/// `timeout` as `ConnectOptions.timeout`: none for the model's own;
/// `in_call` as `connectNow`.
pub fn connectFrom(s: *Sim, handle: ionet.Socket.Handle, address: ionet.IpAddress, timeout: Io.Timeout, in_call: bool) ionet.IpAddress.ConnectError!ionet.Socket {
    const E = ionet.IpAddress.ConnectError;
    try s.enter(E);
    const slot = s.net.decode(handleValue(handle)) catch return error.Unexpected;
    if (s.net.sockets[slot].kind != .bound) return error.Unexpected;
    return s.connectStream(&address, .{ .mode = .stream, .timeout = timeout }, slot, in_call);
}

/// `from`: a bound socket whose port the connection takes, and whose
/// reservation it then replaces.
const connectStream = expecting(connectStreamRaw);
fn connectStreamRaw(s: *Sim, address: *const ionet.IpAddress, options: ionet.IpAddress.ConnectOptions, from: ?u16, in_call: bool) ionet.IpAddress.ConnectError!ionet.Socket {
    const E = ionet.IpAddress.ConnectError;
    // The bound socket by its handle, generation and all: it may be closed
    // and its slot reused while the SYN is out.
    const bound_value: ?u32 = if (from) |b| s.net.encode(b) else null;
    s.secCapability(.net_connect, &.{});
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (options.protocol) |p| if (p != .tcp) return error.ProtocolUnsupportedByAddressFamily;
    const stack: NetStack = if (from) |b| s.net.sockets[b].stack else .{ .v6 = address.* == .ip6, .v6_only = s.v6OnlyByDefault(), .takes6 = true };
    const src = s.currentNode();
    const a = try s.destinationFrom(src, stack, address.*);
    const dst = a.node;
    // A connect a rule or a fault ends here chose no port: none is shown
    // for it (`getsockname` in system-call mode), not an earlier one's.
    if (s.rulesAtNet(E, .connect, dst, a.port, true)) |e| {
        s.last_connect_port = 0;
        return e;
    }
    if (s.injected(E, .connect)) |e| {
        s.last_connect_port = 0;
        return e;
    }
    // A bound socket has its descriptor already.
    if (from == null) if (s.descriptorsFree(E, 1)) |e| {
        s.last_connect_port = 0;
        return e;
    };
    const deadline = s.deadlineFrom(options.timeout) orelse s.now_ns + s.config.net.connect_timeout_ns;
    s.half_made = null;
    s.record(.net_connect, src, dst, a.port, "syn");
    // The SYN and SYN-ACK need both directions; retransmits continue until
    // the link heals or the deadline passes.
    while (!s.net.reachable(src, dst, a.wire6) or !s.net.reachable(dst, src, a.wire6)) {
        if (s.now_ns >= deadline) {
            s.record(.net_connect, src, dst, a.port, "timeout");
            return error.Timeout;
        }
        s.block(.net, deadline, true);
        try s.cancelPoint();
    }
    const by = if (in_call) s.now_ns +| s.config.net.connect_timeout_ns else deadline;
    s.last_connect_port = 0;
    try s.handshakeDelay(src, dst, by); // SYN
    // A bound socket closed while the SYN was out: its port is no longer its.
    if (bound_value) |v| {
        const b = s.net.decode(v) catch return error.Canceled;
        if (b != from.? or s.net.sockets[b].kind != .bound) return error.Canceled;
    }
    const port = if (from) |b| s.net.sockets[b].local_port else s.net.ephemeralPort(src, false, .{ .takes4 = !a.wire6, .takes6 = a.wire6 }) orelse return error.AddressUnavailable;
    s.last_connect_port = port;
    const listener = s.net.findListener(a) orelse {
        try s.handshakeDelay(dst, src, by); // RST
        s.record(.net_connect, src, dst, a.port, "refused");
        return error.ConnectionRefused;
    };
    // Asked again: the node's other tasks may have opened something
    // while the SYN was out.
    if (from == null) if (s.descriptorsFree(E, 1)) |e| {
        s.last_connect_port = 0;
        return e;
    };
    const c = s.net.establish(src, port, listener, stack.v6, a.wire6) catch |err| switch (err) {
        error.ConnectionRefused => {
            try s.handshakeDelay(dst, src, by);
            s.record(.net_connect, src, dst, a.port, "backlog full");
            return error.ConnectionRefused;
        },
        error.SystemResources => return error.SystemResources,
    };
    if (from) |b| s.net.releaseBound(b) else if (s.tasks[s.current].fd_held != 0) {
        s.tasks[s.current].fd_made = true;
    }
    // Until the call returns no descriptor has it, in system-call mode
    // either: the process's exit closes it if the process is killed before.
    s.net.sockets[c].proc = s.currentProc();
    const from_loopback = stack.fromLoopback(a);
    const far = &s.net.sockets[s.net.sockets[c].peer];
    s.net.sockets[c].loopback = a.loopback;
    s.net.sockets[c].stack.at = if (from_loopback) .loopback else .own;
    far.loopback = from_loopback;
    far.stack.at = if (a.loopback) .loopback else .own;
    s.netWakeAll(); // acceptors
    const v = s.net.encode(c);
    const name = net_mod.Net.name(stack.v6, a.wire6, from_loopback, src, port);
    const at = s.handshakeAt(dst, src);
    s.handshakeUntil(at, by) catch |err| { // SYN-ACK
        // A signal ends the call, and not the connection.
        if (err == error.Canceled and s.lastCancelWasSignal()) if (s.net.decode(v)) |_| {
            s.half_made = .{ .socket = .{ .handle = toHandle(v), .address = name }, .at = at };
            return err;
        } else |_| {};
        if (s.net.decode(v)) |k| s.net.abandon(k, s.now_ns, &s.decider, s.config.net) else |_| {}
        s.netWakeAll();
        s.record(.net_connect, src, dst, a.port, "given up");
        return err;
    };
    if (s.net.decode(v)) |k| {
        s.net.sockets[k].proc = s.opener();
    } else |_| {} // the node crashed meanwhile
    s.record(.net_connect, src, dst, v, "established");
    return .{ .handle = toHandle(v), .address = name };
}

/// A connection whose `connect` a signal ended while the SYN-ACK was out,
/// which arrives at `at`.
pub const HalfMade = struct { socket: ionet.Socket, at: u64 };

/// The one of the call that just returned: the caller's to finish or to
/// close.
pub fn takeHalfMade(s: *Sim) ?HalfMade {
    defer s.half_made = null;
    return s.half_made;
}

/// Its SYN-ACK is there.
pub fn madeWhole(s: *Sim, handle: ionet.Socket.Handle) void {
    const v = handleValue(handle);
    const k = s.net.decode(v) catch return; // the node crashed meanwhile
    s.net.sockets[k].proc = s.opener();
    s.record(.net_connect, s.net.sockets[k].node, 0, v, "established");
}

fn netClose(userdata: ?*anyopaque, sockets: []const ionet.Socket) void {
    const s = fromUserdata(userdata);
    for (sockets) |sock| {
        const v = handleValue(sock.handle);
        const slot = s.net.decode(v) catch continue;
        const closing = &s.net.sockets[slot];
        if (closing.kind == .dgram) s.touchInbox(closing.node, closing.local_port) else s.touchGlobal();
        s.record(.net_close, v, 0, 0, "");
        s.net.close(slot, s.now_ns, &s.decider, s.config.net);
    }
    s.netWakeAll();
}

fn netShutdown(userdata: ?*anyopaque, handle: ionet.Socket.Handle, how: ionet.ShutdownHow) ionet.ShutdownError!void {
    const s = fromUserdata(userdata);
    const E = ionet.ShutdownError;
    try s.enter(E);
    const v = handleValue(handle);
    const slot = s.net.decode(v) catch return error.SocketUnconnected;
    const sock = &s.net.sockets[slot];
    if (how != .send) sock.shut_recv = true;
    if (how != .recv and sock.kind == .stream) s.net.shutdownSend(slot, s.now_ns, &s.decider, s.config.net);
    s.record(.net_shutdown, v, @backingInt(how), 0, "");
    s.netWakeAll();
}

fn netWriteFile(userdata: ?*anyopaque, handle: ionet.Socket.Handle, header: []const u8, file_reader: *Io.File.Reader, limit: Io.Limit) ionet.Stream.Writer.WriteFileError!usize {
    _ = userdata;
    _ = handle;
    _ = header;
    _ = file_reader;
    _ = limit;
    return error.Unimplemented; // the writer falls back to read + write
}

/// Virtual DNS: `localhost`, `node<N>`, and names added with `addHost`.
const netLookup = expecting(netLookupRaw);
fn netLookupRaw(userdata: ?*anyopaque, host: ionet.HostName, resolved: *Io.Queue(ionet.HostName.LookupResult), options: ionet.HostName.LookupOptions) ionet.HostName.LookupError!void {
    const s = fromUserdata(userdata);
    const sio = s.io();
    defer resolved.close(sio);
    try s.cancelPoint();
    s.maybeYield();
    const name = host.bytes;
    if (s.rulesAtLookup(ionet.HostName.LookupError, name)) |e| return e;
    // An address is its own answer, and nobody is asked, unless the test
    // gave it to a node as a name.
    const given = for (s.hosts[0..s.hosts_len]) |*h| {
        if (std.ascii.eqlIgnoreCase(name, h.name[0..h.name_len])) break true;
    } else false;
    if (!given) {
        if (ionet.IpAddress.parse(name, options.port)) |address| {
            if (options.family) |f| if ((f == .ip6) != (address == .ip6)) return error.UnknownHostName;
            return answerLookup(sio, resolved, host, options, address);
        } else |_| {}
    }
    const localhost = std.ascii.eqlIgnoreCase(name, "localhost");
    const found: ?NodeId = blk: {
        if (localhost) break :blk s.currentNode();
        for (s.hosts[0..s.hosts_len]) |*h| {
            if (std.ascii.eqlIgnoreCase(name, h.name[0..h.name_len])) break :blk h.node;
        }
        if (name.len > 4 and std.ascii.eqlIgnoreCase(name[0..4], "node")) {
            const n = std.fmt.parseInt(u8, name[4..], 10) catch break :blk null;
            if (n < s.nodes.len) break :blk n;
        }
        break :blk null;
    };
    const node = found orelse {
        s.record(.note, 0, 0, 0, "dns: unknown host");
        return error.UnknownHostName;
    };
    if (options.family == .ip6 and !s.config.net.ipv6) return error.NoAddressReturned;
    s.netDelay(s.currentNode(), s.currentNode()); // query
    s.netDelay(s.currentNode(), s.currentNode()); // answer
    // An address of each kind, either first: resolvers differ, and one has
    // its own order for each pair of addresses (RFC 6724).
    const six_first = s.config.net.ipv6 and s.decider.boolean(.net);
    for ([_]bool{ six_first, !six_first }) |six| {
        if (six and !s.config.net.ipv6) continue;
        if (options.family) |f| if ((f == .ip6) != six) continue;
        resolved.putOne(sio, .{ .address = net_mod.Net.name(false, six, localhost, node, options.port) }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Closed => unreachable,
        };
    }
    return answerLookup(sio, resolved, host, options, null);
}

/// The last of a lookup's answers: an address, if one is left to give, and
/// the canonical name.
fn answerLookup(sio: Io, resolved: *Io.Queue(ionet.HostName.LookupResult), host: ionet.HostName, options: ionet.HostName.LookupOptions, address: ?ionet.IpAddress) ionet.HostName.LookupError!void {
    if (address) |a| resolved.putOne(sio, .{ .address = a }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => unreachable,
    };
    const name = host.bytes;
    var canonical = host;
    if (options.canonical_name_buffer) |buf| {
        @memcpy(buf[0..name.len], name);
        canonical = .{ .bytes = buf[0..name.len] };
    }
    resolved.putOne(sio, .{ .canonical_name = canonical }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Closed => unreachable,
    };
}

// --- operations: one non-blocking step each -----------------------------------
//
// `stepOperate` tries an operation once and returns null if it would block.
// `operate` repeats the step, waiting for network events in between; the
// batch entries try every submitted operation and wait until one completes
// or the timeout passes. Only network operations ever block.

/// Waits until a network event (any socket) or `deadline`, whichever comes
/// first. Spurious wakeups are fine: callers re-check.
fn netWait(s: *Sim, deadline: ?u64) Io.Cancelable!void {
    var wake_at = s.net.nextEventAfter(s.now_ns);
    if (deadline) |d| wake_at = if (wake_at) |w| @min(w, d) else d;
    s.block(.net, wake_at, true);
    try s.cancelPoint();
}

/// Once-per-operation entry work: a scheduling point and targeted faults.
/// `single`: the operation is alone (`operate`), not one of a batch.
fn preOperate(s: *Sim, operation: Io.Operation, single: bool) ?Io.Operation.Result {
    switch (operation) {
        .net_read => |op| {
            s.maybeYield();
            const peer = if (s.rules.names(.recv)) s.streamPeer(op.socket_handle) else no_peer;
            if (s.rulesAtNet(Io.Operation.NetRead.Error, .recv, peer.node, peer.port, false)) |e| return .{ .net_read = e };
            if (s.injected(Io.Operation.NetRead.Error, .net_read)) |e| return .{ .net_read = e };
            if (single) s.ruleShortNet(.recv, peer);
        },
        .net_write => |op| {
            s.maybeYield();
            const peer = if (s.rules.names(.send)) s.streamPeer(op.socket_handle) else no_peer;
            if (s.rulesAtNet(Io.Operation.NetWrite.Error, .send, peer.node, peer.port, false)) |e| return .{ .net_write = e };
            if (s.injected(Io.Operation.NetWrite.Error, .net_write)) |e| return .{ .net_write = e };
            if (single) s.ruleShortNet(.send, peer);
        },
        .net_receive => |op| {
            s.maybeYield();
            const port: ?u16 = if (!s.rules.names(.recv)) null else if (s.dgramSlot(op.socket_handle)) |slot| s.net.sockets[slot].local_port else null;
            if (s.rulesAtNet(Io.Operation.NetReceive.Error, .recv, null, port, false)) |e| return .{ .net_receive = .{ e, 0 } };
            if (s.injected(Io.Operation.NetReceive.Error, .net_read)) |e| return .{ .net_receive = .{ e, 0 } };
        },
        .net_send => |op| {
            s.maybeYield();
            const peer = if (s.rules.names(.send)) s.datagramPeer(op.socket_handle, op.messages) else no_peer;
            if (s.rulesAtNet(Io.Operation.NetSend.Error, .send, peer.node, peer.port, false)) |e| return .{ .net_send = .{ e, 0 } };
            if (s.injected(Io.Operation.NetSend.Error, .net_write)) |e| return .{ .net_send = .{ e, 0 } };
        },
        // A pipe's scheduling point (a file's is in `readStreaming`).
        .file_read_streaming => |op| if (isPipe(op.file)) s.maybeYield(),
        .file_write_streaming => |op| if (isPipe(op.file)) s.maybeYield(),
        else => {},
    }
    return null;
}

fn stepOperate(s: *Sim, operation: Io.Operation) ?Io.Operation.Result {
    return switch (operation) {
        .file_read_streaming => |op| if (isPipe(op.file)) (if (s.pipeRead(op)) |r| .{ .file_read_streaming = r } else null) else .{ .file_read_streaming = s.readStreaming(op) },
        .file_write_streaming => |op| if (isPipe(op.file)) (if (s.pipeWrite(op)) |r| .{ .file_write_streaming = r } else null) else .{ .file_write_streaming = s.writeStreaming(op) },
        .net_read => |op| if (s.netReadStep(op)) |r| .{ .net_read = r } else null,
        .net_write => |op| if (s.netWriteStep(op)) |r| .{ .net_write = r } else null,
        .net_send => |op| .{ .net_send = s.netSendStep(op) },
        .net_receive => |op| if (s.netReceiveStep(op)) |r| .{ .net_receive = r } else null,
        .device_io_control => Io.failingOperate(s, operation) catch unreachable,
    };
}

fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    // A short rule's operation ends with this one, however it ends.
    defer s.tasks[s.current].net_short_op = null;
    const from = s.drawsSoFar();
    if (s.preOperate(operation, true)) |r| {
        s.logNetOp(operation, r, from, true);
        return r;
    }
    while (true) {
        if (s.stepOperate(operation)) |r| {
            s.expectOperation(operation, r);
            s.logNetOp(operation, r, from, true);
            return r;
        }
        try s.netWait(null);
    }
}

fn batchRun(s: *Sim, b: *Io.Batch, deadline: ?u64) (Io.Cancelable || Io.Timeout.Error)!void {
    const none: Io.Operation.OptionalIndex = .none;
    var first = true;
    while (true) {
        var progressed = false;
        var prev = none;
        var idx = b.submitted.head;
        while (idx != .none) {
            const i = idx.toIndex();
            const next = b.storage[i].submission.node.next;
            const op = b.storage[i].submission.operation;
            const pre = if (first) s.preOperate(op, false) else null;
            if (pre orelse s.stepOperate(op)) |result| {
                s.orderMemory(@intFromPtr(b), @sizeOf(Io.Batch), true);
                s.orderMemory(@intFromPtr(b.storage.ptr), b.storage.len * @sizeOf(Io.Operation.Storage), true);
                if (pre == null) s.expectOperation(op, result);
                // Its draws are among the batch's others': left out, and
                // counted as such.
                s.logNetOp(op, result, s.drawsSoFar(), false);
                // Unlink from `submitted`, append to `completed`.
                if (prev == .none) b.submitted.head = next else b.storage[prev.toIndex()].submission.node.next = next;
                if (b.submitted.tail == idx) b.submitted.tail = prev;
                b.storage[i] = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
                if (b.completed.tail == .none) {
                    b.completed.head = idx;
                } else {
                    b.storage[b.completed.tail.toIndex()].completion.node.next = idx;
                }
                b.completed.tail = idx;
                progressed = true;
            } else {
                prev = idx;
            }
            idx = next;
        }
        first = false;
        if (progressed or b.completed.head != .none or b.submitted.head == .none) return;
        if (deadline) |d| if (s.now_ns >= d) return error.Timeout;
        try s.netWait(deadline);
    }
}

fn batchAwaitAsync(userdata: ?*anyopaque, b: *Io.Batch) Io.Cancelable!void {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    s.batchRun(b, null) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.Timeout => unreachable,
    };
}

fn batchAwaitConcurrent(userdata: ?*anyopaque, b: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
    const s = fromUserdata(userdata);
    try s.cancelPoint();
    return s.batchRun(b, s.deadlineFrom(timeout));
}

/// Operations not yet complete stay on the `submitted` list (they have no
/// side effects until they complete), so there is nothing to interrupt.
fn batchCancel(userdata: ?*anyopaque, b: *Io.Batch) void {
    _ = userdata;
    _ = b;
}

fn netReadStep(s: *Sim, op: Io.Operation.NetRead) ?Io.Operation.NetRead.Result {
    const E = Io.Operation.NetRead.Error;
    var total: usize = 0;
    for (op.data) |d| total += d.len;
    const slot = s.streamSlot(op.socket_handle) orelse return error.SocketUnconnected;
    if (total > 0) s.maybeInjectReset(slot);
    // Data to read now (not an end or a reset, which move nothing).
    const halve = total > 1 and s.tasks[s.current].net_short_op != null and s.net.streamReadable(slot, s.now_ns) and s.net.sockets[slot].rx_ready > 0 and s.takeNetShort();
    const limit = if (halve) total / 2 else s.shortLen(total);
    switch (s.net.recv(slot, op.data, limit, s.now_ns)) {
        .data => |n| {
            s.secIngress(s.socketSink(.net_stream, slot, s.net.sockets[slot].peer_node), op.data, n);
            s.record(.net_read, slot, n, 0, "");
            s.netWakeAll(); // writers waiting for space
            return .{ .data_len = n };
        },
        .eof => {
            s.record(.net_read, slot, 0, 1, "eof");
            return .{ .data_len = 0 };
        },
        .fault => |f| {
            s.record(.net_fault, slot, @backingInt(f), 1, @tagName(f));
            s.net.faultReported(slot);
            return netFaultError(E, f);
        },
        .would_block => return null,
    }
}

fn netWriteStep(s: *Sim, op: Io.Operation.NetWrite) ?Io.Operation.NetWrite.Result {
    const E = Io.Operation.NetWrite.Error;
    var total: usize = op.header.len;
    if (op.data.len > 0) {
        for (op.data[0 .. op.data.len - 1]) |d| total += d.len;
        total += op.data[op.data.len - 1].len * op.splat;
    }
    if (total == 0) return 0;
    const slot = s.streamSlot(op.socket_handle) orelse return error.SocketUnconnected;
    s.maybeInjectReset(slot);
    switch (s.net.checkSend(slot, s.now_ns)) {
        .fault => |f| {
            s.record(.net_fault, slot, @backingInt(f), 2, @tagName(f));
            s.net.faultReported(slot);
            return netFaultError(E, f);
        },
        .shut_down => return error.SocketUnconnected,
        // Linux's `EPIPE`, which std reports as an unconnected socket.
        .broken_pipe => {
            s.record(.net_fault, slot, @backingInt(net_mod.Fault.reset), 2, "broken pipe");
            return error.SocketUnconnected;
        },
        .peer_gone => {
            // The bytes vanish; the peer answers with RST a round trip
            // later, after its FIN.
            const sock = &s.net.sockets[slot];
            s.net.resetFromPeer(slot, s.now_ns +| s.net.leastLatency(s.config.net, sock.node, sock.peer_node) +| s.net.leastLatency(s.config.net, sock.peer_node, sock.node));
            s.record(.net_write, slot, total, 1, "peer closed");
            return total;
        },
        .would_block => return null,
        .ready => |free| {
            const asked = if (total > 1 and s.takeNetShort()) total / 2 else s.shortLen(total);
            const limit = @min(free, asked);
            const segment_count: usize = if (op.data.len == 0) 1 else op.data.len + op.splat;
            var done: usize = 0;
            var k: usize = 0;
            while (k < segment_count and done < limit) : (k += 1) {
                const seg: []const u8 = if (k == 0) op.header else op.data[@min(k - 1, op.data.len - 1)];
                const n = @min(seg.len, limit - done);
                if (n == 0) continue;
                var bytes: []const u8 = seg[0..n];
                if (s.sec) |sa| {
                    const sink = s.socketSink(.net_stream, slot, s.net.sockets[slot].peer_node);
                    if (n <= s.sec_scratch.len and sa.provider.stream(sa.ctx, sink, bytes, s.sec_scratch)) {
                        bytes = s.sec_scratch[0..n];
                        s.record(.net_write, slot, n, 2, "byzantine");
                    }
                    s.secEgress(sink, bytes);
                }
                s.net.push(slot, bytes);
                done += n;
            }
            s.net.commit(slot, @intCast(done), false, s.now_ns, &s.decider, s.config.net);
            s.stats.net_bytes += done;
            s.stats.net_writes += 1;
            s.record(.net_write, slot, done, 0, "");
            s.netWakeAll(); // readers
            return done;
        },
    }
}

// --- datagrams ---------------------------------------------------------------

/// Datagrams that have arrived at a datagram socket and are not read
/// (system-call mode's `connect`, `sysnet.zig`).
pub fn datagramsArrived(s: *Sim, handle: ionet.Socket.Handle) u32 {
    const slot = s.dgramSlot(handle) orelse return 0;
    return s.net.datagramsArrived(slot, s.now_ns);
}

/// Whether `seg`, at a socket of `stack`, came from `from` (port 0: any).
fn datagramFrom(stack: NetStack, seg: net_mod.Segment, from: ionet.IpAddress) bool {
    var at = from;
    if (at.getPort() == 0) at.setPort(seg.src_port);
    return at.eql(&net_mod.Net.name(stack.v6, seg.wire6, seg.from_loopback, seg.src_node, seg.src_port));
}

/// Records, for the datagrams that have arrived, that the socket asked for
/// `IP_PKTINFO` (`before`) until now, when that changes.
pub fn infoChanges(s: *Sim, handle: ionet.Socket.Handle, before: bool) void {
    const slot = s.dgramSlot(handle) orelse return;
    const sock = &s.net.sockets[slot];
    for (sock.segs[0..sock.seg_len]) |*seg| {
        if (seg.deliver_at <= s.now_ns and seg.asked_info == null) seg.asked_info = before;
    }
}

/// Whether packets of IPv6, or of IPv4, reach the datagram socket.
pub fn datagramTakes(s: *Sim, handle: ionet.Socket.Handle, wire6: bool) bool {
    const slot = s.dgramSlot(handle) orelse return false;
    return s.net.sockets[slot].stack.takes(wire6);
}

/// A datagram socket on every address got one: it takes packets to that
/// one only (system-call mode's `connect`).
pub fn narrowDatagram(s: *Sim, handle: ionet.Socket.Handle, wire6: bool, loopback: bool) void {
    const slot = s.dgramSlot(handle) orelse return;
    const stack = &s.net.sockets[slot].stack;
    stack.takes4 = stack.takes4 and !wire6;
    stack.takes6 = stack.takes6 and wire6;
    stack.at = if (loopback) .loopback else .own;
}

/// It gives its address up (`local`: what it has now) or, with port 0,
/// its port too: nothing reaches it then, and what arrived stays
/// (`connect` to `AF_UNSPEC`).
pub fn loosenDatagram(s: *Sim, handle: ionet.Socket.Handle, local: ionet.IpAddress, v6_only: bool) void {
    const slot = s.dgramSlot(handle) orelse return;
    const sock = &s.net.sockets[slot];
    sock.stack = net_mod.Net.stackOf(sock.node, local, v6_only) orelse return;
    sock.stack.v6_only = v6_only;
    sock.local_port = local.getPort();
    s.record(.net_bind, sock.node, sock.local_port, handleValue(handle), "disconnected");
}

/// Gives a datagram socket that gave its port up another, or the one
/// `address` names.
pub fn rebindDatagram(s: *Sim, handle: ionet.Socket.Handle, address: ionet.IpAddress, v6_only: bool) ionet.IpAddress.BindError!ionet.IpAddress {
    try s.enter(ionet.IpAddress.BindError);
    s.secCapability(.net_listen, &.{});
    const slot = s.dgramSlot(handle) orelse return error.Unexpected;
    const node = s.net.sockets[slot].node;
    var stack = try s.stackFor(address, v6_only);
    stack.v6_only = v6_only;
    var here = address;
    if (here.getPort() == 0) here.setPort(s.net.ephemeralPort(node, true, stack) orelse return error.AddressInUse);
    if (s.net.portInUse(node, here.getPort(), true, stack)) return error.AddressInUse;
    s.net.sockets[slot].stack = stack;
    s.net.sockets[slot].local_port = here.getPort();
    s.touchInbox(node, here.getPort());
    s.record(.net_bind, node, here.getPort(), handleValue(handle), "");
    return here;
}

/// The address a connection's own end has.
pub fn streamLocal(s: *Sim, handle: ionet.Socket.Handle) ?ionet.IpAddress {
    const slot = s.streamSlot(handle) orelse return null;
    const c = &s.net.sockets[slot];
    return net_mod.Net.name(c.stack.v6, c.wire6, c.stack.at == .loopback, c.node, c.local_port);
}

/// Drops the arrived datagrams not from `from` (port 0: any port): a
/// connected socket's filter, which Linux applies on arrival. `ip4_too`:
/// those of IPv4 pass it.
pub fn dropDatagramsNotFrom(s: *Sim, handle: ionet.Socket.Handle, from: ionet.IpAddress, ip4_too: bool) void {
    const slot = s.dgramSlot(handle) orelse return;
    const sock = &s.net.sockets[slot];
    var i: usize = 0;
    while (i < sock.seg_len) {
        const seg = sock.segs[i];
        if (seg.deliver_at <= s.now_ns and !(ip4_too and !seg.wire6) and !datagramFrom(sock.stack, seg, from)) s.net.dropDatagram(slot, i) else i += 1;
    }
}

/// Of those, the ones from `from` (a connected datagram socket's peer).
pub fn datagramsArrivedFrom(s: *Sim, handle: ionet.Socket.Handle, from: ionet.IpAddress, ip4_too: bool) u32 {
    const slot = s.dgramSlot(handle) orelse return 0;
    const sock = &s.net.sockets[slot];
    var n: u32 = 0;
    for (sock.segs[0..sock.seg_len]) |seg| {
        // A peer port of 0 matches any port (Linux).
        if (seg.deliver_at <= s.now_ns and ((ip4_too and !seg.wire6) or datagramFrom(sock.stack, seg, from))) n += 1;
    }
    return n;
}

fn dgramSlot(s: *Sim, handle: ionet.Socket.Handle) ?u16 {
    const slot = s.net.decode(handleValue(handle)) catch return null;
    if (s.net.sockets[slot].kind != .dgram) return null;
    return slot;
}

fn netBindIp(userdata: ?*anyopaque, address: *const ionet.IpAddress, options: ionet.IpAddress.BindOptions) ionet.IpAddress.BindError!ionet.Socket {
    const s = fromUserdata(userdata);
    const E = ionet.IpAddress.BindError;
    try s.enter(E);
    s.secCapability(.net_listen, &.{});
    if (options.mode != .dgram) return error.SocketModeUnsupported;
    if (options.protocol) |p| if (p != .udp) return error.ProtocolUnsupportedByAddressFamily;
    const stack = try s.stackFor(address.*, options.ip6_only);
    const node = s.currentNode();
    var here = address.*;
    if (here.getPort() == 0) here.setPort(s.net.ephemeralPort(node, true, stack) orelse return error.AddressInUse);
    const port = here.getPort();
    if (s.descriptorsFree(E, 1)) |e| return e;
    const slot = try s.net.bind(node, port, stack);
    s.net.sockets[slot].proc = s.opener();
    const v = s.net.encode(slot);
    s.touchInbox(node, port);
    s.record(.net_bind, node, port, v, "");
    return .{ .handle = toHandle(v), .address = here };
}

// --- child processes (plan3.md D4) ------------------------------------------

/// Registers `name` for this run: a spawn whose `argv[0]` is `name`, or a
/// path ending in it, runs `program.start`. Registrations end with the run.
pub fn registerProgram(s: *Sim, program: Program) error{ TooManyPrograms, NameTooLong }!void {
    for (s.programs[0..s.programs_len]) |*have| {
        if (std.mem.eql(u8, have.name, program.name)) {
            have.start = program.start;
            have.answering = program.answering;
            return;
        }
    }
    if (s.programs_len == programs_max) return error.TooManyPrograms;
    if (program.name.len > program_name_bytes) return error.NameTooLong;
    // The run keeps its own copy of the name.
    const buf = &s.program_names[s.programs_len];
    @memcpy(buf[0..program.name.len], program.name);
    s.programs[s.programs_len] = .{ .name = buf[0..program.name.len], .start = program.start, .answering = program.answering };
    s.programs_len += 1;
}

/// Ends every process and pipe. A new run (`fresh`) starts the generations
/// again, so its handle values do not depend on earlier runs; a crash keeps
/// them counting, so a handle the body kept across it names nothing.
fn resetProcs(s: *Sim, fresh: bool) void {
    for (&s.procs) |*p| {
        p.used = false;
        if (fresh) p.generation = 0;
    }
    s.pipes.reset();
    if (fresh) for (&s.pipes.pipes) |*q| {
        q.generation = 0;
    };
}

fn findProgram(s: *const Sim, arg0: []const u8) ?u8 {
    const base_at = if (std.mem.lastIndexOfAny(u8, arg0, "/\\")) |i| i + 1 else 0;
    for (s.programs[0..s.programs_len], 0..) |p, i| {
        if (std.mem.eql(u8, p.name, arg0) or std.mem.eql(u8, p.name, arg0[base_at..])) return @intCast(i);
    }
    for (s.programs[0..s.programs_len], 0..) |p, i| {
        if (std.mem.eql(u8, p.name, any_program)) return @intCast(i);
    }
    return null;
}

/// The spawned program the running task belongs to, if it is still alive.
fn currentProg(s: *Sim) ?*Proc {
    const slot = s.tasks[s.current].prog;
    if (slot == no_prog) return null;
    const p = &s.procs[slot];
    return if (p.used and !p.exited and p.generation == s.tasks[s.current].prog_generation and p.node == s.tasks[s.current].node) p else null;
}

fn isPipe(file: File) bool {
    return pipe_mod.Pipes.isPipeValue(handleValue(file.handle));
}

/// Process ids: distinct from any real one a test might print, and
/// different for each use of a slot.
const proc_id_base: u32 = 0x10_0000;

fn procIdValue(slot: usize, generation: u16) u32 {
    return proc_id_base + @as(u32, generation) * procs_max + @as(u32, @intCast(slot));
}

/// The pid of program `proc` (`programOf`), as its parent has it.
pub fn programPid(s: *const Sim, proc: u8) i32 {
    const slot = proc - procs_started_max;
    return @intCast(procIdValue(slot, s.procs[slot].generation));
}

/// The process number of `child`, on its node; null when it is gone.
pub fn processOf(s: *Sim, child: *const std.process.Child) ?struct { node: NodeId, proc: u8 } {
    const slot = s.procOf(child) orelse return null;
    return .{ .node = s.procs[slot].node, .proc = programProc(slot) };
}

fn procId(v: u32) std.process.Child.Id {
    if (is_windows) return @ptrFromInt(@as(usize, v));
    if (builtin.os.tag == .wasi) return {};
    return @intCast(v);
}

/// The live process `child` names, or null (already reaped, or dropped by a
/// crash).
fn procOf(s: *Sim, child: *const std.process.Child) ?usize {
    const id = child.id orelse return null;
    const v: u32 = if (is_windows) @intCast(@intFromPtr(id)) else @intCast(id);
    if (v < proc_id_base) return null;
    const slot = (v - proc_id_base) % procs_max;
    const gen = (v - proc_id_base) / procs_max;
    const p = &s.procs[slot];
    if (!p.used or p.generation != gen) return null;
    return slot;
}

/// For a program's wrapper (root.zig): the arguments and streams of the
/// process the running task is.
pub fn procView(s: *Sim, slot: u8) ProcView {
    const p = &s.procs[slot];
    return .{
        .argv = p.argv[0..p.argc],
        .cwd = .{ .handle = toHandle(p.cwd) },
        .environ = p.env[0..p.envc],
        .stdin = makeFile(p.stdio[0]),
        .stdout = makeFile(p.stdio[1]),
        .stderr = makeFile(p.stdio[2]),
        .given = p.given[0 .. p.given_files + p.given_dirs],
        .given_files = p.given_files,
        .answer = p.answer,
    };
}

/// For a program's wrapper: the program returned (or failed, with
/// `err`). Its ends of its pipes close, as the system closes a dead
/// process's descriptors.
pub fn procExited(s: *Sim, slot: u8, code: u8, err: ?anyerror, term: ?std.process.Child.Term) void {
    const p = &s.procs[slot];
    if (err) |e| s.record(.note, p.node, @intFromError(e), code, @errorName(e));
    // The process ends with its first task, whatever others do; what it
    // left open is closed as that one finishes (`finishCurrent`).
    if (s.dropTasksOf(p.node, programProc(slot))) s.memoryKept(p.node, programProc(slot));
    if (syscalls.supported) s.endForked();
    s.closeStreams(p);
    s.procCloseCwd(p);
    p.term = term;
    p.exited = true;
}

/// The program's own hold on its standard streams, and on what else it was
/// given, ends.
fn closeStreams(s: *Sim, p: *Proc) void {
    for (p.stdio, p.holds) |v, holds| s.closeGiven(p.node, v, holds);
    for (p.given[0 .. p.given_files + p.given_dirs]) |v| s.closeGiven(p.node, v, true);
    p.stdio = @splat(pipe_mod.closed_value);
    p.given_files = 0;
    p.given_dirs = 0;
}

fn closeGiven(s: *Sim, node: NodeId, v: u32, holds: bool) void {
    if (pipe_mod.Pipes.isPipeValue(v)) {
        if (s.pipes.decode(v) != null) s.pipeClose(v);
        return;
    }
    if (!holds) return;
    // A file: its last holder's close is a close as any other.
    const vfs = &s.nodes[node].vfs;
    const h = vfs.handle(v) catch return;
    const last = h.refs == 1;
    if (last) {
        if (h.lock != .none) s.secFileLock(h.inode, false);
        s.record(.close, v, 0, 0, "");
    }
    vfs.closeHandle(v);
    if (last) s.wakeBlocked(.lock);
}

/// A second hold on an open file or pipe end, for a child. False if it is
/// neither: nothing is held.
fn giveToChild(s: *Sim, v: u32) error{SystemResources}!bool {
    if (s.pipes.decode(v)) |r| {
        s.pipes.dup(r) catch return error.SystemResources;
        return true;
    }
    if (pipe_mod.Pipes.isPipeValue(v)) return true;
    const h = s.vfs.handle(v) catch return false;
    if (h.refs == std.math.maxInt(@TypeOf(h.refs))) return error.SystemResources;
    h.refs += 1;
    return true;
}

fn procCloseCwd(s: *Sim, p: *Proc) void {
    if (p.cwd == vfs_mod.root_handle_value) return;
    // A crash since the spawn has dropped the handle already.
    if (s.vfs.handle(p.cwd)) |_| s.vfs.closeHandle(p.cwd) else |_| {}
    p.cwd = vfs_mod.root_handle_value;
}

/// The working directory a spawn asks for, as an inode. With nothing
/// said, the spawning program's own, or the root for a task that is no
/// program's.
fn spawnCwd(s: *Sim, cwd: std.process.Child.Cwd) vfs_mod.Error!vfs_mod.InodeId {
    const base: Dir = if (s.currentProg()) |p| .{ .handle = toHandle(p.cwd) } else rootDir();
    switch (cwd) {
        .inherit => return s.dirInode(base),
        .dir => |d| return s.dirInode(d),
        .path => |path| {
            const ino = try s.vfs.lookup(try s.dirInode(base), path);
            if (s.vfs.inodes[ino].kind != .dir) return error.NotDir;
            return ino;
        },
    }
}

fn pipeClose(s: *Sim, v: u32) void {
    s.record(.close, v, 0, 0, "pipe");
    const r = s.pipes.decode(v) orelse return;
    s.pipes.close(r);
    s.netWakeAll();
}

/// `pipeClose` by the program that has the end: its process no longer
/// holds it, however many children still do.
fn ownPipeClose(s: *Sim, v: u32) void {
    if (s.pipes.decode(v)) |r| {
        const holder = s.pipes.holder(r);
        if (s.pipes.nodeOf(r) == s.currentNode() and holder.* == s.currentProc()) holder.* = 0;
    }
    s.pipeClose(v);
}

/// Program `p` closed `v` itself: its exit has nothing left to close there.
fn closedOwn(p: *Proc, v: u32) void {
    if (std.mem.indexOfScalar(u32, &p.stdio, v)) |i| {
        p.stdio[i] = pipe_mod.closed_value;
        return;
    }
    const n = p.given_files + p.given_dirs;
    // Its place stays, with nothing in it.
    if (std.mem.indexOfScalar(u32, p.given[0..n], v)) |i| p.given[i] = pipe_mod.closed_value;
}

/// Closes the parent's ends of `child`'s pipes, as std's own wait does.
fn closeChildStreams(s: *Sim, child: *std.process.Child) void {
    inline for (.{ "stdin", "stdout", "stderr" }) |name| {
        if (@field(child, name)) |f| {
            s.ownPipeClose(handleValue(f.handle));
            @field(child, name) = null;
        }
    }
}

/// Runs a registered program as a task on the caller's node, after the
/// security layer has seen the command. A name nobody registered (and no
/// `any_program`) is `error.FileNotFound`, as on a system without that
/// program. The program is given its working directory (a handle of its
/// own: `SpawnOptions.cwd`, or the spawning program's, or the root) and
/// its environment (`SpawnOptions.environ_map`, or the spawning
/// program's, or none); every program sees the run's one filesystem. A
/// `.spawn` rule (revision 187) delays or fails it, matched by the
/// command.
const processSpawn = expecting(processSpawnRaw);
fn processSpawnRaw(userdata: ?*anyopaque, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child {
    const s = fromUserdata(userdata);
    const E = std.process.SpawnError;
    s.secCapability(.process_spawn, options.argv);
    if (options.argv.len == 0) return error.InvalidName;
    if (s.rulesAtPath(E, .spawn, rootDir(), options.argv[0])) |e| return e;
    const program = s.findProgram(options.argv[0]) orelse return error.FileNotFound;
    const slot = for (s.procs, 0..) |p, i| {
        if (!p.used) break i;
    } else return error.SystemResources;
    const p = &s.procs[slot];
    if (options.argv.len > proc_args_max) return error.SystemResources;
    var used: usize = 0;
    for (options.argv) |a| used += a.len;
    if (used > proc_argv_bytes) return error.SystemResources;
    const answer = try s.answerOf(program, options.argv);
    // A spawn that fails for another reason did not use it up.
    errdefer if (answer) |a| s.programs[program].answering.?.back(a);
    // The environment: the one given, or the spawning program's own.
    const parent_prog = s.currentProg();
    var env_count: usize = 0;
    var env_used: usize = 0;
    if (options.environ_map) |map| {
        var it = map.iterator();
        while (it.next()) |kv| {
            env_count += 1;
            env_used += kv.key_ptr.len + kv.value_ptr.len;
        }
    } else if (parent_prog) |pp| {
        env_count = pp.envc;
        for (pp.env[0..pp.envc]) |kv| env_used += kv[0].len + kv[1].len;
    }
    if (env_count > proc_env_max or env_used > proc_env_bytes) return error.SystemResources;
    if (env_count != 0 and !s.makeEnvs()) return error.SystemResources;
    const cwd_ino = s.spawnCwd(options.cwd) catch |err| return switch (err) {
        error.FileNotFound, error.InvalidHandle => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.AccessDenied => error.AccessDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.NameTooLong => error.NameTooLong,
        else => error.FileNotFound,
    };
    const cwd: u32 = if (cwd_ino == vfs_mod.root_inode)
        vfs_mod.root_handle_value
    else
        s.vfs.openHandle(cwd_ino, true, false) catch return error.SystemResources;

    const node = s.tasks[s.current].node;
    // The child's end, then the parent's end, of each stream.
    var child_end: [3]u32 = undefined;
    var holds: [3]bool = @splat(false);
    var parent_end: [3]?u32 = @splat(null);
    var streams = [3]std.process.SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr };
    // The ends the streams need, both of each pipe (the child is on
    // this node), against the test's limit of open files. A pipe handed
    // over is the end it was: an end counts once, however many hold it.
    var ends: u32 = 0;
    for (streams) |io_opt| switch (io_opt) {
        .pipe => ends += 2,
        else => {},
    };
    if (ends != 0) if (s.descriptorsFree(E, ends)) |e| {
        if (cwd != vfs_mod.root_handle_value) s.vfs.closeHandle(cwd);
        return e;
    };
    // A program's child has the program's streams where nothing else is
    // said. The test's own are no part of the simulation: null there.
    for (&streams, 0..) |*io_opt, i| if (io_opt.* == .inherit) {
        const own = if (parent_prog) |pp| pp.stdio[i] else pipe_mod.null_value;
        io_opt.* = if (own == pipe_mod.closed_value) .close else if (own == pipe_mod.null_value) .ignore else .{ .file = makeFile(own) };
    };
    for (streams, 0..) |io_opt, i| {
        child_end[i] = switch (io_opt) {
            .inherit, .ignore => pipe_mod.null_value,
            .close => pipe_mod.closed_value,
            // A pipe end is duplicated, as a real spawn duplicates the
            // descriptor: either side may close its own.
            .file => |f| blk: {
                const v = handleValue(f.handle);
                if (s.pipes.decode(v)) |r| s.pipes.dup(r) catch {
                    s.undoSpawnStreams(parent_end[0..i], child_end[0..i], &holds);
                    if (cwd != vfs_mod.root_handle_value) s.vfs.closeHandle(cwd);
                    return error.SystemResources;
                } else if (!isPipe(f)) if (s.vfs.handle(v)) |h| {
                    h.refs += 1; // at most three for each of `procs_max`
                    holds[i] = true;
                } else |_| {};
                break :blk v;
            },
            .pipe => blk: {
                const pipe = (s.pipes.create(node, node) catch null) orelse {
                    s.undoSpawnStreams(parent_end[0..i], child_end[0..i], &holds);
                    if (cwd != vfs_mod.root_handle_value) s.vfs.closeHandle(cwd);
                    return error.SystemResources;
                };
                // stdin: the child reads; stdout and stderr: the child writes.
                const child_reads = i == 0;
                parent_end[i] = s.pipes.encode(pipe, if (child_reads) .write else .read);
                s.pipes.holder(s.pipes.decode(parent_end[i].?).?).* = s.opener();
                break :blk s.pipes.encode(pipe, if (child_reads) .read else .write);
            },
        };
    }

    // (`p` is not the spawning program's slot: that one is in use.)
    p.* = .{ .used = true, .started = s.nextStarted(), .generation = (p.generation +% 1) & 0x0FFF, .node = node, .stdio = child_end, .holds = holds, .cwd = cwd, .parent = s.currentProc(), .answer = answer };
    var at: usize = 0;
    for (options.argv, 0..) |a, i| {
        @memcpy(p.argv_bytes[at..][0..a.len], a);
        p.argv[i] = p.argv_bytes[at..][0..a.len];
        at += a.len;
    }
    p.argc = @intCast(options.argv.len);
    at = 0;
    if (options.environ_map) |map| {
        var it = map.iterator();
        while (it.next()) |kv| {
            s.addVariable(p, &at, kv.key_ptr.*, kv.value_ptr.*);
        }
    } else if (parent_prog) |pp| {
        for (pp.env[0..pp.envc]) |kv| {
            s.addVariable(p, &at, kv[0], kv[1]);
        }
    }
    s.giveFiles(p, options) catch |err| {
        s.closeStreams(p);
        s.undoSpawnStreams(&parent_end, &.{}, &holds);
        s.procCloseCwd(p);
        p.used = false;
        return err;
    };
    const context: u8 = @intCast(slot);
    const id = s.spawn(.{ .future = s.programs[program].start }, std.mem.asBytes(&context), null, 1) orelse {
        s.closeStreams(p);
        s.undoSpawnStreams(&parent_end, &.{}, &holds);
        s.procCloseCwd(p);
        p.used = false;
        return error.SystemResources;
    };
    p.task = id;
    s.tasks[id].prog = context;
    s.tasks[id].prog_generation = p.generation;
    if (syscalls.supported) for (&p.stdio, 0..) |*v, i| if (pipe_mod.numberOf(v.*)) |n| {
        v.* = if (sysemu.handNumber(s, n, node, programProc(slot), i)) pipe_mod.number_base + @as(u32, @intCast(i)) else pipe_mod.closed_value;
    };
    // A process of its own: it outlives a parent `killProcess` kills, as on
    // Linux.
    const proc = programProc(slot);
    s.tasks[id].proc = proc;
    if (s.users.len != 0) s.users[userSlot(node, proc)] = s.users[userSlot(node, s.currentProc())];
    // What its parent ignores it ignores, as after an `exec`.
    if (s.signals_used) s.signals[userSlot(node, proc)] = .{ .ignored = s.signals[userSlot(node, s.currentProc())].ignored };
    syssignal.passOn(s, proc);
    if (syscalls.supported) sysproc.started(s, proc);
    if (options.start_suspended) {
        s.signalsOf(node, proc).stopped = true;
        s.runq.remove(id);
    }
    sysemu.processStarted();
    s.record(.spawn, id, 4, slot, "process");
    const v = procIdValue(slot, p.generation);
    const child: std.process.Child = .{
        .id = procId(v),
        .thread_handle = if (is_windows) @ptrFromInt(@as(usize, v)) else {},
        .stdin = if (parent_end[0]) |e| makeFile(e) else null,
        .stdout = if (parent_end[1]) |e| makeFile(e) else null,
        .stderr = if (parent_end[2]) |e| makeFile(e) else null,
        .request_resource_usage_statistics = false,
    };
    s.maybeYield();
    return child;
}

/// `SpawnOptions.inherit_files` and `inherit_dirs`: the child has the
/// parent's open files too, by the same handles, as it has their
/// descriptors by the same numbers on Linux.
fn giveFiles(s: *Sim, p: *Proc, options: std.process.SpawnOptions) error{SystemResources}!void {
    if (options.inherit_files.len + options.inherit_dirs.len > proc_given_max) return error.SystemResources;
    for (options.inherit_files) |f| {
        const v = handleValue(f.handle);
        p.given[p.given_files] = if (try s.giveToChild(v)) v else pipe_mod.closed_value;
        p.given_files += 1;
    }
    for (options.inherit_dirs) |d| {
        const v = handleValue(d.handle);
        // The root is everyone's: no hold on it.
        p.given[p.given_files + p.given_dirs] = if (v == vfs_mod.root_handle_value or try s.giveToChild(v)) v else pipe_mod.closed_value;
        p.given_dirs += 1;
    }
}

/// Room for the programs' environments; false without the memory.
fn makeEnvs(s: *Sim) bool {
    if (s.proc_envs.len == 0) s.proc_envs = s.gpa.alloc(ProcEnv, procs_max) catch return false;
    return true;
}

/// One more variable of `p`'s; `at` is how much of its room is used.
fn addVariable(s: *Sim, p: *Proc, at: *usize, name: []const u8, value: []const u8) void {
    const own = &s.proc_envs[(@intFromPtr(p) - @intFromPtr(&s.procs)) / @sizeOf(Proc)];
    var kv: [2][]const u8 = undefined;
    for (&kv, [2][]const u8{ name, value }) |*to, text| {
        const out = own.bytes[at.*..][0..text.len];
        @memcpy(out, text);
        at.* += text.len;
        to.* = out;
    }
    own.vars[p.envc] = kv;
    p.env = &own.vars;
    p.envc += 1;
}

/// A spawn that failed lets go of the streams it had made or duplicated.
fn undoSpawnStreams(s: *Sim, parent_end: []const ?u32, child_end: []const u32, holds: *const [3]bool) void {
    for (parent_end) |pe| if (pe) |v| s.pipes.close(s.pipes.decode(v).?);
    for (child_end, 0..) |ce, i| {
        if (s.pipes.decode(ce)) |r| s.pipes.close(r) else if (holds[i]) s.vfs.closeHandle(ce);
    }
}

/// Waits for the program to return; its exit code is the term. A process
/// that a crash dropped is `.unknown`. Cancelable while it waits; as with
/// std's own, a canceled wait still closes the parent's streams.
fn childWait(userdata: ?*anyopaque, child: *std.process.Child) std.process.Child.WaitError!std.process.Child.Term {
    const s = fromUserdata(userdata);
    defer {
        s.closeChildStreams(child);
        child.id = null;
    }
    try s.cancelPoint();
    const slot = s.procOf(child) orelse return .{ .unknown = 0 };
    const task = s.procs[slot].task;
    const t = &s.tasks[task];
    while (t.state != .finished) {
        t.awaiter = s.current;
        s.block(.{ .await_task = task }, null, true);
        s.cancelPoint() catch |err| {
            t.awaiter = null;
            s.collectOrphans();
            return err;
        };
    }
    var code: [1]u8 = undefined;
    s.awaitTask(task, &code);
    // A crash during the wait dropped the process, and its slot may be
    // another's by now.
    if (s.procOf(child) != slot) return .{ .unknown = 0 };
    const term = s.procs[slot].term;
    s.procReap(slot);
    s.record(.finish, s.procs[slot].task, 4, code[0], "process");
    return term orelse .{ .exited = code[0] };
}

/// Sends the program `TERM`, as std's does, and waits for its end: one
/// that catches the signal and goes on is waited for as long as it does. A
/// Windows persona ends it at once.
fn childKill(userdata: ?*anyopaque, child: *std.process.Child) void {
    const s = fromUserdata(userdata);
    defer {
        s.closeChildStreams(child);
        child.id = null;
    }
    const slot = s.procOf(child) orelse return;
    const task = s.procs[slot].task;
    var code: [1]u8 = undefined;
    const node = s.procs[slot].node;
    _ = signal_mod.send(s, node, programProc(slot), if (s.persona.backslashSeparator()) .KILL else .TERM);
    s.awaitTask(task, &code);
    if (s.procOf(child) != slot) return;
    s.procReap(slot);
    s.record(.finish, task, 4, code[0], "process killed");
}

/// The process is waited for: its slot is free. (A program that was
/// killed before it ran never reached `procExited`.)
fn procReap(s: *Sim, slot: usize) void {
    const p = &s.procs[slot];
    s.closeStreams(p);
    s.procCloseCwd(p);
    p.used = false;
}

/// A read of a pipe; null while it would block.
fn pipeRead(s: *Sim, op: Io.Operation.FileReadStreaming) ?Io.Operation.FileReadStreaming.Result {
    const E = Io.Operation.FileReadStreaming.Error;
    const v = handleValue(op.file.handle);
    var total: usize = 0;
    for (op.data) |d| total += d.len;
    if (v == pipe_mod.null_value) return if (total > 0) error.EndOfStream else 0;
    if (pipe_mod.numberOf(v)) |n| return if (total == 0) 0 else (sysemu.readStream(s, n, op.data) catch |err| return fault.castError(E, err)) orelse return null;
    const r = s.pipes.decode(v) orelse return vfsError(E, error.InvalidHandle);
    if (r.end != .read) return vfsError(E, error.NotOpenForReading);
    switch (s.pipes.read(r.slot, op.data)) {
        .data => |n| {
            s.record(.read, v, 0, n, "pipe");
            if (n > 0) {
                s.secSync(.acquire, s.current, seam.pipeKey(r.slot));
                s.netWakeAll();
            }
            return n;
        },
        .end => return error.EndOfStream,
        .would_block => return null,
    }
}

/// A write to a pipe; null while it is full.
fn pipeWrite(s: *Sim, op: Io.Operation.FileWriteStreaming) ?Io.Operation.FileWriteStreaming.Result {
    const E = Io.Operation.FileWriteStreaming.Error;
    const v = handleValue(op.file.handle);
    var total: usize = op.header.len;
    if (op.data.len > 0) {
        for (op.data[0 .. op.data.len - 1]) |d| total += d.len;
        total += op.data[op.data.len - 1].len * op.splat;
    }
    if (v == pipe_mod.null_value) return total;
    if (pipe_mod.numberOf(v)) |n| return if (total == 0) 0 else (sysemu.writeStream(s, n, op.header, op.data, op.splat) catch |err| return fault.castError(E, err)) orelse return null;
    const r = s.pipes.decode(v) orelse return vfsError(E, error.InvalidHandle);
    if (r.end != .write) return vfsError(E, error.NotOpenForWriting);
    if (total == 0) return 0;
    // Segment k: 0 = header, 1..data.len-1 = data[k-1], then `splat`
    // copies of the last element.
    const segments: usize = if (op.data.len == 0) 1 else op.data.len + op.splat;
    var written: usize = 0;
    var k: usize = 0;
    while (k < segments) : (k += 1) {
        const seg: []const u8 = if (k == 0) op.header else if (k < op.data.len) op.data[k - 1] else op.data[op.data.len - 1];
        if (seg.len == 0) continue;
        switch (s.pipes.write(r.slot, seg)) {
            .written => |n| {
                written += n;
                if (n < seg.len) break;
            },
            .broken => {
                if (written > 0) break;
                return error.BrokenPipe;
            },
            .would_block => break,
        }
    }
    if (written == 0) return null;
    s.record(.write, v, 0, written, "pipe");
    s.secSync(.release, s.current, seam.pipeKey(r.slot));
    s.netWakeAll();
    return written;
}

fn processReplace(userdata: ?*anyopaque, options: std.process.ReplaceOptions) std.process.ReplaceError {
    const s = fromUserdata(userdata);
    s.secCapability(.process_spawn, options.argv);
    return error.OperationUnsupported;
}

/// Datagrams never block on send. Each may be lost, duplicated or
/// corrupted (swarm class `datagram_loss`), and is dropped across a cut
/// link, when nothing is bound to the destination port, or when the
/// receive buffer is full.
fn netSendStep(s: *Sim, op: Io.Operation.NetSend) Io.Operation.NetSend.Result {
    const slot = s.dgramSlot(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 };
    const src = s.net.sockets[slot].node;
    const f = s.config.faults;
    const loss_on = s.plan.isEnabled(.datagram_loss);
    for (op.messages, 0..) |*m, i| {
        const to = s.destinationFrom(src, s.net.sockets[slot].stack, m.address.*) catch |err| return .{ err, i };
        const dst = to.node;
        s.touchInbox(dst, to.port);
        if (m.data_len > s.net.datagramCapacity()) return .{ error.MessageOversize, i };
        var payload: []const u8 = m.data_ptr[0..m.data_len];
        if (s.sec) |sa| {
            const sink = s.socketSink(.datagram, slot, dst);
            const cap = s.sec_scratch.len / 2;
            if (sa.provider.datagram(sa.ctx, sink, payload, s.sec_scratch[0..cap])) |n| {
                payload = s.sec_scratch[0..n];
                s.record(.net_send, slot, n, 0, "byzantine");
            }
            s.secEgress(sink, payload);
            if (sa.provider.replay(sa.ctx, sink, payload, s.sec_scratch[cap..])) |n| {
                // The attacker's copy: no loss decisions, so a replay that
                // was chosen is one that arrives.
                const replayed = s.sec_scratch[cap..][0..n];
                const outcome = s.net.sendDatagram(slot, to, replayed, false, false, s.now_ns, &s.decider, s.config.net, false);
                s.record(.net_send, slot, n, @backingInt(outcome), "replay");
            }
        }
        const lose = loss_on and s.decider.chanceOf(.fault, .datagram_loss, f.datagram_loss_ppm);
        const dup = loss_on and s.decider.chanceOf(.fault, .datagram_duplicate, f.datagram_duplicate_ppm);
        // Nothing is drawn when the fault is off: seeds replay as before.
        const bad = loss_on and f.datagram_corrupt_ppm != 0 and !lose and payload.len > 0 and
            s.decider.chanceOf(.fault, .datagram_corrupt, f.datagram_corrupt_ppm);
        const outcome = if (bad) s.sendCorrupted(slot, to, payload, dup) else s.net.sendDatagram(slot, to, payload, lose, dup, s.now_ns, &s.decider, s.config.net, false);
        s.stats.datagrams += 1;
        s.stats.net_bytes += m.data_len;
        s.record(.net_send, slot, m.data_len, @backingInt(outcome), @tagName(outcome));
    }
    s.netWakeAll();
    return .{ null, op.messages.len };
}

/// Sends a copy of `payload` with its bytes changed
/// (`Faults.datagram_corrupt_ppm`), and, when `dup`, the datagram as it
/// was too. Each has its own latency, so either may arrive first.
fn sendCorrupted(s: *Sim, slot: u16, to: net_mod.Destination, payload: []const u8, dup: bool) net_mod.Net.SendOutcome {
    const copy = s.corrupt_scratch[0..payload.len];
    @memcpy(copy, payload);
    const at: usize = @intCast(s.decider.range(.fault, 0, payload.len - 1));
    const kind = s.decider.uniform(.fault, 3);
    var n: usize = 1;
    switch (kind) {
        // One bit, as a link's error.
        0 => copy[at] ^= @as(u8, 1) << @intCast(s.decider.uniform(.fault, 8)),
        // One byte, or a run of up to eight, each to another value, as an
        // attacker would write.
        else => {
            n = if (kind == 1) 1 else @intCast(s.decider.range(.fault, 1, @min(8, payload.len - at)));
            for (copy[at..][0..n]) |*b| b.* ^= @intCast(s.decider.range(.fault, 1, 255));
        },
    }
    const outcome = s.net.sendDatagram(slot, to, copy, false, false, s.now_ns, &s.decider, s.config.net, false);
    // Noted only for a datagram on its way: one dropped reaches no one.
    if (outcome == .queued) s.record(.note, s.net.sockets[slot].node, at, n, if (kind == 0) "datagram corrupted: a bit" else "datagram corrupted: bytes");
    if (dup and outcome == .queued) _ = s.net.sendDatagram(slot, to, payload, false, false, s.now_ns, &s.decider, s.config.net, true);
    return outcome;
}

fn netReceiveStep(s: *Sim, op: Io.Operation.NetReceive) ?Io.Operation.NetReceive.Result {
    const slot = s.dgramSlot(op.socket_handle) orelse return .{ error.SocketUnconnected, 0 };
    // Also when nothing is there: an empty read depends on the senders.
    s.touchInbox(s.net.sockets[slot].node, s.net.sockets[slot].local_port);
    if (op.message_buffer.len == 0) return .{ null, 0 };
    var count: usize = 0;
    var used: usize = 0;
    while (count < op.message_buffer.len) {
        const out = op.data_buffer[used..];
        if (count > 0 and out.len == 0) break;
        // A look (`ReceiveFlags.peek`, and system-call mode's `MSG_PEEK`):
        // the datagram stays, and the bytes reach the security layer once,
        // when it is read.
        const dg = (if (op.flags.peek) s.net.peekDatagram(slot, out, s.now_ns) else s.net.recvDatagram(slot, out, s.now_ns)) orelse break;
        const m = &op.message_buffer[count];
        m.from = net_mod.Net.name(s.net.sockets[slot].stack.v6, dg.wire6, dg.from_loopback, dg.src_node, dg.src_port);
        m.data = out[0..dg.len];
        s.orderMemory(@intFromPtr(m), @sizeOf(Io.net.IncomingMessage), true);
        s.orderMemory(@intFromPtr(m.data.ptr), m.data.len, true);
        if (!op.flags.peek) if (s.sec) |a| a.provider.ingress(a.ctx, s.socketSink(.datagram, slot, dg.src_node), m.data);
        m.control = m.control[0..0];
        m.flags = .{ .eor = false, .trunc = dg.truncated, .ctrunc = false, .oob = false, .errqueue = false };
        s.record(.net_receive, slot, dg.len, dg.src_node, if (op.flags.peek) "peek" else "");
        used += dg.len;
        count += 1;
        // A look sees the first datagram, and only it.
        if (op.flags.peek) break;
    }
    if (count == 0) return null;
    return .{ null, count };
}

// --- links -------------------------------------------------------------------

fn fileKind(k: vfs_mod.Kind) File.Kind {
    return switch (k) {
        .dir => .directory,
        .symlink => .sym_link,
        .file, .free => .file,
    };
}

const dirHardLink = expecting(dirHardLinkRaw);
fn dirHardLinkRaw(userdata: ?*anyopaque, old_dir: Dir, old_sub_path: []const u8, new_dir: Dir, new_sub_path: []const u8, options: Dir.HardLinkOptions) Dir.HardLinkError!void {
    const s = fromUserdata(userdata);
    const E = Dir.HardLinkError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPaths(E, .link, new_dir, new_sub_path, .{ old_dir, old_sub_path })) |e| return e;
    if (s.rulesAtPaths(E, .hard_link, new_dir, new_sub_path, .{ old_dir, old_sub_path })) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, new_dir, new_sub_path, .metadata)) |e| return e;
    const old_parent = s.dirInode(old_dir) catch |err| return vfsError(E, err);
    const new_parent = s.dirInode(new_dir) catch |err| return vfsError(E, err);
    const ino = s.vfs.lookupEx(old_parent, old_sub_path, options.follow_symlinks) catch |err| return vfsError(E, err);
    s.vfs.hardLink(ino, new_parent, new_sub_path) catch |err| return vfsError(E, err);
    s.record(.fs_link, ino, 0, 0, new_sub_path);
}

const fileHardLink = expecting(fileHardLinkRaw);
fn fileHardLinkRaw(userdata: ?*anyopaque, file: File, new_dir: Dir, new_sub_path: []const u8, options: File.HardLinkOptions) File.HardLinkError!void {
    _ = options;
    const s = fromUserdata(userdata);
    const E = File.HardLinkError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .link, new_dir, new_sub_path)) |e| return e;
    if (s.rulesAtPath(E, .hard_link, new_dir, new_sub_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, new_dir, new_sub_path, .metadata)) |e| return e;
    const h = s.fileHandle(file) catch |err| return vfsError(E, err);
    const ino = h.inode;
    const new_parent = s.dirInode(new_dir) catch |err| return vfsError(E, err);
    s.vfs.hardLink(ino, new_parent, new_sub_path) catch |err| return vfsError(E, err);
    s.record(.fs_link, ino, 1, 0, new_sub_path);
}

/// What cloning a file can fail with (`tardis.cloneFile`, revision 187).
pub const CloneError = error{
    /// The two files are on different devices (`EXDEV`).
    CrossDevice,
    /// The filesystem cannot share blocks between files (`EOPNOTSUPP`).
    OperationUnsupported,
    IsDir,
    NotOpenForReading,
    NotOpenForWriting,
    /// The destination is locked through another handle (NTFS), or one of
    /// the two is not a regular file.
    AccessDenied,
    NoSpaceLeft,
    InputOutput,
    Unexpected,
} || Io.Cancelable;

/// Makes `dst` a clone of `src` (`vfs.Vfs.clone`): the operation behind
/// `tardis.cloneFile`, and behind `ioctl(FICLONE)` in system-call mode.
/// `std.Io` has no such operation, so it is no entry of the VTable.
pub const fileClone = expecting(fileCloneRaw);
fn fileCloneRaw(s: *Sim, src: File, dst: File) CloneError!void {
    const E = CloneError;
    try s.enter(E);
    s.rulesDelayHandle(.clone, dst);
    const from = s.fileHandle(src) catch |err| return vfsError(E, err);
    const to = s.fileHandle(dst) catch |err| return vfsError(E, err);
    // Linux: the two mounts and a directory first, then the access modes
    // (a destination opened for appending is refused with them), then
    // whether the filesystem can clone (`vfs_clone_file_range`).
    s.vfs.cloneCheck(from.inode, to.inode) catch |err| return vfsError(E, err);
    if (!from.readable) return error.NotOpenForReading;
    if (!to.writable or to.append) return error.NotOpenForWriting;
    if (s.lockViolation(dst)) return error.AccessDenied;
    const src_ino = from.inode;
    const dst_ino = to.inode;
    if (s.rulesFailHandle(E, .clone, to)) |e| return e;
    if (s.injected(E, .write)) |e| return e;
    s.syncClock();
    s.vfs.clone(src_ino, dst_ino) catch |err| return vfsError(E, err);
    // In the trace: a = the destination's inode, b = 2 (a clone), c = the
    // source's.
    s.record(.fs_link, dst_ino, 2, src_ino, "clone");
    s.notifyHandle(handleValue(src.handle), sysnotify.in_access, true);
    s.notifyHandle(handleValue(dst.handle), sysnotify.in_modify, true);
}

/// Makes the directory `sub_path` (made if it is not there, with its
/// parents) the root of another device (`vfs.Vfs.mountDevice`). The
/// device's number.
pub fn mountDevice(s: *Sim, sub_path: []const u8, options: vfs_mod.DeviceOptions) vfs_mod.Error!u8 {
    s.syncClock();
    const who = s.vfs.who;
    defer s.vfs.who = who;
    s.vfs.who = null; // mounted by the test, whoever its program runs as
    const made = try s.vfs.makePath(vfs_mod.root_inode, sub_path);
    const id = try s.vfs.mountDevice(made.inode, options);
    s.record(.note, id, made.inode, 0, "device mounted");
    return id;
}

/// `Env.setResourceLimits`: the limits of the calling task's node, from
/// now on.
pub fn setResourceLimits(s: *Sim, limits: vfs_mod.ResourceLimits) void {
    s.vfs.resources = limits;
    // Later operations depend on them: no step commutes with this one.
    s.touchGlobal();
    s.record(.note, limits.disk_pages orelse std.math.maxInt(u32), limits.files orelse std.math.maxInt(u32), (@as(u64, limits.open_files orelse std.math.maxInt(u32)) << 16) | @as(u64, limits.symlink_hops orelse 0xFFFF), "resource limits set");
    // Only when set: a test without them traces as before revision 235.
    if (limits.watches != null or limits.watch_events != null) s.record(.note, limits.watches orelse std.math.maxInt(u32), limits.watch_events orelse std.math.maxInt(u32), 0, "watch limits set");
}

/// `Env.seedFile`: a file the code under test finds as if it had been
/// there before the run, made outside the `Io` (no fault, rule,
/// expectation or recording sees it). False: something was there.
pub fn seedFile(s: *Sim, path: []const u8, contents: []const u8) vfs_mod.Error!bool {
    if (s.config.emulate_syscalls) {
        const p = std.mem.trimStart(u8, path, "/");
        for ([_][]const u8{ "proc/", "sys/", "dev/" }) |prefix| {
            if (std.mem.startsWith(u8, p, prefix)) @panic("tardis: in system-call mode an open under /proc, /sys or /dev is answered outside the simulated file system, so a program never sees a file seeded there (Calls.strayFile answers such an open)");
        }
    }
    s.syncClock();
    const listener = s.vfs.notify;
    s.vfs.notify = null;
    defer s.vfs.notify = listener;
    const made = try s.vfs.seed(path, contents);
    // What was seeded, so that runs that seed differently trace differently.
    s.record(.note, @intFromBool(made), std.hash.Wyhash.hash(0, path), std.hash.Wyhash.hash(1, contents), "file seeded");
    return made;
}

const dirSymLink = expecting(dirSymLinkRaw);
fn dirSymLinkRaw(userdata: ?*anyopaque, dir: Dir, target_path: []const u8, sym_link_path: []const u8, flags: Dir.SymLinkFlags) Dir.SymLinkError!void {
    _ = flags;
    const s = fromUserdata(userdata);
    const E = Dir.SymLinkError;
    try s.enter(E);
    s.syncClock();
    if (s.rulesAtPath(E, .link, dir, sym_link_path)) |e| return e;
    if (s.injected(E, .metadata)) |e| return e;
    if (s.noSpace(E, dir, sym_link_path, .metadata)) |e| return e;
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.vfs.symLink(parent, target_path, sym_link_path) catch |err| return vfsError(E, err);
    s.record(.fs_link, 0, 2, 0, sym_link_path);
}

fn dirReadLink(userdata: ?*anyopaque, dir: Dir, sub_path: []const u8, buffer: []u8) Dir.ReadLinkError!usize {
    const s = fromUserdata(userdata);
    const E = Dir.ReadLinkError;
    try s.enter(E);
    const parent = s.dirInode(dir) catch |err| return vfsError(E, err);
    s.orderMemory(@intFromPtr(buffer.ptr), buffer.len, true);
    return s.vfs.readLink(parent, sub_path, buffer) catch |err| return vfsError(E, err);
}

/// Adds a coverage feature (guided and branching exploration); no-op
/// otherwise.
pub fn cover(s: *Sim, feature: u64) void {
    if (s.coverage) |m| m.set(feature);
    if (s.reached) |r| r.note(feature, s.decider.keyed_draws, false);
}

/// The same for one the test itself names.
pub fn coverNamed(s: *Sim, feature: u64) void {
    if (s.coverage) |m| m.set(feature);
    if (s.reached) |r| r.note(feature, s.decider.keyed_draws, true);
}

/// Ends a deterministic setup phase: from here on the run draws from
/// `seed`, with a fresh swarm mask. Called by `check` between
/// `Options.setup` and the body, in the fork server child and in-process
/// alike, so both produce the same trace.
pub fn reseed(s: *Sim, seed: u64) void {
    s.seed = seed;
    s.decider.reseed(seed);
    // No run branches in setup: it is the same every time.
    if (s.reached) |r| r.begin();
    s.plan = .init(s.config.faults);
    if (s.config.swarm) s.plan.drawSwarm(&s.decider);
    for (s.nodes) |*n| n.heap.oom_ppm = if (s.plan.isEnabled(.oom)) s.config.faults.oom_ppm else 0;
    s.pctBegin();
    s.record(.note, 0, 0, 0, "reseed");
}
