# Real threads

## The decision

TARDIS does not simulate operating-system threads, and will not map them
onto simulated tasks.

Code that starts a thread with `std.Thread.spawn`, or that does I/O
without going through the `std.Io` it was given, is outside the
simulation. The simulator does not schedule it, does not inject faults
into it, and cannot replay it. A run that contains such code is not made
deterministic: the same seed can give different results, and a replay
token may not bring a failure back.

This is `plan3.md` D5, decided as "document, do not map".

## Why

Every task of a run is a fiber on one thread. The simulator picks which
task runs next from the seed, and switches only at `std.Io` calls. That is
what makes a schedule something a seed can name.

A real thread is scheduled by the kernel, at any instruction, with timing
no seed controls. It shares memory with the tasks, and shared memory
between tasks is not modelled except through `tardis.atomic.Value`. Its
system calls go to the real kernel: the real clock, the real disk.

In the default mode nothing stops this. `std.Thread.spawn` inside a test
body starts a thread, the run goes on, and the report says nothing about
it unless one of the checks below is on.

## What to do instead

Write the code against `std.Io`, as the rest of the simulation asks:

- Take an `io: std.Io` parameter and pass it down. In a test it is
  `env.io`; in production it is whichever implementation you run on, and
  one backed by real threads gives you real threads there.
- Start work with `io.async(function, args)` and `await` the future, or
  with `io.concurrent` when the work must be able to run while the caller
  waits. Under TARDIS both make simulated tasks (`io.async` may also run
  the function at once, in the caller: `Options.async_inline_ppm`).
  `std.Io.Group` does the same for many tasks.
- Lock with `std.Io.Mutex` and wait with `std.Io.Condition`. Under TARDIS
  a task that waits for one is blocked, the others run, and a run where
  every task is blocked fails as a deadlock.
- For atomics that tasks share, use `tardis.atomic.Value(T)`. Its
  operations are scheduling points, so the interleavings around them are
  explored.
- For time, sleeping, random bytes, files and sockets, use `io`.

Then every interleaving the simulator can produce is one a seed names.

## Where tasks switch

The simulator switches tasks only at a scheduling point. Every `std.Io`
operation that can block or that the simulator models is one: a file or
socket operation, a sleep, `async`, `concurrent`, `await`, a group's
calls, `checkCancel`, a futex wait or wake. So is every operation of a
`tardis.atomic.Value`, and `tardis.yield()` (except in a thread the code
under test starts in system-call mode: there `tardis.yield()` does
nothing, and the thread switches at its system calls).

These are not:

- **An uncontended `std.Io.Mutex`.** `lock` is a compare-and-swap in the
  caller and reaches the `Io` only when the mutex is already held;
  `unlock` reaches it only when the lock has been contended (some task
  had to wait for it since it was last free). A lock taken and given
  back with no other task in the way is two atomic instructions the
  simulator never sees. (`std.Io.Condition.wait` always reaches it; `signal` and
  `broadcast` only when a task waits.)
- **`now`, `clockResolution`, `random` and `randomSecure`.** They are
  answered on the spot.
- **`std.atomic.Value`, plain memory, and anything else in the caller.**

Code whose tasks share memory under locks, with no file or network call
between, gives the simulator nowhere to switch: each task runs to its end
before the next starts, and a test of it passes while testing nothing.
The sign is a run of several tasks with few events in its trace, and a
`check` that passes says so:

```
tardis: warning: in 30 runs with the body and two or more other tasks, no task besides the body was switched away from before its end: each ran from its start to its end with no other task in between
```

It is printed when every run with the body and at least two other tasks
ran those others one after another, none of them stopping (to wait, or
switched away from) before its end while another ran. Daemons
(`Env.spawnOn`, chaos's healer and nemesis) are left out of both counts.
`Options.interleave_report` gives the counts. Forked iterations
(`Options.fork`) are not counted.

The warning is a floor, not a measure. One stop by one task in one run
silences it for the whole check: a worker that waits at a start gate, or
makes a single file or socket call outside its lock and is switched away
from there once, counts as interleaved, though its locked section still
runs from end to end every time. And the body's own steps are not
looked at: a body that yields between accesses the workers share still
gets the warning. A check that does not warn may still test nothing
between two lock holders. A
`tardis.yield()` where a switch could matter (after taking a lock, before
giving it back, between two accesses another task could come between)
gives the simulator the choice; so does `tardis.atomic.Value` for the
atomics.

**Which memory model** (revision 217, experimental). `Options.atomics` says
what the orderings given to `tardis.atomic.Value` mean:

- `.tso`, the default, is x86: a store weaker than `.seq_cst` may be seen
  late by the other tasks, and nothing else is out of order.
- `.c11` is what the orderings promise and no more, as compilers and ARM
  processors take them. A `.monotonic` load may read an older value than
  the last one stored, though the task has already seen something stored
  after it; two stores of one task may be seen by others in the other
  order; a store may be overtaken by another thread's, made before it; and
  `cmpxchgWeak` may fail without a reason. A `.release` store and an
  `.acquire` load that reads it rule this out for all that came before the
  store. So a flag raised with `.monotonic` where `.release` is needed is
  found, which no x86 machine shows.

With `.c11`:

- **Use the types of `tardis.sync`**: `Mutex`, `RwLock`, `Event`,
  `Condition`, `Semaphore` and `Queue`, each with std's methods. What
  reaches the `Io` (a spawn, an await, a sleep, a file or a socket) orders
  what the tasks have seen, and so do these. std's own do their work with
  atomics when nobody waits, and make no call: what one task hands to
  another through a `std.Io.Mutex`, `Event` or `Queue` would seem
  unordered, and a correct program could fail. So could one that orders
  its tasks by a `std.atomic.Value`.
- A read-modify-write, and a compare and swap that fails, may read an old
  value too; no two read-modify-writes read the same one, so a counter
  loses nothing.
- It is C11 as repaired by Lahav and others (RC11, 2017), with C++20's
  release sequences: an acquire load orders if it reads the release store
  or a read-modify-write after it, not a later `.monotonic` store of the
  same thread. One outcome that ARM allows is left out: two threads that
  each read what the other stores only after its own load (load
  buffering). A pass does not rule that out.
- An atomic in memory used again starts anew if the memory is a task's
  stack or `env.allocator`'s. In another allocator's, one that begins with
  the value the last one there ended with may show that one's old values.
- The last 8 values of an atomic can be read, of 1,024 atomics in a run; an
  operation on any other orders everything, which only hides bugs.
- Ordinary memory is not part of it. That two tasks use it without an order
  between them is for the race detector ([security.md](security.md)).

**Locks that are scheduling points** (revision 187). `tardis.sync.Mutex`
and `tardis.sync.RwLock` are `std.Io.Mutex` and `std.Io.RwLock` with a
scheduling point before each acquire and after each release, and the
same methods, so they replace the std ones field for field. So do
`Event`, `Condition`, `Semaphore` and `Queue` (revision 217):

```zig
const Counter = struct {
    lock: tardis.sync.Mutex = .init,
    value: u64 = 0,
};
```

With them, code whose tasks share memory under locks and make no other
call is interleaved between its critical sections: a read in one section
and the write in another (a lost update), a reader that drops a shared
lock to take the exclusive one, a worker pool that hands work out under
a lock. `tardis.sync.point(io)` is `tardis.yield()` for code that has an
`Io` and no `Env`. Outside the simulator all of it is the std lock and
nothing more. A point is never inside the lock's own code: what is
tested is the code between the locks, not the lock.
[`src/tests/sync_test.zig`](../src/tests/sync_test.zig) has each of
those bugs hidden behind a std lock and found behind these, under the
random and the PCT schedule, and an `Io.Group` worker pool whose queue
is closed, drained, and canceled with members holding or waiting for a
lock. `tardis_sec.CheckedMutex(class)` and `CheckedRwLock(class)` are
the same locks with lock-order checking ([security.md](security.md)).

A task canceled while it waits on a futex that has been woken keeps the
wake, as std's own implementations do: the wait returns, and the
cancelation is delivered at the task's next cancelation point. Until
revision 187 the simulator returned `error.Canceled` there and the wake
was lost, which made a correct lock or queue look deadlocked.

More switch points are not always better for finding a bug. A user of
TARDIS whose bug needed one task to stay out while others did three
transactions found it in 1 to 37 seeds with three yields under the
random schedule, and needed about 1,500 when every lock and allocation
was a yield: with more points, a long stretch with no switch to one task
is less likely. The PCT schedule (`Options.schedule = .pct`), which
holds a task back by priority rather than at each point, found it in 4
to 26 either way. Run ordering tests under both.

## What tasks share

Every task of a run is a fiber on the one thread that runs the
simulation, so whatever belongs to a thread belongs to all of them:

- **The thread id.** `std.Thread.getCurrentId()` gives every task the
  same number. Code that keys something by it (a re-entrant lock's
  owner, a per-thread table) takes two tasks for one, under simulation
  only. `tardis.threadId()` gives each task its own number (and is
  `std.Thread.getCurrentId()` outside a simulation): use it where the
  code asks, or behind a seam the test sets. A run's first task has
  `0x2000_0000` and each task spawned the next, the same for a seed every
  time; the body of a `check` is the second task, while in the loop form
  (`tardis.sim`) it is the first, so the numbers differ by one between
  the two.
- **`threadlocal` variables.** One copy for every task, so state one task
  keeps in them is seen and changed by the others. Name the ones that
  matter in `Options.task_locals`, and each task has its own copy:

  ```zig
  threadlocal var statement: Statement = .{};

  try tardis.check(gpa, body, .{
      .task_locals = &.{std.mem.asBytes(&statement)},
  });
  ```

  Each task starts with the values the variables had on the thread that
  called `check` when it began, on whichever worker thread the run is
  made, and that thread has its own back when the run ends. A function
  `io.async` runs at once, in its caller (`Options.async_inline_ppm`),
  has its caller's copy, as it would on a real thread. What `setup`
  writes to them the body sees, so a check that names any keeps no warm
  snapshot (`warm_restore`). The
  simulator saves the running task's bytes and puts the next one's in
  their place at every switch, so the cost is the variables' size per
  switch; nothing else of the thread's thread-local storage is touched.
  A variable is named by its bytes on the thread that calls `check`, and
  must be a `threadlocal` of the program (one that is not panics): at most
  64. Linux and Windows (`tardis.task_locals_supported`); elsewhere
  `check` returns `error.TaskLocalsUnsupported`. Not covered: the
  `threadlocal`s of a C library (`errno` in a shared libc, for one), which
  live in that library's own block; and in the loop form (`tardis.sim`)
  the body, which is the thread's own task, keeps the thread's copy, so
  what it writes carries into later iterations. `exhaustive`,
  `traceHash`, `traceJson` and the loop form take it too, and panic
  where `check` would return the error.

In system-call mode a thread the code starts (`std.Thread.spawn`,
`pthread_create`) is a task with its own thread pointer, so it has its
own `threadlocal` variables and its own thread id from `gettid`.

Two things that look like exceptions and are not:

- `Options.workers` runs a campaign on several real threads. Each has its
  own simulator, and no run is shared between them. The result does not
  depend on the count. (In system-call mode with libc they are processes:
  [c-libraries.md](c-libraries.md), section 5.)
- `Options.mode = .syscalls` answers the threads the code starts, but
  does not run them as real threads: each `clone` of a thread becomes a
  simulated task on the one real thread, and the seed decides when it
  runs (`src/sim/systhread.zig`). It needs Linux x86_64 with the FSGSBASE
  instructions (Linux 5.9); without them, starting a thread is a stray
  call. What happens between two system calls is the next section.

If some code cannot take an `Io` and must start threads (a C library with
its own worker pool), system-call mode on Linux x86_64 runs those threads
as tasks, with the limits above. Elsewhere TARDIS cannot test its
concurrency: test the parts around it, and keep the threaded part behind
an interface the test can replace.

## Threads between two system calls

In system-call mode a thread runs alone from one system call to the next.
Two things about that (revision 215, `src/sim/sysstep.zig`):

**Stopping a thread between two instructions** is off by default, and on
with a probability:

```zig
try tardis.check(gpa, body, .{ .mode = .syscalls, .thread_preempt_ppm = 200_000 });
```

Each time a thread goes on after a system call, the seed then decides
whether it is stopped, and after how many instructions (up to
`thread_preempt_instructions`, 10,000 unless you say otherwise; few are as
likely as many). Another thread runs there. That is how an update made
without its lock is lost, and how a lock-free structure with a mistake in
it breaks. What to know:

- Each instruction before a stop costs about a microsecond. Lower the
  probability before the number of iterations.
- It is one processor's order: threads take turns, and each sees what the
  others wrote at once. What another processor may see out of order is not
  explored this way (`tardis.atomic.Value` does it, for code that can use
  it, with `Options.atomics = .c11`).
- The test's own body, and tasks of `env`, are not stopped so.
- A replay counts instructions, so the program has to make the same ones
  again. Code that keeps something from one run to the next (an
  allocator's cache, a table filled at first use) may not; `Options.prime`
  helps with what is set up once.
- `exhaustive` and `verify` do not use it.
- A thread is stopped wherever it is, also while it holds a lock of the
  whole process. If the body then returns without joining it, the thread
  never goes on, and whoever wants that lock next, the test itself
  included, waits for ever. So join every thread, also when the body
  fails (`defer`), or give threads an allocator the test does not use:
  `std.testing.allocator` has such a lock, `env.allocator` has none.

**A thread that waits by reading memory** (a spin lock, `while (!ready) {}`)
is recognized: when it has run for a while without a system call and is
found to repeat the same state, with nothing new in its registers, on its
stack or in the memory it reads, the others run, and it looks again when
one has. If no other can run, that is a deadlock, and reported as one. This
needs no option, and works for the test's body too once a thread was
started. A loop that also counts its turns repeats no state, and one that
looks through very much memory (100,000 words, say) takes too long to; neither is
recognized: such a run may hang, and says so after ten seconds of
processor time. Looking costs a computation that makes no call, while a
thread is alive, about a fifth more time at worst.

To do this TARDIS takes the signal SIGTRAP and real-time signal 50 for
itself while threads run. A program's own handler for SIGTRAP is kept and
gets the program's breakpoints.

## Signals in system-call mode

With `Options.mode = .syscalls` the program's signal calls are answered by
the simulation (revision 219) and never reach the kernel: `rt_sigaction`,
`rt_sigprocmask`, `sigaltstack`, `kill`, `tkill`, `tgkill`,
`rt_sigqueueinfo`, `rt_sigsuspend`, `pause`, `rt_sigtimedwait`,
`rt_sigpending`, `signalfd`, `alarm`, `setitimer(ITIMER_REAL)`,
`timer_create`, and the masks of `ppoll`, `pselect6` and `epoll_pwait`.
Each simulated process has handlers of its own, each thread its own mask,
and timers run in virtual time.

- A thread sees a signal when it comes out of a system call, when it is
  preempted between two (above), or in a loop that waits by reading memory.
  One that computes for long without a system call sees it later than on
  Linux.
- A wait a handler interrupts returns `EINTR`, or is made again if the
  handler has `SA_RESTART` and the kernel does so for that call. This is
  where programs forget to look.
- `Env.signalProcess` runs the handler of a process that has one, so a
  test can send `TERM` to a real server and watch it shut down.
- Code that waits through `std.Io` (`env.io`) has its handlers run there:
  as it makes such a call, or while it waits in one, which then goes on. The handler
  is called as a function, on the task's own stack, with a `ucontext` of
  which only the mask means anything. `siglongjmp` out of it is not
  supported.
- A child's end sends `SIGCHLD` with its pid and exit status. An ignored
  signal is ignored by the programs a process starts; handlers are not
  passed on, and a process of `Env.spawnProcess` begins with neither.
- A thread, a task of `env.io` and a program begin with the mask of the
  one that starts them, as threads do on Linux: block a signal before you
  start them if only one thread is to wait for it.
- `SIGPIPE` is ignored until the program says otherwise, as Zig's start
  code leaves it.
- At most 1,024 simulated processes can have handlers in one run
  (`Limit.sys_signal_processes`); past that the calls fail with `ENOMEM`.
- A real fault (`SIGSEGV` and the like) still goes to the kernel, whose
  handlers are the whole test's, not one simulated process's: with several
  `workers`, the one set last by any of them. The handler then runs
  outside the simulation. `sigaction` tells each process of its own.
- `ITIMER_VIRTUAL` and `ITIMER_PROF` are stray calls.

## Processes

In system-call mode code under test starts programs as it does on Linux:
with `fork` or `vfork` and `execve`, through a C library's `posix_spawn`,
`system` or `popen`, or `std.process.spawn` of a `std.Io.Threaded`. The
program is the function the test registered under the last part of the
path (`Env.registerProgram`); a name nobody registered is `ENOENT`. For
`system` and `popen` that name is `sh`, called with `-c` and the text,
which glibc's `popen` puts `--` before: take the last argument.

- The program begins with the descriptors that are not close-on-exec.
  `p.stdin`, `p.stdout` and `p.stderr` are its 0, 1 and 2, wherever those
  lead by then. Signals its starter ignores stay ignored, handlers do
  not stay, and its mask is its starter's.
- `wait4` and `waitid` wait for a child, by number, by process group, or
  any; a child's end sends `SIGCHLD`. One whose parent ignores `SIGCHLD`
  leaves nothing to wait for (`std.process.Child.wait` of such a one that
  has ended already says `.unknown`).
- `setpgid`, `setsid`, `getppid` and a `kill` of a group are Linux's.
  `chdir` is a program's own: `Dir.cwd()` of `std.Io` stays the root in
  every one of them, but a path in a system call starts from it.
- `exit_group` ends a program or a child. In a process that a test
  started otherwise it is what it was.

A forked child runs before it calls `execve`, but not as it does on
Linux, since the simulation is one real process:

- **Its parent waits** until the child calls `execve` or ends. One that
  does neither, a server that forks a worker for each connection say,
  holds its parent for good; the run ends as a deadlock, or goes on
  without the parent.
- **The heap and the globals are shared.** What the child changes there
  its parent finds changed. The stack of the thread that forked is the
  child's own copy, as it is on Linux (after `vfork` it is not, there
  either).
- With a C library linked, `fork` is a stray call while the program has
  other threads: the child's copy of the library would take the parent's
  threads for gone. `vfork` and `posix_spawn` work there.
- **A child ends with its parent**, or with the thread that made it, or
  when its parent calls `execve`. On Linux it would go on alone.
- A child must not return out of the test's body or of the function its
  task began with; it is ended there, and the run fails.
- At most 16 programs and children at once: past that `EAGAIN`. A
  program has at most 32 arguments of 2 KiB together, and 256 variables
  of 32 KiB; more is `E2BIG`.
- A program started with `std.process.spawn` through `env.io` has the
  streams it was given at `p.stdin`, `p.stdout` and `p.stderr`. System
  calls on its numbers 0, 1 and 2 are the test's own; a program started
  with `execve` has the same at both.
- `execve` is for a program's first task or a child. In a process that is
  no program, a test's own or one of `Env.spawnProcess`, and in another
  thread of a program, it is a stray call, as are `fexecve`, namespaces and
  `ptrace`; `clone3` is `ENOSYS`, as before.

## io_uring

In system-call mode `io_uring_setup`, `io_uring_enter` and
`io_uring_register` work (revision 221), for `std.os.linux.IoUring`,
liburing or a program's own rings. The queues are real shared memory; what
the requests do, they do to the simulated files, sockets, pipes and clock.

- **Requests complete in any order** the links and `IOSQE_IO_DRAIN` allow,
  chosen by the seed, and none is complete when `io_uring_enter` returns
  unless it was asked to wait. On Linux a request that need not wait has
  mostly completed by then; a program that counts on it is wrong, and
  fails here.
- **A `write` and an `fsync` submitted together and not linked** can go in
  either order, so a crash may lose a write whose `fsync` was reported.
  With `IOSQE_IO_LINK` it cannot.
- **Operations**: reads and writes of all kinds, `FSYNC`, `FTRUNCATE`,
  `POLL_ADD`, `POLL_REMOVE`, timeouts and linked timeouts, `ASYNC_CANCEL`,
  `SOCKET`, `BIND`, `LISTEN`, `ACCEPT`, `CONNECT`, `SHUTDOWN`, `SEND`, `RECV`,
  `SENDMSG`, `RECVMSG` and the zero-copy sends, `OPENAT`, `OPENAT2`, `CLOSE`,
  `STATX`, `UNLINKAT`, `RENAMEAT`, `LINKAT`, `MKDIRAT`, `EPOLL_CTL`,
  `MSG_RING`, `URING_CMD` on sockets,
  `FUTEX_WAIT`, `FUTEX_WAKE`, `WAITID` and `NOP`; multishot accept,
  receive, poll and timeout; provided buffers and buffer rings; registered
  files, buffers and eventfds; `SQPOLL`, `SINGLE_ISSUER`, `DEFER_TASKRUN`.
- **Not there**, a stray call: `SYMLINKAT`, `SYNC_FILE_RANGE`, `FALLOCATE`,
  `FADVISE`, `MADVISE`, `SPLICE`, `TEE`, extended attributes,
  `READ_MULTISHOT`, `FUTEX_WAITV`, `FIXED_FD_INSTALL`; personalities,
  restrictions, registered ring descriptors, resource tags, and buffer
  rings in the kernel's memory; `POLL_ADD` on an epoll descriptor; the
  flags of `preadv2` and `pwritev2` (`RWF_*`); a forked child's use of its
  parent's ring. `IOPOLL`, `NO_MMAP`, `REGISTERED_FD_ONLY` and flags Linux
  added after 6.11 are `EINVAL`.
- **A thread that ends** leaves its timeouts running; what else it submitted
  ends with `ECANCELED` once it could go on, as on Linux.
- Which of two requests that become ready at one instant is served first,
  and which run in a kernel thread, Linux decides by its own timing; here
  the seed does.
- At most 16 rings, 1,024 requests that are not complete and 4,096
  completions without room, over the run. `Options.limits` does not
  change these; a run that reaches one says so.
- A request that is being done has a task of `Options.limits.tasks_max` (64).
  Half of them at most are used for that and the other requests wait their
  turn, but each `FUTEX_WAIT` and `WAITID` has one as long as it waits: with
  more than some sixty at once, raise the limit.
- `std.Io.Uring`, std's event loop, does not compile in the Zig this was
  written with, so it has not been run here.

## What catches an escape

On Linux x86_64, with kernel 5.11 or later, the stray-system-call trap.
Turn it on for one check with `Options.trap_syscalls = true`, or for
every check of a test run with `TARDIS_TRAP_SYSCALLS=1`.

While a run is on, each system call made by the thread that runs the
simulation is intercepted. A call that the simulator and the test harness
do not make themselves is counted as stray. The call is then made as
usual, so the program goes on. When the run ends it fails with
`error.StraySyscall`, whatever else it did, and the report names the
first stray call, how many there were, the first one's arguments, and
where it was made from, in this form:

```
tardis: the code under test tried 1 real system call(s), the first one
getrandom (number 318): it left the simulation, so the run does not
depend on its seed alone
tardis: its first three arguments were 0x7cb90d977d00, 0x4, 0x0
tardis: it was made from:
.../lib/std/os/linux.zig:2195:20: 0x119df3e in getrandom (std.zig)
src/tests/syscall_test.zig:72:31: 0x129740e in strayFromHere (root.zig)
src/tests/syscall_test.zig:77:18: 0x12972d5 in strayCaller (root.zig)
...
```

The name is the kernel's for any x86_64 call number. The stack is unwound
from the call itself, so it shows the library function that made it and
who called that, up to sixteen frames; it is printed only for a call that
came through the trap (not for a clock read through the vDSO), and only
where the program has the tables to unwind it (and not when the stray call is `std.debug`'s own, made while it holds its lock).
The names come from the program's debug information, which is loaded
before the first run that traps, once per process (about a tenth of a
second for a large debug binary): in system-call mode the program's file
cannot be opened inside a run. So a stack printed inside a run, a
panic's, has them too.

**A call made once per process.** Some code asks the kernel something
the first time it needs it and keeps the answer for the rest of the
process. `std.heap.smp_allocator` and `std.testing.allocator` both ask
for the processor count (`sched_getaffinity`, number 204), the first
time two threads contend for them. Under the trap the run that happens to
ask first fails, and no later one does. In system-call mode the call is
answered from the simulation (`Options.processors`), but the answer is
still kept from whichever run asked first.

What it catches:

- Asking the kernel for anything through a system call: opening or
  reading a real file, a socket, `getrandom`, `nanosleep`, a clock read
  that is a real system call.
- Starting a thread or a process. `clone`, `clone3`, `fork` and `vfork`
  are not made at all (the other stray calls are made and counted; in
  system-call mode no stray call is made, and these get `ENOSYS` like
  the rest, but for what is emulated there): the caller gets "try again" (`EAGAIN`), which
  `std.Thread.spawn` returns as `error.ThreadQuotaExceeded` without libc,
  and the run fails with `error.StraySyscall` and a line saying how many
  calls were refused. A thread
  begun from inside the trap's signal handler could not be left to run.
  Tested for `std.Thread.spawn` without libc (`syscall_test.zig`); with
  libc the call is libc's own, std maps the answer to
  `error.SystemResources`, and it has not been tried.

What it does not catch:

- **Threads that already exist.** The trap is set for the thread that
  runs the simulation. A thread that existed before the run began (a pool
  made outside the body) is not trapped, and its work is not seen.
- **Calls the harness makes too.** These are let through, whoever makes
  them: memory calls (`mmap`, `mprotect`, `munmap`, `brk`, `mremap`,
  `madvise`), `write` and `writev` to standard output and standard error,
  `fstat`, `ioctl` and `newfstatat` on the three standard descriptors,
  `futex`, the signal calls, `getpid`, `gettid`, `exit`, `exit_group`
  and `prctl`; and a signal to the calling thread (`tkill`, or `tgkill`
  with this process), as `abort` sends, or `kill` of this process with
  signal 0. So code that blocks on a real futex is not reported, and
  with every task on one thread it stops them all. A signal aimed
  anywhere else (another process, the process group, every process,
  another thread, or this process with a signal that any of its threads
  may take) is refused and fails the run: it is not sent. (System-call
  mode answers the signal calls from the simulation, see above.)
- **Clock reads through the vDSO.** `clock_gettime`, `gettimeofday` and
  `getcpu` are usually answered in user space and are not system calls.
  (System-call mode answers these from the simulation; the trap alone
  does not see them.)
- **`rdtsc`.** It is an instruction. `Options.virtual_tsc` answers it with
  virtual time.
- **Memory.** A thread or task that reads and writes shared memory makes
  no system call.
- **Runs where the trap is off.** It is ignored in forked iterations
  (`Options.fork`), in the loop form (`tardis.sim`), during a worker
  thread's setup, on a kernel without syscall user dispatch, and on every
  platform but Linux x86_64. `tardis.trap_syscalls_supported` says at
  compile time whether the platform has it.
- `TARDIS_TRAP_SYSCALLS` is read in test builds only, once per process,
  and only the value `1` turns the trap on.

The trap is an experimental feature ([stability.md](stability.md)).

One more check runs everywhere and is on by default: `check` runs every
16th iteration twice (`Options.determinism_check_every`) and fails with
`error.NonDeterministic` when the two traces differ. It can show that
something outside the simulation changed a run. It sees only differences
that reach the simulator's own events or the run's result, and only in
the iterations it repeats.

On Windows and macOS nothing else looks for an escape. Run the suite on
Linux x86_64 with `TARDIS_TRAP_SYSCALLS=1` once in a while if the code
under test might start threads or call the system directly.
