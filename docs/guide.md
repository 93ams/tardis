# User guide

This guide covers the core of TARDIS: writing a test, stating what must be
true, choosing faults, and sizing a campaign. Read the
[tutorial](tutorial.md) first if you have not written a test yet.

The code blocks are excerpts. Each names the file it comes from, and that
file is compiled and run by `zig build test` or `zig build test-examples`.
The excerpts leave out imports and helpers; open the file for the whole
program. They assume:

```zig
const std = @import("std");
const tardis = @import("tardis");
const Io = std.Io;
const Env = tardis.Env;
```

Defaults and names in this guide are those of `src/root.zig`. `zig build
docs` writes the full API reference to `zig-out/docs`.

## 1. Writing a check

A test body is a function that takes an `*Env` and returns an error union.
`check` runs it many times, each run with its own seed.

```zig
pub fn check(gpa: Allocator, comptime body: fn (*Env) anyerror!void, options: Options) !void
```

From [`examples/counter.zig`](../examples/counter.zig): three tasks bump a
counter in a file, and the body states that no increment is lost.

```zig
fn scenario(env: *Env, variant: Variant) !void {
    const io = env.io;
    try write(io, env.dir, 0);
    var lock: Io.Mutex = .init;
    var failed = false;
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..tasks) |_| try group.concurrent(io, increment, .{ io, env.dir, &lock, variant, &failed });
    try group.await(io);
    try env.always("no increment is lost", !failed and try read(io, env.dir) == tasks);
}

test "counter: holding a lock across the read and the write keeps every update" {
    try tardis.check(std.testing.allocator, fixed, .{ .iterations = 200 });
}
```

The code under test (`increment`, `read`, `write`) takes an `Io` and a
`Dir` and knows nothing about TARDIS.

Every field of `Options` has a default, so `.{}` is a valid campaign: 100
iterations on the `linux_ext4` persona, one node, random exploration,
shrinking on.

A run fails when the body returns an error, and also when `check` itself
finds one of these (`tardis.Error`):

| Error | Meaning |
|---|---|
| `AssertionFailed` | an `always` was false, or an `eventually` timed out |
| `Deadlock` | every task is blocked |
| `Livelock` | an `expectProgress` bound ran out |
| `ResourceLeak` | the body returned with a task, a handle or an allocation still live (`Options.leak_check`, on by default) |
| `NonDeterministic` | a run did not repeat when run again with the same seed (`Options.determinism_check_every`, 16 by default; 0 turns it off) |
| `SometimesNeverTrue` | a `sometimes` never held in the whole campaign |
| `StraySyscall` | the code made a real system call while the trap was on |
| `WriteAfterFree` | a block freed through `env.allocator` was changed after its free (`Options.poison_freed`, on by default) |
| `SyscallModeUnsupported`, `FibersUnsupported` | the platform cannot do what was asked |

A test that expects a failure turns the report off so the log stays
quiet. Also from `examples/counter.zig`:

```zig
test "counter: read-then-write without a lock loses an update" {
    try std.testing.expectError(error.AssertionFailed, tardis.check(std.testing.allocator, buggy, .{
        .iterations = 200,
        .report = false,
    }));
}
```

### The loop form

`tardis.sim(gpa, options)` gives the iterations to a `while` loop in the
test, for a test that wants to drive them itself. From
[`src/tests/fs_test.zig`](../src/tests/fs_test.zig):

```zig
test "targeted fault injection: the Nth write fails" {
    var s = try tardis.sim(testing.allocator, .{ .iterations = 10, .personas = &.{.windows_ntfs} });
    defer s.deinit();
    while (s.step()) |env| {
        const io = env.io;
        var f = try env.dir.createFile(io, "wal.dat", .{});
        defer f.close(io);
        env.injectIoErrorAfter(.write, 1, error.NoSpaceLeft);
        try f.writePositionalAll(io, "a", 0);
        try testing.expectError(error.NoSpaceLeft, f.writePositionalAll(io, "b", 1));
        try f.writePositionalAll(io, "c", 1); // one-shot
    }
    try s.finish();
}
```

Prefer `check`. The loop form has limits that `check` does not: a
deadlock panics instead of failing the run, `expectProgress` does not
watch, system-call mode is refused, and the campaign variables of section
7 (`TARDIS_PRESET` and the others) are not read. It does read
`TARDIS_SEED`, `TARDIS_PERSONA` and `TARDIS_REPLAY`.

## 2. What `env` gives

`Env` has these fields:

| Field | What it is |
|---|---|
| `io` | a `std.Io`. Files, sockets, tasks, sleeping, clocks and random bytes all go through it |
| `dir` | the root of the simulated filesystem, a `std.Io.Dir`. It stays valid across crashes |
| `allocator` | the heap of the code under test. It is wiped at every crash and every iteration, it is checked for leaks, it can be made to fail (`faults.oom_ppm`), and it fills what is freed (below) |
| `seed`, `persona`, `iteration` | which run this is |
| `sim` | the simulator itself; tests rarely need it |

There is no separate clock or random field. Both come from `env.io`, the
way production code gets them.

**The clock.** From [`examples/lease.zig`](../examples/lease.zig):

```zig
fn now(io: Io, variant: Variant) i128 {
    // The whole difference: the time of day, or a clock that cannot be set.
    return switch (variant) {
        .buggy => Io.Clock.real.now(io).nanoseconds,
        .fixed => Io.Clock.awake.now(io).nanoseconds,
    };
}
```

Time is virtual. It moves only when every task waits (a sleep, a
timeout), never with the host's clock, so a test that sleeps for an hour
takes no real time. `env.nowNs()` is the virtual time since the run began,
and `env.advanceTimeNs(delta_ns)` sleeps the caller. The time of day
starts at `Options.epoch_offset_ns` (1,700,000,000 seconds after the
epoch) and can be stepped with `env.stepClock(node, delta_ns)`; monotonic
clocks are not affected by a step.

**Random bytes.** `env.io.random(&buf)` fills a buffer from the seed, as
in [`src/tests/determinism_test.zig`](../src/tests/determinism_test.zig).
Code under test that asks its `Io` for randomness gets the same bytes on
every replay.

**Freed memory.** A block freed through `env.allocator` is not reused
at once: it waits until 4,096 more blocks on its node have been freed,
so a use after the free does not reach some other allocation. It is
filled with `0xAA` when it is freed (`Options.poison_freed`, on by
default): code that reads it afterwards reads `0xAA` bytes, not the value
it left there, so the run goes wrong where a run in production might
not, the same way on every replay. (`0xAA` is what Zig writes for
`undefined` in Debug and ReleaseSafe, where std's `Allocator.free` and
`realloc` already write it before the block reaches the heap; in
ReleaseFast and ReleaseSmall, and for code that calls `rawFree`, only
this fill does. As a pointer it faults.) The fill is checked when the
block is reused, when its node crashes and when the run ends, and a block
found changed fails the run with `error.WriteAfterFree`, with a line
saying its length and which byte changed. A write after the free is found
only if it changes a byte from `0xAA`, and only once it is checked, not
where it was made; a write of something that differs from run to run,
such as an address, can make the run fail with `NonDeterministic`
instead. A security layer (`docs/security.md`) fills freed blocks with its
own pattern instead, and then this check is not made. In the loop form
(`tardis.sim`) a write found during the iteration shows in
`env.daemonError()`, and one found by the iteration's end fails it as
`fail` would.

**Test inputs.** `env.fuzz(T)` builds a value of type `T` from the seed:
integers (biased towards boundary values), structs, enums, optionals,
arrays and slices. Slices are freed at the end of the iteration. The
shrinker lowers these values along with the other decisions. From
[`examples/udp_retry.zig`](../examples/udp_retry.zig):

```zig
        const amount = 1 + (try env.fuzz(u8)) % 9;
```

Code that has an `Io` but no `Env` can call `tardis.fuzzInput(T, io)`
and `tardis.assertSometimes(io, name, cond)`. `tardis.isSimulated(io)`
says whether an `Io` is a simulated one.

**Child processes.** A program that shells out is tested by registering,
for the run, what each command does. `env.registerProgram(name, f)` makes
a `std.process.spawn` or `std.process.run` whose `argv[0]` is `name` (or a
path ending in it) run `f` as a process on the caller's node. `f` takes a
`*tardis.Process`, with its own `io`, `argv`, `stdin`, `stdout` and
`stderr`, and returns the exit code. From
[`src/tests/process_test.zig`](../src/tests/process_test.zig):

```zig
fn upper(p: *tardis.Process) anyerror!u8 {
    // reads p.stdin to its end, writes it upper-cased to p.stdout
}

try env.registerProgram("upper", upper);
var child = try std.process.spawn(env.io, .{ .argv = &.{"upper"}, .stdin = .pipe, .stdout = .pipe });
```

Pipes hold 64 KiB and block as real ones do, so the two classic bugs are
found as deadlocks: waiting for a child whose standard input was never
closed, and waiting before reading output larger than a pipe. A pipe end
passed to a second child (`.stdin = .{ .file = a.stdout.? }`) is
duplicated, so a pipeline works when the parent closes its copy. A child
never waited for is a leak. A command nobody registered fails with
`error.FileNotFound`; only `argv[0]` is matched.

Most commands need no function, only an answer (revision 232,
experimental). `env.answerProgram(name, answers)` gives each spawn of
`name` the first answer whose arguments fit and which is not used up:

```zig
const git = try env.answerProgram("git", &.{
    .{ .args = &.{ "rev-parse", "HEAD" }, .stdout = "1f2e3d\n" },
    .{ .args = &.{ "push", "**" }, .stderr = "rejected\n", .exit_code = 1, .times = 1 },
    .{ .args = &.{ "push", "**" } },
});
// ... the code under test
try env.always("it pushed twice", git.commands.len == 3);
```

`"*"` is any one argument and `"**"`, at the end, any number; without
`args` every command fits. `.spawn_error` makes the spawn itself fail,
`.takes_ns` makes it slow, and with `.reads_stdin` it reads its input to the
end, which is then in `git.commands[i].stdin`. A command that no answer
fits fails the run with `error.UnexpectedCommand`, also when the program
goes on without it, and the report names it. A child that calls `execve` in
system-call mode is answered too.

Since revision 187 a program is also given what its spawn said about
where and with what it runs, so code that runs a tool in a scratch
directory with a scrubbed environment (a sandbox's `execute`) can be put
under a campaign:

- `p.cwd` is the child's working directory: `SpawnOptions.cwd` (a path
  or a `Dir`), else the spawning program's own, else the root. It is a
  handle of the child's own, closed when it exits. `Dir.cwd()` stays the
  filesystem's root in every simulated task, so a program that honours
  its working directory opens through `p.cwd`. A relative path in a
  system call does start there (system-call mode, revision 220).
- `p.environ` and `p.getEnv(name)` are its environment:
  `SpawnOptions.environ_map`, else the spawning program's own, else
  empty (256 variables and 32 KiB at most).
- Setting `p.term` before returning ends the program another way than by
  an exit code (`.{ .signal = .KILL }` on POSIX, `.{ .unknown = code }`
  anywhere), which is what the parent's `wait` then returns.
- A program registered as `tardis.any_program` (`"*"`) runs every command
  no other registration names, and tells them apart by `p.argv`.
- A spawn is an operation rules reach: `env.calls().fail(.spawn, .{ .path
  = "git" }, error.AccessDenied, .{})` fails it, `.delay` delays it and
  `.expect` counts those that succeed. The pattern is matched against
  `argv[0]` as a path from the root: `"git"` matches a spawn of `git`,
  `"**/git"` one of `/usr/bin/git` too.

`process_test.zig` ends with such a campaign: the tool succeeds, fails,
crashes, hangs past its time limit and is refused at spawn, as each run
draws, and a careless `execute` (one that leaves a failed tool's scratch
directory behind and passes the parent's environment on whole) is found.
A time limit on a child is put on its output, not on its `wait`: a
canceled `wait` lets go of the child, as std's own does, and the child
can then no longer be killed.

**Signals, and what a program leaves** (revision 218, experimental). A
program is a process of its own:

- When it returns, its other tasks end and what it left open is closed: its
  files, their locks, its sockets, its ends of pipes.
- `child.kill(io)` sends `TERM`, as std's does, and waits. A program that
  said nothing ends where it is: no `defer` of it runs. One that called
  `p.catchSignal(.TERM)` gets it from `p.waitSignal()` (in a task of its own,
  if it works meanwhile) or `p.takeSignal()`, and ends when it returns; if it
  never does, the parent waits for ever, which is a deadlock here as it is a
  hang outside. So a test sees whether a program asked to end writes down
  what it has:

  ```zig
  fn counter(p: *tardis.Process) anyerror!u8 {
      p.catchSignal(.TERM);
      var n: u32 = 0;
      var work = try p.io.concurrent(count, .{ p.io, &n });
      _ = try p.waitSignal();
      work.cancel(p.io);
      // writes n down
      return 0;
  }
  ```

- `env.signalProcess(env.processOf(&child).?, sig)` sends any signal, also to
  what `env.spawnProcess` started and to a node's own process
  (`.{ .node = n, .number = 0 }`: what `spawnOn` runs there; those catch one
  with `env.catchSignal`). `.STOP` stops a process where it is and `.CONT`
  lets it go on, while the clock runs: how a program behaves that was paused
  past its lease.
- `SpawnOptions.inherit_files` and `inherit_dirs` are `p.inherited_files` and
  `p.inherited_dirs`: the parent's open files, one position for both. A
  stream left at `.inherit` is the spawning program's own; the test itself
  has none to pass on. `start_suspended` waits for a `.CONT`.

Not modelled: a handler that breaks into the program, except in system-call
mode, where `sigaction` works as on Linux (docs/threads.md);
`SpawnOptions.exe`, user and group ids, resource usage statistics, and,
for the security layer, taint carried through a pipe. A program can use a
handle of its parent's that it was not given, if it is told its value.

## 3. The oracles

An oracle is how a test says what must be true. Give each a name: the
failure report prints it.

| Oracle | Use it for | Fails with |
|---|---|---|
| `try env.always(name, cond)` | something that must hold every time it is checked | `AssertionFailed`, in that run |
| `env.sometimes(name, cond)` | something that must happen at least once in the campaign: proof that the test reaches what it claims to | `SometimesNeverTrue`, at the end of the campaign |
| `try env.eventually(name, timeout_ns, ctx, predicate)` | something that must become true after a disturbance ends | `AssertionFailed`, when the timeout passes |
| `env.expectProgress(name, bound)` with `env.progress(name)` | a system that must keep getting work done | `Livelock`, when a bound runs out |

Two more are always on and need no call: a run in which every task is
blocked fails with `Deadlock`
([`examples/deadlock.zig`](../examples/deadlock.zig)), and a body that
returns with something still open or allocated fails with `ResourceLeak`.
`env.expectNoLeaks()` runs the leak check at a point of your choosing.

When `check` reports a leak with allocations in it, it runs the failing
case once more (the shrunk one, when it shrank), recording every
allocation through `env.allocator`, and prints the ones still live at the
end, the earliest eight per node, each with its size and the stack that
made it:

```
tardis: the run again, recording each allocation:
tardis: node 0 has 1 live allocation(s) (24 bytes):
tardis: live allocation 1: 24 bytes, made at:
src/tests/leak_report_test.zig:12:41: 0x131416e in leakyHelper (root.zig)
src/tests/leak_report_test.zig:20:20: 0x131448a in leaks (root.zig)
...
```

The whole stack is recorded on Linux; elsewhere, for now, only the
function that called the allocator (where an optimized build inlined the
allocator's own call, that frame may be its caller's). Nodes with a
live daemon are left out, as the leak check leaves them out. The report
needs `Options.report`, and is not made in the loop form, nor for a leak
found by `env.expectNoLeaks()` that the body turned into another error.

### `always`

See section 1. Check it wherever the property should hold, not only at
the end. From [`examples/oom_partial.zig`](../examples/oom_partial.zig):

```zig
    for (0..24) |i| {
        // Out of memory is an answer the caller lives with.
        index.add(gpa, @intCast(i), @intCast(i * 10), variant) catch {};
        try env.always("the index's two lists are the same length", index.names.items.len == index.sizes.items.len);
    }
```

### `sometimes`

An `always` that can never fail says nothing. A `sometimes` that never
holds says the test does not reach the code it was written for. From
[`examples/never_retried.zig`](../examples/never_retried.zig):

```zig
fn scenario(env: *Env, variant: Variant) !void {
    // A save that fails is an outcome the caller handles.
    const saved = save(env.io, env.dir, variant, "remember the milk") catch null;
    env.sometimes("a save succeeds on its second try", saved == .second_try);
}
```

With `workers` above one the outcome does not depend on thread timing.

### `eventually`

It calls `predicate(ctx)` every 10 ms of virtual time until it returns
true. The predicate may do I/O, and an error from it counts as "not yet".
From [`examples/replica.zig`](../examples/replica.zig):

```zig
fn agree(c: *Cluster) !bool {
    return try readValue(c.io, c.primary) == try readValue(c.io, c.replica);
}

    // In the body, after the partition has healed:
    try env.eventually("after the partition heals, the replica catches up", 30 * std.time.ns_per_s, &cluster, agree);
```

### `expectProgress`

A livelocked run does not fail an `always`: it never ends. Arm a watch,
report progress where the system does what it is for, and the run fails
when the bound runs out. From
[`examples/livelock.zig`](../examples/livelock.zig):

```zig
    env.expectProgress("a transfer completes", .{ .within_ns = std.time.ns_per_ms });
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, transfer, .{ env, &accounts, 0, 30, 2, variant });
    try group.concurrent(io, transfer, .{ env, &accounts, 1, 20, arrives_us, variant });
    try group.await(io);
    env.progressDone("a transfer completes");
```

`transfer` calls `env.progress("a transfer completes")` when it is done.
`ProgressBound` has two limits, and at least one must be set:
`within_ns` is virtual time, and catches retries that sleep;
`within_steps` counts simulated operations and scheduling points, and
catches tasks that spin without sleeping. Choose bounds far above what
progress takes on a fair schedule. A run can hold up to eight watches.

### `promise`

`expectProgress` asks that something happen now and then. A server that
keeps answering requests but forgets one passes it. A promise is a
leads-to property, one instance per key: this request is answered within
the bound. From [`src/tests/liveness_test.zig`](../src/tests/liveness_test.zig):

```zig
        env.promise("each request is answered", id, .{ .within_ns = 50 * std.time.ns_per_ms });
        try inbox.putOne(env.io, id);
```

and where the server answers:

```zig
        env.fulfil("each request is answered", id);
```

A promise not fulfilled within its bound fails the run with
`error.Livelock`, and the report names the key. Promising a key again
starts its bound again; fulfilling one with nothing outstanding does
nothing, so the code under test can call it unconditionally. A promise
still outstanding when the run ends is not a failure, since its bound had
not run out; `env.promisesOutstanding(name)` counts them for a test that
wants none. There is no limit on how many a run makes, and when several
run out at once the report names the one whose bound ran out first.

## 4. Faults

The simulator injects faults by itself. `Options.faults` is a
`tardis.FaultOptions`; rates are in parts per million.

| Field | Default | What it does |
|---|---|---|
| `io_error_ppm` | 0 | a file operation fails with an I/O error |
| `short_io_ppm` | 200,000 | a read or write transfers fewer bytes than asked |
| `oom_ppm` | 0 | `env.allocator` returns `error.OutOfMemory` |
| `spurious_wakeup_ppm` | 50,000 | a futex wait returns without a wake |
| `io_latency_min_ns`, `io_latency_max_ns` | 1,000 and 100,000 | latency per file operation; both zero turns it off |
| `torn_writes` | true | on power loss, unsynced sectors may tear |
| `metadata_loss` | true | on power loss, uncommitted metadata operations may be lost |
| `net_reset_ppm` | 0 | a stream read or write finds its connection reset |
| `clock_drift_ppm_max` | 0 | each node's monotonic clock drifts by up to this |
| `datagram_loss_ppm` | 20,000 | a datagram is lost |
| `datagram_duplicate_ppm` | 5,000 | a datagram is delivered twice |
| `datagram_corrupt_ppm` | 0 | a datagram arrives changed: a bit flipped, a byte, or a run of up to eight bytes, at a drawn place, its length kept |
| `no_space_ppm` | 0 | a write to a file, making a file, a directory or a link whose name is not there yet, or a rename to such a name, fails with `NoSpaceLeft` (`ENOSPC`), nothing written, made or moved |
| `fd_quota_ppm` | 0 | opening or creating a file, opening a directory (`createDirPathOpen` too, once its directories are made), accepting or connecting fails with `ProcessFdQuotaExceeded` (`EMFILE`) |
| `disk_lost_ppm` | 0 | a `sync` of a file succeeds, and one of the 4 KiB pages it writes keeps what the disk held before |
| `disk_misplaced_ppm` | 0 | the same, and the page is written over another page of the file |
| `disk_flip_ppm` | 0 | a `sync` succeeds, and one of the pages it writes has one bit changed |
| `read_flip_ppm` | 0 | a read of a file returns one changed bit; the file is unharmed |

So by default a test sees short reads and writes, spurious wake-ups,
latency, datagram loss and duplication, and lossy power cuts. It does not
see I/O errors, allocation failures, connection resets, corrupted
datagrams or a disk that lies until you ask for them.

**A disk that lies.** Real disks now and then lose a write they
acknowledged, put it in the wrong place, or return other bytes than were
written, and report no error. Code that keeps checksums, or copies to
repair from, is written for this; the last four rates test it
(experimental; swarm class `disk_damage`, drawn only in a check that sets
one of them). The damage happens at a `sync` that has something to write,
and reads see it from then on, because the page cache lets go of the page
as it is written; a real cache may hide it until later. The length and the
names of a file are never damaged, nor is a file that is not synced, nor
what `msync` writes in system-call mode (`fsync` of the file is). To
damage one file at one moment, make a rule:

```zig
env.calls().damage(.{ .path = "data/*.db" }, .misplaced, .{ .times = 1 });
env.calls().flip(.{ .path = "data/*.db" }, .{ .skip = 3, .times = 1 });
```

Most code trusts its disk and fails with these on, rightly: what such a
failure tells you is what the code would do with a bad disk, not that it
is wrong. A checksum kept in the page itself does not find a lost write,
since the old page and its old checksum agree; one kept elsewhere, or a
second copy with a version, does.

**Corrupted datagrams.** UDP's checksum is 16 bits, optional over IPv4,
and an attacker on the path recomputes it, so a protocol that must not
act on a changed packet (QUIC, DTLS, a consensus protocol's messages)
checks or authenticates it itself. `datagram_corrupt_ppm` tests that
check: the datagram arrives with its length kept and its bytes changed,
the trace notes where (`datagram corrupted`), and when it is also
duplicated the whole one is sent too; each copy has its own latency, so
either may arrive first. It
is in swarm class `datagram_loss` with loss and duplication. A stream's
bytes are not corrupted: TCP's checksum is the same 16 bits, but what
reaches a TLS or QUIC layer through it is authenticated there, and a
test of that wants a hostile peer, not noise.

**Turning a fault up.** Set its rate. From
[`examples/oom_partial.zig`](../examples/oom_partial.zig) and
[`examples/never_retried.zig`](../examples/never_retried.zig):

```zig
pub const options: tardis.Options = .{ .iterations = 300, .faults = .{ .oom_ppm = 100_000 } };
```

```zig
pub const options: tardis.Options = .{ .iterations = 200, .faults = .{ .io_error_ppm = 100_000 } };
```

**Turning a fault down.** Set its rate to 0 (or its switch to false).

**Swarm testing.** `Options.swarm` is on by default: each iteration
draws a random subset of the fault classes and turns the others off for
that run. A rate you set is therefore in force in about half the runs.
Set `.swarm = false` to have every class in every run, as
`src/tests/fs_test.zig` does:

```zig
    var s = try tardis.sim(testing.allocator, .{ .iterations = 40, .swarm = false, .faults = .{ .oom_ppm = 300_000 } });
```

**One fault at a chosen point.**
`env.injectIoErrorAfter(op, successes, err)` lets the next `successes`
operations of kind `op` succeed and fails the one after with `err`, once.
The kinds are `open`, `read`, `write`, `sync`, `metadata`, `any`,
`connect`, `accept`, `net_read` and `net_write`. The example is in
section 1, under "The loop form".

**The schedule.** `Options.preempt_ppm` (250,000) is the chance of
switching tasks at each `std.Io` call. `Options.async_inline_ppm`
(200,000) is the chance that `io.async` runs its task inline.
`Options.schedule = .pct` picks tasks by priority instead: the runnable
task with the highest priority always runs, and a run lowers the running
task at `pct_depth - 1` points (3 by default, so two). It reaches orders
where one task runs for a long time while another waits, which a switch
at every fourth call almost never gives, and it is worse at bugs that
need a switch at one exact place
([measurements.md](measurements.md), section 4). When a task that could
run has waited more than 4,096 steps, the task above it gives way, so a
task that polls without blocking does not keep the others out for ever.
An `expectProgress` bound in steps should be above that under `.pct`.
`tardis.exhaustive` does not use the option, and `tardis.verify` refuses
`.pct`.

**The network.** `Options.net` is a `tardis.NetOptions`: segment latency
(`latency_min_ns`, `latency_max_ns`: 50,000 and 2,000,000), the connect
timeout (10 s), and what a peer sees when a node crashes
(`blackhole_ppm`, 300,000: the connection times out instead of being
reset).

**Bounds.** `Options.limits` is a `tardis.Limits`: `tasks_max` (64),
`fiber_stack_bytes` (256 KiB), `heap_bytes_max` (64 MiB for
`env.allocator`), `fuzz_slice_len_max` (1024), `trace_ring_len` (64) and
the filesystem and network table sizes: `vfs.pages_max` (2,048 pages of
4 KiB, the disk), `vfs.file_pages_max` (256 pages, 1 MiB, the largest
file), `vfs.inodes_max` (256), `vfs.dentries_max` (1,024),
`vfs.handles_max` (128 open files), and `net.sockets_max` (64).

An operation that fails on one of these fails as the real system would
when it runs out (`FileTooBig`, `NoSpaceLeft`, `ProcessFdQuotaExceeded`,
`SystemResources`, `OutOfMemory`, `ConcurrencyUnavailable`), and so its
failure could pass for the code's own. So a run that reaches a limit gets
a note in its trace, the first time a check reaches it a line names it,
and the report of a failed run names every limit that run reached:

```
tardis: Options.limits.vfs.file_pages_max (256) reached on node 0: a file cannot grow past this many 4 KiB pages: a write or a truncate failed with FileTooBig. It is a limit of the simulation, not of the system it stands for: raise it if the code needs more
```

System-call mode has tables of its own, of fixed sizes a test cannot
change: 128 descriptors of pipes, socket pairs, eventfds, timerfds,
epoll sets and Unix-domain sockets; 64 pipes; 8 epoll sets of 64 entries;
16 Unix-domain sockets not connected, each listener holding 8
connections; 256 IPv4 and IPv6 sockets; 64 duplicates of files and 64 of sockets;
128 locked ranges and 64 tasks waiting for a lock; 16 files mapped into
memory and 64 shared mappings; 64 threads the code started. Each is the
run's, over all its nodes. One that is full is named the same way, as a
fixed limit:

```
tardis: system-call mode's table of epoll sets (8) is full (the run's, over all nodes; asked for on node 0): `epoll_create` failed with EMFILE. It is a fixed limit of the simulation, not of the system it stands for, and not one a test can raise
```

An injected fault (`faults.oom_ppm`, `faults.io_error_ppm`) is not a
limit and is not named so.

**The system's own limits.** A disk that is full, a process at its limit
of open files and a path through too many links are conditions the code
must handle, not bounds of the simulation. There are three ways to
make them, from the bluntest to the most exact:

- *A rate.* `faults.no_space_ppm` and `faults.fd_quota_ppm` (the table
  above) fail a write, a create or an open now and then, in swarm class
  `resource`. The class is drawn only in a check that sets one of the
  two, so other checks run the runs they always ran.
- *A limit that the code runs into.* `env.setResourceLimits` gives the
  calling task's node a disk of so many 4 KiB pages, so many files, so
  many files open at once, and so many symbolic links in one path:

  ```zig
  env.setResourceLimits(.{ .disk_pages = 16, .files = 64, .open_files = 8, .symlink_hops = 2 });
  ```

  The code then fails where the real one would: the write that fills
  the disk comes back short or with `NoSpaceLeft`, a delete makes room
  again, the ninth open on the node is `ProcessFdQuotaExceeded` until
  something is closed, and a path through three links is `SymLinkLoop`. The disk
  counts what the files hold now: the pages of every file that has a
  name or is open, a page two clones share once, a hole not at all, so
  writing over a file takes no room, a truncation is never refused, and
  a file deleted while open keeps its pages until it is closed. `files` counts files, directories
  and links, the root among them (a filesystem out of inodes answers
  `ENOSPC` too). A create that is refused for want of a descriptor
  makes no file and truncates none. Each call replaces them all
  (`.{}` lifts them); a limit below what is in use takes nothing away;
  the limits stay through a crash of the node and end with the run.
  Sockets and the ends of pipes are descriptors too and count among
  the open files: a listener, each end of a connection, both ends of a
  pipe to a child. An `accept` at the limit fails and leaves the
  connection queued, as Linux does, so a server that closes something
  and accepts again loses no client. A device mounted with
  `env.mountDevice("mnt/usb", .{ .disk_pages = 4 })` has a size of its
  own, and fills and empties apart from the node's disk; with
  `.files = 100` it has a number of files of its own too, its root not
  among them. A run that is
  refused has a `resource limit reached` note in its trace (`device
  limit reached` for a device's own), and is not
  reported as having reached a limit of the simulation. From
  [`src/tests/resource_test.zig`](../src/tests/resource_test.zig), a
  cache that must close its oldest file at `EMFILE`:

  ```zig
            env.setResourceLimits(.{ .open_files = 2 + (try env.fuzz(u8)) % 8 });
            var cache: Cache(evict) = .{};
            defer cache.deinit(env);
            for (0..12) |i| {
                const got = cache.get(env, try std.fmt.bufPrint(&name_buf, "f{d}", .{i}));
                try env.always("every file can be read, however few may be open", if (got) |_| true else |_| false);
            }
  ```

- **A watcher of files that misses something** (system-call mode,
  `inotify`). Events come as Linux 6.18 gives them, and are lost as it
  loses them: a queue that is full drops what comes next and says so once
  (`IN_Q_OVERFLOW`; 16,384 events, or
  `env.setResourceLimits(.{ .watch_events = 4 })`), and what is made in a
  new directory before it is watched is never told. `.watches` limits the
  watches of a node (`ENOSPC`).
- **A lock another program has.**
  `try env.lockedByAnother("app.lock", .exclusive, 2 * std.time.ns_per_s)`:
  `tryLock` is refused and `lock` waits until then, for ever with
  `std.math.maxInt(u64)`.
- *One operation.* A rule (`env.calls().fail`, experimental) fails one
  operation of one path with the error: `NoSpaceLeft` for a `.write`,
  `.create` or `.mkdir`, `ProcessFdQuotaExceeded` or
  `SystemFdQuotaExceeded` (`ENFILE`) for an `.open` or `.open_dir`,
  `SymLinkLoop` for an `.open`. `env.injectIoErrorAfter` does the same
  by count.

In system-call mode the program sees `ENOSPC`, `EMFILE` and `ELOOP`,
and every descriptor counts from the call that makes it: `socket`,
`accept`, `pipe`, `socketpair`, `eventfd`, `timerfd_create` and
`epoll_create` fail with `EMFILE` at the limit, and `bind`, `listen` and
`connect` never do. Every number is one, as Linux counts them: `dup`
and `fcntl`'s `F_DUPFD` fail with `EMFILE` at the limit, a descriptor
received in a message is closed (`MSG_CTRUNC`), and `dup2` and `dup3`
over an open number are never refused. A descriptor on its way in a
message has no number and is not counted, whether or not its sender
keeps one.

## 5. Crashes and durability

`env.crashAndReboot(mode)` crashes the machine and brings it back. Every
task except the caller is dropped without running its `defer`s, open
handles become invalid, `env.allocator` is wiped, and `env.dir` stays
valid. What the filesystem keeps depends on the mode:

| `CrashMode` | What survives |
|---|---|
| `.process_crash` | everything written: the page cache survives a killed process |
| `.power_loss` | what was made durable, plus whatever the persona and the seed let through |

From [`examples/rename_unsynced.zig`](../examples/rename_unsynced.zig):

```zig
pub const options: tardis.Options = .{ .iterations = 200, .personas = &.{ .linux_xfs, .posix_strict } };

fn scenario(env: *Env, variant: Variant) !void {
    const io = env.io;
    try env.dir.writeFile(io, .{ .sub_path = "settings", .data = "volume=3" });
    try syncPath(io, env.dir, "settings");
    try syncPath(io, env.dir, ".");

    try replace(io, env.dir, "volume=7", variant);
    try env.crashAndReboot(.power_loss);

    var buf: [32]u8 = undefined;
    const got = try env.dir.readFile(io, "settings", &buf);
    const ok = std.mem.eql(u8, got, "volume=3") or std.mem.eql(u8, got, "volume=7");
    try env.always("the settings are the old ones or the new ones", ok);
}
```

The pattern is always the same: do the work, cut the power, then check
what the program promised about its files.

**A crash in the middle of the work.** `crashAndReboot` crashes where
the body calls it, between two steps of the work. To crash inside the
work, at a moment the simulator picks, arm a crash with
`env.crashAt(.{})` and run the work on a task. The node crashes as one
of that task's file operations begins (an open, read, write, sync or
metadata change made through `env.io`), the task never returns from it,
every task of the node is dropped, and the body goes on. From
[`src/tests/crashat_test.zig`](../src/tests/crashat_test.zig):

```zig
    env.crashAt(.{ .within = 30 });
    var group: Io.Group = .init;
    try group.concurrent(env.io, workload, .{env});
    try group.await(env.io);
    if (env.crashCount() > 0) {
        // check what survived
    }
```

Which operation is drawn from the seed among the first `within` (100),
or set with `.after_file_ops = n` (the crash comes as operation `n + 1`
begins; an operation is one call to the `Io`, so a write that comes back
short and is written again is two). `.mode` is drawn unless set, and
`.node` is 0 unless set. Shrinking moves a drawn crash to the earliest
operation that still fails. Wait for the work with a `std.Io.Group`: its
`await` returns once its tasks are dropped. Not with an `io.async`
future: one the crash dropped is never filled in, so a body already
waiting in its `await` deadlocks, and one that awaits it afterwards
panics in a safe build. The body's operations are not counted, nor
chaos's nemesis's; a `spawnOn` task's are, which is how a crash of
another node (`.node = n`) comes, and the crash drops the node's
daemons too. A crash of the body's own node keeps that node's heap,
`env.allocator`: the body's memory is in it, so the dropped tasks'
blocks stay allocated (and count toward `heap_bytes_max`), and that
heap is not leak-checked for the rest of the run. In system-call mode the code's own file system calls
count, and the crash can come inside one. If the work makes fewer
operations than were drawn nothing crashes (`env.crashArmed()` is then
still true); an armed crash stays armed across `crashAndReboot`. The
crash closes the node's files, the body's own among them as with
`crashAndReboot`: a body waiting for a lock wakes, and its call fails.

### Personas

A persona is a model of one filesystem. `Options.personas` lists the
ones to run; each gets `iterations` runs. The default is `linux_ext4`
alone.

| Persona | What sets it apart in the model |
|---|---|
| `linux_ext4` | after a rename over an existing file the new file has its length, and may have zeros for its data; an `fsync` of a file that has not changed commits no other metadata |
| `linux_xfs` | no flush on rename: a rename can be durable before the data it names, and the file is then empty; a file whose length was changed can come back as it was then; an `fsync` of a file or directory that has not changed commits no other metadata |
| `windows_ntfs` | names ignore case, `\` separates, Win32 name rules; byte-range locks are mandatory; an open file can be deleted and renamed (std shares delete, Windows 10 1809 and later), but a directory with something open below it is not renamed |
| `macos_apfs` | names ignore case and Unicode normalization; `fsync` is taken to be durable |
| `freebsd_zfs` | copy-on-write: no torn sectors, and a rename is ordered after the data written before it |
| `posix_strict` | the least POSIX allows: an `fsync` of a file does not commit other metadata, and any subset of unsynced metadata operations may be lost. The one to use for btrfs, whose losses it covers ([power-cut.md](power-cut.md)) |

On every persona but `posix_strict`, the metadata operations lost in a
power cut are the most recent ones. These rules are the functions of
`Persona` in `src/model/vfs.zig`.

**Devices and clones** (revision 187, experimental). The simulated
filesystem is one device until a test mounts another:
`env.mountDevice("mnt/usb", .{})` makes that directory (made with its
parents if it is not there; it must be empty) the root of a second
device, up to three besides the root's. A rename or a hard link from one
device to another fails with `error.CrossDevice` (`EXDEV`), as it does
between two mounts, and the code's fallback (copy and delete) gets
tested. The mount point itself is busy: not renamed, replaced or
deleted. A mount is durable at once and survives every crash.

`tardis.cloneFile(io, src, dst)` shares `src`'s blocks with `dst`, as
`ioctl(FICLONE)` does on Linux (which is what it calls outside the
simulator; elsewhere it is `error.OperationUnsupported`). In the
simulator it succeeds on the personas whose filesystem has reflinks
(`linux_xfs`, `macos_apfs`), fails with `error.OperationUnsupported`
(`EOPNOTSUPP`) on the others and with `error.CrossDevice` between two
devices; the devices are compared before the access modes, as the
kernel does. As `FICLONE` does, it never makes the destination shorter:
one that was longer keeps what it held past the source's last block, so
truncate it first for an exact copy. A file is not cloned onto itself. A
clone is as durable as a write: whole once the destination is synced,
and before that a power cut may undo it, or leave part of it, as it
may of a write. A device can say otherwise than its persona:
`.{ .reflinks = true }`, and `.{ .hard_links = false }` for a
filesystem with no hard links (a link there is `error.PermissionDenied`,
Linux's `EPERM` on FAT and exFAT). Only the calling task's node is
mounted on. In system-call mode the program's own
`ioctl(fd, FICLONE, src)` is answered the same way, and `st_dev` differs
between devices.

Both errors, and `error.OperationUnsupported` for a hard link (which no
POSIX system gives through std, but a caller may still have to handle),
can also be injected where no device is mounted:
`env.calls().fail(.hard_link, .{ .path = "b" }, error.CrossDevice, .{})`
and `.fail(.clone, .{ .path = "b" }, error.OperationUnsupported, .{})`.
`.hard_link` reaches hard links only (a `.link` rule also reaches
symbolic links, and so cannot name an error only a hard link has);
`.clone` is matched by the path the destination was opened by.
[`src/tests/device_test.zig`](../src/tests/device_test.zig) has a
deduplication that falls back from a link to a clone to a copy, and the
version that loses the file.

The personas are models written from documentation. `linux_ext4` has been
held to 31,727 outcomes of real power cuts, and corrected by them
([power-cut.md](power-cut.md)); the other personas have not ([qualification.md](qualification.md) says what has been checked). Run
`posix_strict` when you want the harshest reading, and several personas
when the code must be portable:

```zig
    try tardis.check(std.testing.allocator, scenario, .{
        .iterations = 200,
        .personas = &.{ .linux_ext4, .linux_xfs, .windows_ntfs, .posix_strict, .macos_apfs, .freebsd_zfs },
    });
```

(from the [tutorial](tutorial.md), step 7).

## 6. Several nodes and the network

`Options.nodes` is the number of simulated machines (1 by default). Each
has its own filesystem, heap, clock and address: node `n` is
`10.0.0.(n+1)`. The test body runs on node 0.

| Call | What it does |
|---|---|
| `env.spawnOn(node, function, args)` | runs `function` as a daemon on `node`. It is not awaited. If it returns an error other than `error.Canceled`, the run fails |
| `env.address(node, port)` | the node's address, as a `std.Io.net.IpAddress` |
| `env.nodeAllocator(node)` | that node's heap; give each daemon its own node's |
| `env.partition(a, b)` | cuts both directions between two nodes |
| `env.cutLink(from, to)`, `env.healLink(from, to)` | one direction only |
| `env.isolate(node)` | cuts a node off from all the others |
| `env.healAll()` | restores every link |
| `env.crashNode(node, mode)` | crashes and reboots one node; the others see a reset or a timeout |
| `env.stepClock(node, delta_ns)` | steps a node's time of day |
| `env.address6(node, port)`, `env.cutIp6(a, b)`, `env.healIp6(a, b)` | with `NetOptions.ipv6`: the node's IPv6 address, and losing IPv6 alone between two nodes |
| `env.addHost(name, node)` | adds a name to the simulated DNS; `node<N>` and `localhost` always resolve |

A socket hears only the address it is bound to: a server on `127.0.0.1` is
refused to other nodes, as on a real machine, so let one that others use
listen on `0.0.0.0` or `env.address(node, port)`.

**IPv6.** With `.net = .{ .ipv6 = true }` every node has an IPv6 address
beside its IPv4 one (`fd00::(n+1)`), and looking a name up gives both, in
an order the seed draws. A socket that listens on `::` takes connections
of both kinds, as on Linux and macOS; under the Windows and FreeBSD
personas it takes IPv6 only, unless the bind says otherwise. A client
that tries only the first address it is given passes until the first is
the one that does not work, so cut IPv6 and leave IPv4:

```zig
env.cutIp6(0, 1); // until env.healIp6(0, 1) or env.healAll()
```

Such a packet is lost without a word, as behind a firewall: a connection
over IPv6 waits, and the client must try the other address meanwhile, as
`std.Io.net.HostName.connect` does when its `Io` runs `async` calls at
once.

From [`examples/replica.zig`](../examples/replica.zig): a client on node
0, a primary on node 1, a replica on node 2, and one partition.

```zig
pub const options: tardis.Options = .{ .nodes = 3, .iterations = 30, .shrink = false };

fn scenario(env: *Env, variant: Variant) !void {
    const io = env.io;
    try env.spawnOn(replica_node, node, .{ io, replica_port, null, variant });
    try env.spawnOn(primary_node, node, .{ io, primary_port, env.address(replica_node, replica_port), variant });
    try io.sleep(.fromMilliseconds(1), .awake);
    var cluster: Cluster = .{ .io = io, .primary = env.address(primary_node, primary_port), .replica = env.address(replica_node, replica_port) };

    // One write while the network is whole, one while the primary cannot
    // reach the replica.
    try writeValue(io, cluster.primary, 1);
    env.partition(primary_node, replica_node);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, writeValue, .{ io, cluster.primary, 2 + @as(u64, try env.fuzz(u8)) });
    try io.sleep(.fromMilliseconds(500), .awake);
    env.healAll();
    try group.await(io);

    try env.eventually("after the partition heals, the replica catches up", 30 * std.time.ns_per_s, &cluster, agree);
}
```

**Links that differ, and slow machines** (experimental). Every link has
the latency of `Options.net` and carries any amount at once. To have a far
region, a thin line or an overloaded machine:

```zig
.net = .{
    .bytes_per_s = 100_000_000,
    // Node 2 is on another continent.
    .links = &.{
        .{ .to = 2, .shape = .{ .latency_min_ns = 70 * ms, .latency_max_ns = 90 * ms } },
        .{ .from = 2, .shape = .{ .latency_min_ns = 70 * ms, .latency_max_ns = 90 * ms } },
    },
},
```

A link is one direction. With a speed, what is sent waits for what was
sent before it over the same link, by whichever socket, and then takes the
time its size says; a stream also waits when its window
(`limits.net.rx_buffer_bytes`, 16 KiB) is full. Connecting and resetting
take the latency only. In a run, `env.shapeLink(from, to, shape)` changes a
link for the rest of the run, `env.slowLink(from, to, extra_ns)` until `healAll`, and
`env.slowNode(node, extra_ns)` makes every operation of a node begin later
until `healNodes`. Slow is not down: nothing is lost, and what breaks is
what took "no answer yet" for "no".

**Owners and permission bits.** With `.permissions = true` a file keeps
the bits it was made with, less the umask, and the code is refused what
its user may not do, as Linux refuses it: `error.AccessDenied`
(`EACCES`), or `error.PermissionDenied` (`EPERM`) where only the owner may
(experimental). It runs as user 1000, whom the root directory belongs to.

- `env.setFileAttrs("secret", .{ .mode = 0o600, .uid = 0, .gid = 0 })`
  sets the stage: a file of someone else's, a directory that may not be
  written to. It is durable at once, and works on a Windows host too.
- `env.setUser(.{ .uid = 2, .gid = 2 })` makes the calling program
  another user's; `env.fileAttrs(path)` reads what a file has.
  After a crash of its node a program starts as at first, user 1000; the
  test body goes on as who it was.
- A change of bits or owner is lost by a power loss until the file or its
  directory is synced. A key written first and restricted afterwards can
  come back open to all: make it with its bits
  (`.permissions = .fromMode(0o600)`), or sync it before it holds
  anything.

Off, which is the default, nobody is refused anything. The NTFS persona
refuses nothing either: Windows has access lists, which are not modelled.

The servers listen and connect with the ordinary `std.Io.net` calls.
Datagram sockets work the same way; see
[`examples/udp_retry.zig`](../examples/udp_retry.zig).

### Services, and upgrades while they run

`tardis.Cluster` starts the services of several nodes, each as a process
of its own, and stops, kills, restarts and upgrades them (experimental).
A service is a function that runs until it is canceled; two versions of a
program are two of them. From
[`examples/rolling_upgrade.zig`](../examples/rolling_upgrade.zig):

```zig
const Cluster = tardis.Cluster(Variant); // what every service is given
const v1: Cluster.Service = .{ .name = "version 1", .run = version1 };
const v2: Cluster.Service = .{ .name = "version 2", .run = version2 };

var cluster: Cluster = .init(env, variant, .{});
try cluster.start(primary, v1);
try cluster.start(replica, v1);
// Writes go on all through the upgrade.
var upgrade = try env.io.concurrent(Cluster.upgradeEach, .{ &cluster, v2 });
```

`upgradeEach` takes one node after another, in a drawn order and with drawn
pauses, so that both versions run side by side; called with the older
version it is a rollback. A service ends in one of three ways: `.{ .ask =
ns }` cancels it, as `SIGTERM` would, and kills it if it has not ended by
then; `.kill` ends it where it is, with what it wrote in the page cache;
`.{ .crash = mode }` takes the machine down. What it had open is closed
before the next one starts.

A nemesis with `crashes` or `process_kills` starts what the cluster ran on
the node again, so it needs no `restart` of its own. A node can start 15
processes in a run; the nemesis stops at 8, and leaves the others to the
test. A cluster that ends before the run does is ended with `deinit`.

### Chaos

Instead of placing each partition by hand, start a nemesis: a background
task that partitions, isolates, crashes and steps clocks at random
intervals. Its choices come from the seed, so a failure under chaos
replays and shrinks like any other. From
[`src/tests/chaos_test.zig`](../src/tests/chaos_test.zig):

```zig
    if (chaos) try env.startChaos(.{});
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..3) |i| try group.concurrent(io, writer, .{ &ctx, i, try env.fuzz([5]u8) });
    try io.sleep(.fromSeconds(2), .awake);
    env.heal();
    try group.await(io);

    try env.eventually("the replica converges to the primary", 30 * std.time.ns_per_s, &ctx, replicasAgree);
```

`env.heal()` stops the nemesis, heals every link and turns off every
probabilistic fault for the rest of the run, so that what follows tests
recovery. A `tardis.Nemesis` partitions by default; `crashes` and
`clock_steps` are off until set, and it does not crash node 0 unless told
to. The rest is off until set too (experimental):

| Field | What the nemesis then does |
|---|---|
| `one_way` | cuts one direction of a link: a request arrives, its answer does not |
| `slow_disks`, `slow_disk_ns` | slows every read, write and sync of a node (`env.slowDisk`) |
| `full_disks` | leaves a node's disk no room for a new page (`env.fillDisk`) |
| `process_kills`, `process_killed` | kills a process started with `env.spawnProcess`, then calls you to start another (15 a node in one run; then none is killed) |
| `slow_links`, `slow_link_ns` | delays what one direction of a link carries (`env.slowLink`) |
| `slow_nodes`, `slow_node_ns` | delays each operation of a node (`env.slowNode`) |
| `recovery_crashes` | crashes a node again while what `restart` started is still recovering |
| `node_0` | lets `crashes` take node 0, where the body is; the body and the nemesis live on, and what the body had open is closed |
| `actions` | functions of the test's own, each as likely as any other kind of action |

```zig
fn rotateLogs(env: *tardis.Env) anyerror!void { ... }

.chaos = .{ .nemesis = .{
    .crashes = true,
    .restart = startService,
    .recovery_crashes = true,
    .actions = &.{rotateLogs},
} },
```

`Options.chaos` does the same on a schedule: `check` starts the nemesis
before the body and heals after a drawn time (between
`duration_min_ns`, 500 ms, and `duration_max_ns`, 5 s). The body runs its
workload, calls `try env.awaitHeal()`, then checks recovery.
A crash of node 0 (`env.crashAt`, `node_0`, or `tardis.workload`'s own)
spares the nemesis and the heal as it spares the body; `crashAndReboot`
ends the nemesis, and `awaitHeal` still heals.

## 7. Choosing campaign size

`Options.iterations` is the number of runs per persona. The default is
100. Three presets give other sizes:

| Preset | Iterations | For |
|---|---|---|
| `.quick` | 20 | while writing a test |
| `.thorough` | 1,000 | before a release, or for something subtle |
| `.nightly` | 10,000, with guided exploration | a scheduled job |

A preset is an `Options` value:

```zig
try tardis.check(gpa, body, .quick);

var o: tardis.Options = .thorough;
o.nodes = 3;
try tardis.check(gpa, body, o);
```

Most tests should leave `iterations` alone and let the environment
choose. These variables are read by `check` in test builds only:

| Variable | Effect |
|---|---|
| `TARDIS_PRESET=quick\|thorough\|nightly` | sizes every `check` whose `iterations` is 100. A check with any other number keeps it. With `nightly`, a check whose `explore` is the default also becomes guided, unless it uses `fork` or `keep_going` |
| `TARDIS_ITERATIONS_SCALE=<n>` | multiplies every check's iterations by `n`, after the preset |
| `TARDIS_FULL_SPEED=1` | on Windows, a run in the background is not slowed down to save power |
| `TARDIS_CAMPAIGN_SALT=<number>` | gives every check other seeds than its usual ones. A nightly job passes a new number each night |

A check that writes `.iterations = 100` cannot be told from one that left
it out, and is resized too. A test that needs exactly 100 should ask for
101.

Without a salt, a check draws the same seeds on every run of the suite
(`Options.campaign_seed`), so results repeat from one `zig build test` to
the next. `zig build` does not know when these variables change, so a
cached test result is not run again for them.

`Options.workers` runs the campaign on several threads, each with its own
simulator. Which failure is reported does not depend on thread timing. In
system-call mode a program that links libc runs on several processes
instead ([c-libraries.md](c-libraries.md)), so what its body writes to the
test's own variables stays there. It stays on one if the process has other
threads when the check begins, which a fork could not take along, with
`resume_campaign`, or under the security layer.

On Windows, a test run started in the background (by an editor, a script,
a service) is slowed down to save power, by two to four times on the
machine measured. `Options.full_speed`, or `TARDIS_FULL_SPEED=1` for the
whole run, asks Windows not to.

### Verdicts

`check` samples. `tardis.verify` runs every execution within its bounds and
says what that shows:

```zig
const v = try tardis.verify(gpa, body, .{
    .swarm = false,
    .latency_classes = true,
    .faults = .{ .short_io_ppm = 0, .spurious_wakeup_ppm = 0 },
}, .{ .depth_max = 16, .preemptions_max = 2, .faults_max = 2 });
switch (v.verdict) {
    .proved_within_bounds => {},
    .disproved => std.debug.print("{s}\n", .{v.counterexample.?.token()}),
    .inconclusive, .not_refuted => {}, // v.reasons says why
}
```

`v.write(writer)` prints the verdict with its reasons and assumptions, and
`v.writeJson(writer)` gives them to a tool.

A proof is about the simulated model, within the bounds and under
`v.assumptions`. Three of those matter most:
- **Computing takes no time.** A deadline never passes while some task
  could still run, so a timeout too short for the work before it is not
  found.
- **At most so many preemptions and faults.** `search.preemption_bounded`
  and `fault_bounded` say whether the bound left anything out.
- **Tasks switch only at simulated operations** and `tardis.atomic`.

Proofs are for small configurations. To get one:
- **Turn off what the property is not about.** Set `swarm = false`, and to 0
  the rate of each fault that does not matter. The body should draw no
  `env.fuzz` integers; loop over the few inputs that matter.
- **Fix the latencies or use `latency_classes`.** A range is too wide to
  enumerate. The classes are its ends and one just before, at and just
  after each time something is due.
- **Say what must come up.** A `sometimes` that holds in no execution keeps
  the verdict at `not_refuted`. Name those in `witnesses` that might never
  be reached at all.
- **Start with one preemption.** Doubling the length of a run about doubles
  the executions at one preemption and multiplies them by four at two.
  Measured for two tasks of 16 operations: 278 and 15,533. Three nodes
  voting over a lossy network, with no preemption: 58,752 for any number of
  losses.
- **Skip orders that make no difference** (`.skip`, below).

By default an execution is not gone on with once it has come the same way as
another, step for step: a task was stopped, and was the one to go on. That
assumes nothing, and halves the runs. `.skip = .equivalent` also leaves out
an execution in which the same steps ran in another order, if no two that
changed places use one thing that either changes: the same memory, lock,
future, file or socket. The verdict is the same (revision 223):

| | nothing | repeats | equivalent |
|---|---|---|---|
| two tasks, an account under a lock | 433 | 237 | 137 |
| two makers and a taker over a queue | 587 | 356 | 309 |
| three tasks of one step, two preemptions | 135,512 | 64,840 | 4,163 |

The more tasks there are that share little, the more it saves. It has to know
which memory the tasks use, so the test must be one built with `addRaceTest`
([security.md](security.md)); else `verify` returns `error.NotInstrumented`.
Code that is not instrumented (a C library, assembly) must not be how two
tasks share memory: `v.assumptions` says so. Files and sockets of one node
count as one thing, so tasks that mostly do I/O gain little.

Pass `check` the same options to replay a counterexample's token.
`Schedule.pct` is refused, since a token would not replay under it
(revision 196; experimental, [stability.md](stability.md)).

### What a test would not notice

A check passes when the code is right, and also when the test never asks.
`tardis.strength` tells the two apart (experimental): it runs the check as
it is, noting each sync, set-length, delete, rename and file lock the code
makes, and then once for each of them with that operation left out. The
operation does nothing and says it succeeded, as if the line were missing
or its error ignored. If the check still passes, it would pass without
that line.

```zig
test "what the store's test would not notice" {
    var r = try tardis.strength(std.testing.allocator, body, .{
        .iterations = 200,
        .personas = &.{ .linux_ext4, .linux_xfs },
    }, .{});
    defer r.deinit();
    try std.testing.expect(r.find(.sync, "/data/wal").?.noticed());
}
```

```
tardis: strength: 4 of 6 omissions noticed
tardis: strength: not noticed without call 1 of the sync of /wal
tardis: strength: not noticed without the sync of /
```

A line it prints is a question, not a bug. Either the operation is not
needed on the filesystems the check names (ext4 commits a new file's name
with its `fsync`; name every persona the code is for), or the test does
not look: it never cuts the power, cuts it at another moment, or accepts
the old state.

It takes a campaign for each omission. When an operation is made several
times in a run and the check notices that all of them are gone, it is also
left out one call at a time, the first four (`nth_max`). A place is a kind
of operation and a path; every file whose name is 16 hexadecimal digits,
as `Dir.createFileAtomic` names its own, counts as one, "(temporary
file)", in any directory. Code that repeats an operation until it has
worked never ends without it (`Dir.deleteTree`): such a run is stopped and
counts as noticed (`error.Livelock`). Writes and the locks of `tardis.sync` are tried only when
asked for (`.kinds`), because a program without them often fails an
assertion of its own, which ends the process and `strength` with it. When
that happens the message names the omission; add it to `.ends_process` and
the next run goes on past it, counting it as noticed.

## 8. Guided exploration and the corpus directory

By default every iteration uses a fresh seed (`.explore = .random`).
With `.explore = .guided`, runs that reach new coverage are kept in a
corpus, and half the iterations mutate a kept run instead of starting
fresh. This finds bugs that sit behind a sequence of unlikely choices.

Coverage comes from the simulator (different I/O outcomes are different
behaviour), from `sometimes` conditions that held, and from points you
name with `env.cover(name, value)`. From
[`src/tests/explore_test.zig`](../src/tests/explore_test.zig):

```zig
/// A bug behind five consecutive 1-in-16 choices: about one run in a
/// million reaches it at random. Each correct step is a coverage point.
fn combinationLock(env: *Env) !void {
    const code = [_]u8{ 7, 2, 13, 5, 11 };
    var depth: u64 = 0;
    for (code) |digit| {
        const d = (try env.fuzz(u8)) % 16;
        if (d != digit) break;
        depth += 1;
        env.cover("depth", depth);
    }
    try env.always("the lock stays shut", depth < code.len);
}
```

In that file 6,000 random iterations leave the lock shut, and 6,000
guided ones open it. Give `cover` small, meaningful values (a protocol
state, a depth, a phase), not raw data. It does nothing under random
exploration.

`TARDIS_EXPLORE=guided` (or `random`, `directed`, `branching`) sets the mode for every check of a
test run. `Options.corpus_max` (256) bounds the corpus, and
`Options.explore_report` receives what the campaign reached. `fork`
applies to random exploration only.

### Going on from the middle of a run

Some bugs need a rare state first and then a rare step in it: two leaders,
and then both write. From the start that takes as many runs as both chances
multiplied. With `.explore = .branching` a run that is the first to reach
something becomes a place to go on from: later runs make the same draws up
to that moment and fresh ones after it. From
[`src/tests/branch_test.zig`](../src/tests/branch_test.zig):

```zig
if (try env.fuzz(u32) % 1000 != 7) return;
env.cover("two leaders", 1);
// ...
try env.always("both wrote", try env.fuzz(u32) % 200 != 3);
```

One run in 200,000 does both. Five campaigns found it after 1,000 runs on
average, the time it takes to come to the state once and then to look around
in it. So say where the rare states are: `env.cover(name, value)`, or a
`sometimes` that holds. Without either, new pairs of events are the places,
and half the runs start from the beginning.

A failure is replayed and shrunk like any other. The token of the run as it
was found holds each branch as a key that begins with `6272616e`; the shrunk
one has none, only the decisions that matter. `Options.explore_report` counts
the places and the runs that began at one.

It runs one worker and does not fork. A run is made again up to its place, so
this saves runs, not the time before the place. At most 16 branches lead to
one place, so a chain of some twenty rare steps in a row is where it ends. A
place in `setup`, or one after which the test draws nothing more, is none:
there is nothing to do otherwise from there. `env.seed` and `env.iteration`
stay those of the run branched from, so code that seeds its own generator
with them does the same after the place as before: draw from `env`. A
failure is reported under that iteration too; the token is what tells runs
apart. Guided exploration suits bugs that need several particular values,
this one bugs that need a particular moment (revision 224; experimental,
[stability.md](stability.md)).

### Directed exploration

A fault at a low rate is rarely met, and a fault in the code that
handles it more rarely still. With `.explore = .directed` each
operation's site (its kind, node, and path or network peer) with each
outcome is a target: it succeeded, it met a fault of some class, or it failed with
another error. Every fault the simulator drew inside an operation and did
not take is an open target, and the next iteration replays that run with
the fault taken. The faults the code then meets while it handles it are
targets too, so each flip goes a level deeper. With nothing open, an
iteration starts from a fresh seed. From
[`src/tests/directed_test.zig`](../src/tests/directed_test.zig):

```zig
/// Writes a record to its log. When that fails it writes the record to a
/// spare log instead, and when that fails too, the record is lost.
fn spareLog(env: *Env) !void { ... }

// I/O errors at 1 in a million: forty random runs pass, forty directed
// ones find the loss after three flips.
var report: tardis.TargetsReport = .{};
try std.testing.expectError(error.Lost, tardis.check(gpa, spareLog, .{
    .iterations = 40,
    .faults = .{ .io_error_ppm = 1 },
    .explore = .directed,
    .targets_report = &report,
}));
```

`report` lists each target as reached, open (a run that could reach it
is known, and the iterations ran out) or not reached (every run known that
could, three at most, was made and did not). With `report` on, the check prints a summary and the open
targets at the end. Only what a rate in `.faults` or a rule's
`chance_ppm` can draw is a target: set the rates of the faults you want
explored above 0.

A crash is gone for in the same way when the test arms one with
`env.crashAt(.{})` and lets it draw where it comes
([section 5](#5-crashes-and-durability)). Each operation it
could come at is a target, with each thing it could leave there on each
persona: a process crash, or a power loss that keeps everything unsynced,
loses it, keeps the new names and loses the data, or keeps the data and
loses the names. So a file renamed
into place without a sync is met with its name and without its contents,
without waiting for the draws that give that. What a crash the body makes
(`crashAndReboot`, `crashNode`) leaves is a target too. `.within` bounds
where the crash can come. Each operation gives up to five targets, and
the third and later ones at a site are gone for last, so give the check a
few hundred iterations, and look at how many the report leaves open.

Directed exploration runs one worker without forking.

#### Two faults in one run

A target is done once it was reached, so two faults that are each handled
are never met together unless one leads to the other. With
`.directed = .{ .pairs = true }` they are gone for as well: every fault
with every fault, crash or later one that follows it in the same run, the
same fault twice, and a fault just before and just after each branch of the
code in `Options.edge_scope`. "Just" is within eight decisions, and of calls
that do the same only the one next to the branch counts: when one helper
writes eighty records and one of them matters, a branch beside that call is
enough to have its failure tried. From
[`src/tests/directed_more_test.zig`](../src/tests/directed_more_test.zig):

```zig
/// Two copies: either may fail, not both.
fn copies(env: *Env) !void {
    var failed: u32 = 0;
    for ([_][]const u8{ "a", "b" }) |name| {
        env.dir.writeFile(io, .{ .sub_path = name, .data = "x" }) catch {
            failed += 1;
        };
    }
    if (failed == 2) return error.BothLost;
}
```

Every target of it is reached and nothing is found; with pairs the loss is
found within sixty runs. `report.pairs` counts and lists them. There are about
as many as the square of the targets, so a test with a hundred needs some
thousand iterations. Targets that are not in a pair go first. At most
65,536 pairs are kept, and the report says when there were more.

#### Calls told apart by line

Two calls that do the same thing to the same file are one site, and a
fault met at the first is not looked for at the second. With
`.directed = .{ .lines = true }` a site is also the line of your code that
made the call: the innermost line of its stack that is not std's or
TARDIS's. The report then names the line. When your calls all go through a
helper of your own, that line is the helper's for each of them. It needs debug info, and walks
the stack at every operation. With system-call mode it works for calls the
program makes itself or through a library. A call made with less than 64 KiB
of its task's stack left has no line, since walking the stack takes room on
it; the report counts them, and `Options.limits.fiber_stack_bytes` gives more.

#### Going on in the next campaign

With `Options.corpus_dir` ([below](#keeping-the-corpus)) the runs that
reached something new are kept, and which runs were made. The next
campaign makes the kept runs first, beside its own iterations, and goes
on with what was left open. When the program has changed, all runs count
as not made, since they may do something else now; the kept ones are still
where it starts. What a target needs may have moved with the change, and
it is then found again as at first. The same holds when an option that
shapes a run has changed (the faults, the nodes, `setup`, `Options.directed`
and so on; options are compared by value, but not what a pointer in them
leads to). A kept run that fails stays kept: once the test passes again, it
leads where it did.

The fresh runs go on too, with the iterations after the last campaign's:
`env.iteration` can be past `Options.iterations`, so do not index a table of
that length by it. The file is written when the campaign ends. One that is
killed, by a job's time limit for example, keeps what the campaign before it
kept: give a nightly job more campaigns of fewer iterations rather than one
of many.

#### Edges

The targets above are the simulator's. A bug can need the same fault at
one turn of a loop and not at another, or a branch on a choice the test
made, and then every one of them is reached and the bug is not. In a build
with Zig's edge counters the branches of your own code are targets too.
Name the code in `Options.edge_scope`, by its path in the repository. As in
[`src/sec/tests/edge_directed.zig`](../src/sec/tests/edge_directed.zig):

```zig
// Five records. Only the loss of the last one is not handled.
for (0..5) |i| {
    f.writePositionalAll(io, "x", i) catch {
        if (i == 4) return error.LastLost;
        sink +%= 1;
    };
}

var report: tardis.TargetsReport = .{};
try std.testing.expectError(error.LastLost, tardis.check(gpa, lastWrite, .{
    .iterations = 400,
    .faults = .{ .io_error_ppm = 1 },
    .explore = .directed,
    .edge_scope = &.{.{ .file = "src/store.zig" }},
    .targets_report = &report,
}));
```

An edge that has not run is gone for from the nearest code above it that
has: a run that came by there is replayed with one of the draws around
that moment given another outcome (a fault, which task goes first, a
latency, a choice of the test's), and so on from what that reaches. Edges
have every other run while they have something to try.
`report.edges` counts and lists them:

| Status | Meaning |
|---|---|
| `reached` | it ran in some run |
| `open` | something is left to try, or no run has come by often enough |
| `not_reached` | what there was to try was tried, or it runs a multiple of 256 times between two draws |
| `no_decision` | the runs that came by made no draw that could be changed: the branch depends on something else |
| `not_entered` | no edge of its function ran |

`report.edges.functions` lists the functions in scope that have no edge at
all: nothing calls them, they run only while compiling, or the compiler
inlined them. None of these is a proof that code cannot
run: only `tardis.exhaustive` and `tardis.verify` make such claims, within
their bounds.

The build needs an ELF or Mach-O target (Linux or macOS), LLVM, `fuzz =
true` on both your module and TARDIS's, and a test runner that does not
start Zig's fuzzer. In `build.zig`:

```zig
const dep = b.dependency("tardis", .{ .target = target, .optimize = optimize });
const counted = dep.module("tardis");
counted.fuzz = true; // in every test of this build that imports it
const edge_tests = b.addTest(.{
    .root_module = b.createModule(.{
        .root_source_file = b.path("src/store.zig"),
        .target = target,
        .optimize = optimize,
        .fuzz = true,
        .imports = &.{.{ .name = "tardis", .module = counted }},
    }),
    .use_llvm = true,
    .use_lld = if (target.result.ofmt == .elf) true else null,
    .test_runner = .{ .path = dep.path("src/sec/tests/edge_runner.zig"), .mode = .simple },
});
const run = b.addRunArtifact(edge_tests);
run.setCwd(b.path(".")); // the sources are read by their paths
b.step("test-edges", "Directed exploration with edges").dependOn(&run.step);
```

Without the counters the check runs as before, and the report says that
edges were not measured and why (`report.edges.measured`). Things to know:

- Use a debug build. An optimized one turns small branches into code
  without a branch, which has no edge to reach.
- The compiler gives no counter to a branch whose running follows from
  others', so a branch can be missing from the list.
- An integer from `env.fuzz(u32)` is drawn as raw bits, which have no list
  of other outcomes: only its bounds are tried. A choice (`env.fuzz` of an
  enum or a boolean) is tried whole when it has up to five outcomes, and
  else at its neighbours and its ends.
- The counters are 8 bits wide: an edge that runs 256 times, or a multiple
  of it, between two draws (a loop over a page's bytes) reads as not run.
- The counters are the process's. One directed campaign at a time reads
  them, and it does not look at a run during which another simulator was
  there (`report.edges.mixed`).
- Reading the debug info takes about a second, once in a process. Each draw
  compares every edge in scope: name the files you want explored, not all.
- A path in `edge_scope` is the file under the current directory. A program
  run elsewhere than where it was built is matched by the end of the path,
  which must fit one file only.

### Keeping the corpus

A campaign starts from nothing unless it is given a directory. With
`Options.corpus_dir`, or `TARDIS_CORPUS_DIR=<dir>` in tests, each check
keeps one file there:

- the runs that failed. The next campaign runs them first, and drops
  each once it passes;
- with guided exploration, the corpus and the coverage it reached, so
  the next campaign goes on where this one stopped;
- with directed exploration, the runs that reached a target first, and
  which runs were made.

From [`src/tests/corpus_test.zig`](../src/tests/corpus_test.zig):

```zig
        tardis.check(gpa, combinationLock, .{
            .iterations = iterations,
            .campaign_seed = 0xC0FFEE + c,
            .explore = .guided,
            .determinism_check_every = 0,
            .report = false,
            .shrink = false,
            .corpus_dir = dir,
            .corpus_name = "lock.corpus",
        }) catch |err| {
```

The file is named after the test that called `check`, plus a hash of the
personas, nodes, mode and workers; `Options.corpus_name` overrides that.
In a test the file is read and written through `std.testing.io`. Outside
a test nothing is kept unless `Options.corpus_io` is set. A seed or a
replay token replays without the directory.

With `Options.resume_campaign` (`TARDIS_RESUME=1` in tests) the file
also keeps how far the campaign got. A campaign stopped before its end,
by a job's time limit, a crash or a failure, goes on in the next where it
stopped: the next campaign that is the same one (the same seeds and
salt, iterations, personas and exploration) runs the kept failures
first, then the rest of its iterations, with the seeds an unbroken
campaign gives them. One that ran to its end leaves nothing: the same
campaign again runs no iteration, and says so. Progress is saved every
10 seconds (`Options.resume_save_ns`) and when the campaign stops, on one
worker only (or, for a random campaign, where system-call mode with libc
makes it one). It is off by default because a resumed campaign does not
run again the iterations that passed before, perhaps against other code;
and a resumed campaign does not check `sometimes`, which its earlier part
may have seen true.

For a nightly job, combine them: `TARDIS_PRESET=nightly`, a new
`TARDIS_CAMPAIGN_SALT`, a `TARDIS_CORPUS_DIR` that the job keeps between
runs, and `TARDIS_RESUME=1`. `.github/workflows/campaign.yml` is such a
job: a night cut off by its time limit leaves its salt for the next,
which goes on where it stopped.

### The regressions file

The corpus directory is a cache: a job keeps it between runs, and a
failed run is dropped from it once it passes. `Options.regressions`
names a text file that is meant to be committed instead:

```zig
try tardis.check(gpa, body, .{ .regressions = "test/regressions/wal.txt" });
```

When the check fails, the replay token of the failing run is added to
the file, the shrunk run's where it was shrunk, with its error:

```
# tardis regressions: replay tokens of runs that failed, one a line.
# The check that names this file runs them before its campaign.
# Commit this file; delete a line to retire it.
linux_ext4:0xdf6a29a0c9a4b0b1:8f3c1a2e0d  # error.AssertionFailed
```

Every later check runs the file's tokens before its campaign, and one
that fails fails the check at once, with its line named and without
being shrunk again (under `keep_going` too). A token that passes stays, as a regression test
for the bug it found: a line goes when someone deletes it. Lines that
are empty or begin with `#` are comments, so a line can be annotated
by hand; a token of a persona the check does not run is passed over.
With `keep_going`, every failure the campaign logged is added. Test
programs that fail at the same time and name the same file add their
lines one after the other, under a lock file beside it
(`<file>.lock`, there for the time of one write; do not commit it, and
one left by a check that was killed is given up after five seconds, by
one waiter, under `<file>.lock.break`).

The path is from the working directory, the project's root under
`zig build test`. A token pins a run by its seed and the decisions
that matter, so it fails only while the code draws the same decisions
on the way to the bug: after an edit that adds or removes a draw
before them it may pass though the bug is back
([reproducing.md](reproducing.md), "What must match"), which
`Options.replay_fuzzy` looks around. The file is not read under
`TARDIS_SEED` or `TARDIS_REPLAY`, which run one run.

## 9. Reading a failure and replaying it

A failing check prints the property, the run (iteration, persona, seed),
the last events, and two lines that run it again: one with `TARDIS_SEED`
and `TARDIS_PERSONA`, one with `TARDIS_REPLAY` for the shrunk run.
[reproducing.md](reproducing.md) explains the report, how to take it from
a CI log to your machine, and what must match for the replay to fail the
same way. [trace.md](trace.md) shows how to look at a run as a timeline
instead of reading its last events; with `Options.trace_dir`, or
`TARDIS_TRACE_DIR=<dir>` in tests, a failing check writes that timeline
to a file by itself, and a page to read it on: tasks under their nodes,
faults, what the failure needs and the failing step.

The report then says what the failure needs (experimental): each decision
the shrunk run keeps, in words, and the run beside the nearest one that
passes, from the event where they part. For
[`examples/index_before_data.zig`](../examples/index_before_data.zig):

```
tardis: what the failure needs (virtual time, task, decision; * told it from the nearest run that passes):
    0.000000000s  t0   this run may have faults of a class: torn_write; then switch_to
    0.000000000s  t0   this run may have faults of a class: metadata_loss
  * 0.000000000s  t1   what a crash leaves of what was not synced; then crash power_loss
tardis: the two runs, the same for 23 events:
  this run                                                       | without *
  0.000000000s t1   crash 0 0 1 power_loss                       | 0.000000000s t1   crash 0 0 0 power_loss
  ...
  fails: AssertionFailed                                         | passes
```

The nearest run is found by running the failure again without each
decision: of those that pass, the one that goes the same way for longest.
An input or a setting of the whole run is named only when nothing else
tells the two apart. `ShrinkReport.explanation` has the same from code
(`Options.explain = true` when the failure is not printed). A decision
that is needed is not always the cause: a race needs the switch that
exposes it, and the bug is the missing lock.

From code, `Options.seed` and `Options.replay` do what the variables do.

A panic or a fault in the code under test ends the process with no
report; a `check` still prints the run it happened in and its replay line
before the process ends ([reproducing.md](reproducing.md), "When the
code under test crashes").

## 10. The history checkers

Some properties are about a whole history of operations, not about one
moment. Record the history as the test runs, then hand it to a checker.

### Linearizability: `tardis.lin`

Each client records what it asked (`invoke`) and what it was told (`ok`,
or `failed` when the operation certainly did not happen). An operation
left without an answer may or may not have taken effect, and the checker
allows for both. From
[`examples/lin_register.zig`](../examples/lin_register.zig):

```zig
const History = lin.History(lin.Register);

/// Tries to take the register (swap 0 for its own number), then reads it.
fn client(reg: *Register, history: *History, id: u32) Io.Cancelable!void {
    const mine: u64 = id + 1;
    const swap = history.invoke(id, .{ .cas = .{ .from = 0, .to = mine } }) catch return;
    // An operation that failed is left without an answer: it may or may
    // not have taken effect, and the checker allows for both.
    if (reg.cas(0, mine)) |won| history.ok(swap, .{ .cas = won }) else |_| {}

    const look = history.invoke(id, .read) catch return;
    if (reg.read()) |value| history.ok(look, .{ .value = value }) else |_| history.failed(look);
}
```

At the end of the body:

```zig
    try lin.expectLinearizable(env.allocator, lin.Register, &history, env.sim.config.report);
```

It fails with `error.NotLinearizable`. `lin.Register` and `lin.Kv` are
ready-made models. A model of your own is a type with `State`, `Input`
and `Output`, and `init`, `step` and `hash` functions; the comment at the
top of `src/check/lin.zig` gives the contract.

#### Across crashes

To check a store across a power loss, record the crash in the history
(`history.crash(node)`, just before `env.crashAndReboot` or
`env.crashNode`) and give the model a `crash` function. It returns the
`i`-th state a crash may leave (`i` = 0, 1, ...) and null after the last
one, and the checker tries each. `lin.Log` is a ready-made one for a log
that acknowledges before its data is durable: a crash keeps what was
synced plus any prefix of the rest. Operations still pending on the node
that crashed are cut off: they took effect before the crash or never.
Record the node with `history.invokeOn(node, client, input)`. An
operation whose `write` or `fsync` failed should be left pending, not
`failed`, because its data may still reach the disk. The test in
[`src/tests/crashlin_test.zig`](../src/tests/crashlin_test.zig) checks
a log this way. A model with `crash` cannot have `partition`: the whole
history is checked at once (revision 193; experimental,
[stability.md](stability.md)).

#### Recorded through the simulator

Tasks on different nodes that share a history in test memory share memory
the simulator does not see. With `tardis.exhaustive`'s `reduce`, two
operations on different nodes may then be run in one order only. Record
the history through the simulator instead:

```zig
var history = lin.History(lin.Kv).initRecorded(gpa, env.linRecorder());
```

Each event is then an event of the run: `reduce` never reorders steps
across one, `merge` compares states with the history so far, and
`lin.check` refuses (`error.HistoryMisrecorded`) a history kept from an
earlier run or iteration, or used once its run is over. Inputs and
outputs are hashed by what they hold, so they must hold no float, cycle
or untagged union, unless the model gives `hashInput` and `hashOutput`
(revision 194; experimental, [stability.md](stability.md)).

### Random operations: `tardis.workload`

`tardis.workload.run` writes the workload itself (experimental). The test
gives a model, as for `tardis.lin`, and says how the code under test makes
one operation; TARDIS draws sequences, makes them, and checks every
answer. From [`examples/workload_kv.zig`](../examples/workload_kv.zig),
a store that keeps its values in memory and a log on the disk:

```zig
const Model = struct {
    pub const State = [keys]?u8;
    pub const Input = union(enum) {
        put: struct { key: u2, value: u8 },
        delete: u2,
        get: u2,
    };
    pub const Output = union(enum) { done, value: ?u8 };
    // init, hash and step, as any model of tardis.lin has, and
    /// A crash leaves one state: the one it found.
    pub fn crash(s: State, _: u32, i: u32) ?State {
        return if (i == 0) s else null;
    }
};
```

```zig
    try tardis.workload.run(env, Model, &store, .{ .crashes_max = 2 });
```

`store` has `apply(io, input) !Output`, which makes one operation, and,
since crashes are asked for, `restart(env) !void`, which opens the store
again from the disk. A failure is shrunk to the operations it needs, and
the report prints them:

```
tardis: workload: the operations of the shrunk run:
  #0    client 0   [1, 2]  .{ .put = .{ .key = 0, .value = 0 } } -> .{ .done = void }
  #1    client 0   [3, 4]  .{ .delete = 0 } -> .{ .done = void }
  crash of node 0 at 6
  #2    client 0   [8, 9]  .{ .get = 0 } -> .{ .value = 0 }  <-- cannot be placed
```

`.tasks` makes several tasks do operations at once; the answers must then
fit some order of them (linearizability). A crash comes at a drawn file
operation, so in the middle of an operation too: that one may have taken
effect or not. Give keys and values small types (`u2`, not `u64`), or
declare `generate` on the store's type, so that operations meet on the
same key. An error from `apply` fails the check; when the check injects
errors, `.errors = .unknown` lets the operation have happened or not.

### Transactions: `tardis.elle`

Each transaction records what it read and wrote, and the checker looks
for a cycle of dependencies between transactions. From
[`examples/write_skew.zig`](../examples/write_skew.zig):

```zig
    const start = ctx.history.begin();
    // ... the transaction runs, filling `ops` with what it read and wrote:
        ops[k] = .{ .read_reg = .{ .key = k, .value = s.values[k] } };
    ops[doctors] = .{ .write = .{ .key = me, .value = me + 1 } };
    // ... and ends:
    ctx.history.finish(start, if (committed) .committed else .aborted, &ops) catch {};
```

At the end of the body:

```zig
    try elle.expectSerializable(env.allocator, &history, .{}, env.sim.config.report);
```

It fails with `error.TransactionalAnomaly`.

A store that promises less is held to what it promises:

| `elle.Options.level` | Refuses, beyond the levels below it | Allows |
|---|---|---|
| `.causal` | a read that misses what its client, or anything it read from, had seen or written; a part of a transaction | lost updates, clients that disagree on the order of two unrelated writes |
| `.convergent_causal` | two orders of conflicting writes | lost updates, long forks |
| `.snapshot_isolation` | lost updates, long forks | write skew |
| `.serializable` | write skew | |

`.realtime = true` adds, at every level, that a transaction comes after
those that had ended when it began. For causal consistency, say which
client made each transaction, or there is little to check:

```zig
    ctx.history.finishIn(client, start, .committed, &ops) catch {};
    // ... and at the end:
    try elle.expectConsistent(env.allocator, &history, .{ .level = .causal }, env.sim.config.report);
```

A transaction whose outcome its client never learned is `.unknown`: it
counts once somebody has seen it. Values must be unique per key, and what the
store held at the start is a transaction too.

In a report `ww` is a write after a write, `wr` a read of a write, `rw` a read
that missed a write, `so` the order of one client, `rt` real time, and `wx`,
under snapshot isolation, two writers of one key of which the first began
before the second had ended, and so had to end before it began.

### A TLA+ specification: `tardis.tla`

Where a design has a specification in TLA+, runs of the program can be held
to it. The body records events, and after the check TLC looks for a
behaviour of the specification that has them in their order:

```zig
var traces: tardis.tla.Traces = undefined;

fn body(env: *Env) !void {
    var t = traces.begin(env);
    defer t.end();
    // ... where a client takes the lock:
    t.event("acquire", .{ .who = me });
}

test "the lock does what its design says" {
    traces = .init(std.testing.allocator);
    defer traces.deinit();
    try tardis.check(std.testing.allocator, body, .{});
    try traces.expectAllowed(std.testing.io, .{
        .module = "LockEvents",
        .spec_dir = "spec",
        .config = "CONSTANT Clients = {1, 2}",
        .jar = "tools/tla2tools.jar",
    });
}
```

`spec/LockEvents.tla` extends the specification and says what an event is
there:

```tla
---- MODULE LockEvents ----
EXTENDS Lock
TardisStep(e) ==
  \/ e.event = "acquire" /\ Acquire(e.who)
  \/ e.event = "release" /\ Release(e.who)
====
```

Each step is also held to `[Next]_vars` of the specification: `.next` and
`.vars` name them if they are called otherwise, and `.next = null` leaves
that out. Record an event where the step takes effect, not where the caller
hears of it. A step of the specification that no event stands for goes into
`TardisHidden`, with `.hidden = true`
([`test/tla/LeaseQuiet.tla`](../test/tla/LeaseQuiet.tla)). A refused run is
printed up to the event that is not allowed, with the token that replays
it. TLC comes from the TLA+ project's releases and needs Java.

### Costs: `tardis.ledger`

Virtual time and byte counts are deterministic, so a performance property
can be asserted like a correctness one. `tardis.Histogram` records
samples and answers quantiles in parts per million. From
[`src/tests/chaos_test.zig`](../src/tests/chaos_test.zig):

```zig
        const t0 = ctx.now(ctx.io);
        if (roundTrip(ctx.io, ctx.primary, text, &out)) |_| {
            ctx.latency.record(ctx.now(ctx.io) - t0);
        } else |_| {}
```

```zig
        try env.always("healthy p99 write latency is under 50 ms", latency.quantile(990_000) < 50 * std.time.ns_per_ms);
```

`env.stats()` has the run's counters (bytes written and read, syncs,
network bytes, datagrams), and `env.flushedBytes()` the bytes that
reached the media. The same file compares the two for write
amplification with `tardis.ledger.ratioPpm`.

### Hostile peers: `tardis.peer`

A server that speaks a protocol to the network (HTTP/2, HTTP/3, QUIC, DNS,
a database's wire protocol) is attacked by whoever connects to it.
`tardis.peer` is that attacker, written once per protocol and then
reused by every test. It is experimental (docs/stability.md). You
describe the protocol as a type:

```zig
const H2 = struct {
    pub const Message = union(enum) { headers: ..., rst_stream: ..., settings: ..., raw: ... };
    pub fn encode(msg: Message, w: *std.Io.Writer) std.Io.Writer.Error!void { ... }

    // Optional:
    pub const preface: []const u8 = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    pub const length_fields: []const tardis.peer.LengthField = &.{.{ .offset = 0, .bytes = 3 }};
    pub fn replyLength(bytes: []const u8) ?usize { ... } // frame the server's replies
    pub fn classify(frame: []const u8) tardis.peer.Reply { ... } // GOAWAY is terminal, DATA application
    pub const attacks = struct {
        // Every pub declaration here is a recipe; keep helpers outside.
        pub fn rapid_reset(p: anytype) !void { ... }
    };
};
```

`Message` is generated from the run's decisions, as `env.fuzz` does, so
every attack shrinks and replays. Then a test connects, attacks and
judges:

```zig
var p: tardis.peer.Peer(H2) = undefined;
try p.connect(env, 1, 8443, .{});
defer p.finish(); // a second call does nothing
try p.attack(); // generated, mutated, split and flooded frames, and the named attacks
p.finish();
try p.expectBounded(.{ .heap_growth_bytes_max = 192 * 1024 });
try p.expectClosedAfterViolation(.{ .codes = &.{1} }); // PROTOCOL_ERROR
try p.expectQuietAfterTerminal();
try tardis.peer.expectServes(env, "an honest client is still served", 100 * std.time.ns_per_ms, honestRequest, .{env});
```

The primitives an attack is written with: `send` (a message), `sendRaw`
(bytes), `sendMutated` (a message with one byte-level change: a flipped
bit, a boundary byte, cut short, extended, a range repeated or removed,
or a length field set to 0, its maximum or one off), `sendSplit` (cut at
drawn places, for a parser that expects whole frames), `flood` (one
message many times), `drip` (a byte at a time: slowloris), `draw` (a
number from the run's decisions) and `violated` (what was just sent is a
protocol violation, for `expectClosedAfterViolation`).

**The random campaign is shallow for stateful protocols.** Each generated
message is drawn on its own and a flood repeats the same bytes, so a
sequence that only works in order (stream ids that increase, a
handshake before data, a hundred open streams) is not reached by chance.
Write such sequences as named attacks; the campaign then draws them
among its steps, and mixes generated frames around them.

The oracles:

| Oracle | What it fails |
|---|---|
| `expectBounded` | the server node's heap grew past a limit at its peak since `connect` (even if it was freed again, and across a crash of the node), or faster than the bytes sent; or the server sent back more than a ratio of what it received (QUIC's anti-amplification limit is 3), checked from the first byte |
| `expectClosedAfterViolation` | after `violated`, the server did not end the connection (a terminal frame, a close, a reset) within `within_ns` and before the peer half-closed; or ended it with a terminal frame whose code is not in the list. `finish` waits up to `close_wait_ns` for the ending before it half-closes, so keep `close_wait_ns` at least `within_ns`. A violation counts only before the campaign's first step: after arbitrary bytes, a correct server may have framed it as part of an earlier frame |
| `expectQuietAfterTerminal` | an application frame came after the server's GOAWAY or CONNECTION_CLOSE: in arrival order over a stream; by `Reply.sequence` within each `Reply.space` (a QUIC packet-number space, a connection) where frames carry one, which over datagrams, which reorder, is the only order judged |
| `expectServes` | an honest client's request, run as its own task, did not complete without an error in time: the attack starved the server |

Every allocation on the server's node counts against `expectBounded`,
whoever made it: keep other clients and the test's own memory off that
node. Several peers on one server node each measure from their own
`connect` (`Env.heapWatch`). The reply ratio is exact on a stream; over
datagrams, duplication makes the server receive more than the peer sent,
and loss or corruption hides replies, so judge amplification with those
faults off.

Over datagrams (`.transport = .datagram`), turn
`FaultOptions.datagram_corrupt_ppm` on for the other oracles: the network
then damages packets both ways, so a server that acts on a packet it did
not authenticate is found, and `classify` must check a reply before it
believes it.

[`examples/h2_server.zig`](../examples/h2_server.zig) is an HTTP/2 server
(real framing, a subset of HPACK; its comment lists what the subset
leaves out) with three bugs that can be planted: rapid reset
(CVE-2023-44487), a CONTINUATION flood and an HPACK bomb. Each is found
by its named attack, judged by the heap bound alone; rapid reset is also
found by the random campaign, which draws the named attacks among its
steps; a fourth variant that ignores a misplaced CONTINUATION fails the
violation oracle. The fixed server passes every attack, a legal client
at its stream limit, and 200 runs of the campaign.
[`src/tests/peer_test.zig`](../src/tests/peer_test.zig) is a QUIC-shaped
handshake over datagrams that breaks the three-times amplification
limit, and its fix, over a corrupting network.
[`test/termancy.zig`](../test/termancy.zig) points the peer at a real
server, termancy's web terminal (HTTP/1.1 and WebSocket), and its SSH
server before login: no socket opens without the token; the campaign
found that a spurious wakeup dropped a browser's connection before its
request was read; and a stalled packet header made the SSH server set
aside the 256 KiB it claimed, for each connection that had not logged
in.

What this does not see: CPU time (the simulation has none; count work
with `tardis_sec.work` and the security layer's amplification ledger),
timing side channels, and cryptography. TLS is not simulated: test the
protocol layer under it, as these examples do. A clean campaign is
evidence about the attacks it generated, not a proof that there are no
others.

### Services that fail: `tardis.services`

What a client of an HTTP service gets wrong is seldom the answer 500. It
is the answer that does not say whether the work was done: the connection
closed after the request went out, the 504 of a proxy whose server went on,
the 200 with an error in it. `tardis.services` has two services that fail
so (experimental), spoken to over the simulated network by the client as it
is. From [`examples/http_retry.zig`](../examples/http_retry.zig):

```zig
var bank: Bank = .{};
const api = try tardis.services.Http.start(env, 1, &bank, Bank.handle, .{});
// api.url is http://10.0.0.2:80
...
try env.always("a customer is charged once", bank.charged[customer] == 1);
```

`Bank.handle` is `fn (*Bank, *const Request, *Response) !void`. It is not
run for a request that is refused, and what it keeps is the service's
state, where the test looks for what was really done.

| `Faults` | Done? | What the client sees |
|---|---|---|
| `refuse_ppm` | no | 500, 502 or 503 |
| `rate_limit_ppm` | no | 429 and `Retry-After` |
| `lose_ppm` | yes | the connection closes without an answer |
| `error_after_ppm` | yes | 500, 502 or 504 |
| `cut_ppm` | yes | the body ends before its length |
| `slow_ppm` | yes | the answer, up to `slow_ns_max` late |
| `hang_ppm` (off) | yes | nothing, on a connection that stays open: a client without a timeout ends as a deadlock |
| `close_idle_ppm` | yes | the answer, and a kept connection that is closed all the same |

They are the run's decisions, as other faults are: a failing run shrinks to
those it needs. For one method and target at most `in_a_row_max` (2) of the
failures follow each other, so a client that goes on trying gets through:
give it more tries than three, since a request can also be lost on a
connection just closed, and another client's success begins the count anew.
`Faults.none` has none. An answer without a body to cut, a 204 or that of a
`HEAD`, is lost whole instead. After a crash of the node, `restart` starts the service again; its
state is still there.

`tardis.services.ObjectStore` speaks the part of S3's interface that most
programs use (path style, signatures not looked at): objects with ranges
and conditions, copies, deletes, lists in pages, and uploads in parts. It
fails as above, with S3's own errors: 503 `SlowDown`, 500 `InternalError`,
and for a copy or the end of an upload in parts **200 with the error in the
body**, done or not. A page of a list may hold fewer keys than it could
(`short_page_ppm`). `get` and `put` are the test's own way to the objects,
and `changes` counts the writes.
[`examples/object_lock.zig`](../examples/object_lock.zig) takes a lock with
`If-None-Match: *`; when the answer is lost, the second try is refused with
412, and a client that believes it has a lock that nobody gives back.

What the store does not know it answers with 501 and does not do: a
parameter of the query, a condition or a copied part that is not named here
(`GET ?tagging`, `If-Modified-Since`). What an object is besides its bytes
is not kept, so an answer has no `Last-Modified` and no type, and a part of
an upload may be smaller than S3's 5 MiB. Not simulated at all: TLS (an
`https` client needs a plain address here), HTTP/2, versions, access rules
and signatures, and a request whose `Content-Encoding` std does not know
(`br`, `aws-chunked`), which is answered 400.

Two things to know when the client is Zig 0.17's `std.http.Client`. A body
that ends before its declared length is no error to it: compare the length
yourself. And after a 204 or a 304 it waits for a body that never comes,
until the service closes the connection (`idle_ns`, 20 to 40 seconds):
`request.reader.state = .ready` before `deinit` avoids it.

## 11. System-call mode, in brief

Everything above is the default mode, `.std_io`: the code under test does
its I/O through the `Io` it is given. Code that cannot take an `Io` (a C
library, Zig written against the kernel) can be tested in system-call
mode instead:

```zig
try tardis.check(gpa, body, .{ .mode = .syscalls });
```

It exists on Linux x86_64 only (kernel 5.11 or later), simulates fewer
things, and fails the run with `error.StraySyscall` on a call it does not
answer. Elsewhere `check` returns `error.SyscallModeUnsupported`;
`tardis.syscallModeAvailable()` lets a test skip. The body still has
`env.io` and `env.dir`, on the same simulated files.
["Choosing a mode"](../README.md#choosing-a-mode) in the README has the
table of what is simulated and the list of limits.
[`examples/syscall_rename.zig`](../examples/syscall_rename.zig) is a
worked example, and [c-libraries.md](c-libraries.md) is the guide to
testing a C library this way.

A node is one process unless the test starts more. `env.spawnProcess(node,
function, args)` starts a process of its own on `node`: its own
descriptor numbers, its own `getpid`, and POSIX record locks that
conflict with every other process's, sharing the node's files and page
cache. `env.killProcess(p)` kills it alone, as `SIGKILL` would: its
threads stop wherever they are, its descriptors close and its locks go,
and what it wrote stays in the page cache while the node's other
processes run on. The process is alive until its exit, which closes
what it had open, has run; one whose last task returns exits the same
way. Files, sockets and pipe ends it opened through `env.io` close too, in
any mode; a file the test opened and gave to the process stays the
test's. Programs it had spawned run on, and nobody has to wait for them.
Memory a killed process allocated is no leak: a heap it allocated from
(`env.allocator`, say) is then not leak-checked for the rest of the run.
Do not use a file or socket handle a process left behind, not even to
close it: it may be another's by now, as a descriptor number may. That is how to test a process recovering what a dead
peer left, a SQLite hot journal or WAL say, without a crash taking
every process at once. From
[`src/tests/sysmode_test.zig`](../src/tests/sysmode_test.zig):

```zig
    const a = try env.spawnProcess(0, processHolds, .{});
    sleepsMs(5);
    // ...
    env.killProcess(a);
    sleepsMs(5);
    try testing.expect(!env.processAlive(a));
```

To have it die at a point the seed draws, in the middle of its own work,
arm the crash for the process: `env.crashAt(.{ .process = p })` counts
only `p`'s file operations and kills it, as `killProcess` does, as the
drawn one begins. The node and its other processes run on, and
`crashCount` does not count it.

In the default mode, `TARDIS_TRAP_SYSCALLS=1` (or `Options.trap_syscalls`)
on the same platform fails a run that makes a real system call, and names
the call. It is a cheap way to learn that some code escapes the
simulation.

## 12. What is not simulated

- **Real threads.** Code that calls `std.Thread.spawn` runs outside the
  simulation and is not made deterministic. Use `io.async`,
  `io.concurrent` and `std.Io.Mutex`. [threads.md](threads.md) has the
  reasons and what to do instead.
- **I/O that does not go through `std.Io`**, in the default mode: a
  direct system call, a C library doing its own I/O.
- **A `std.Io` the code keeps for the whole process.** A real
  `std.Io.Threaded` held in a global (one blocking `Io` for a library's
  files, say) is outside the simulation, and so is what it keeps from one
  run to the next. Its random generator is seeded from the system once
  and goes on, so a run and its repeat draw different bytes from it, and
  `check` fails with `error.NonDeterministic` or a replay does not come
  back. `env.reseedThreaded(&threaded)` at the start of the body draws its
  generator from the run's seed instead. It covers the generator a thread
  that is not a pool thread of any `std.Io.Threaded` uses, as the thread
  running a check usually is; the threads of `threaded`'s own pool keep
  theirs, and `randomSecure` still asks the system. With
  `Options.workers` above 1 the workers share the one generator, so it
  makes runs repeat only on one worker. Better still, pass the code
  `env.io` in tests.
- **Shared memory between tasks.** Tasks switch only at `std.Io` calls,
  so plain memory shared between them never changes under a task that
  makes no call. `tardis.atomic.Value(T)` is a drop-in for
  `std.atomic.Value` whose operations are scheduling points; with
  `Options.atomics = .c11` its orderings mean what C11 says they do.
- **`std.Io` operations the simulator does not model.** Such a call gets
  an error and never reaches the real system. `env.refusedCalls()` lists
  them, and a failure report names them.
- **The real filesystems and networks.** The personas and the network
  are models. [qualification.md](qualification.md) lists what each has
  been compared with, and the known limits.

A green run means that no run broke a property you stated, across these
seeds, inputs and personas. It does not mean the program has no bugs.

---

TARDIS also has an optional security layer, which this guide does not
need: see [security.md](security.md).
