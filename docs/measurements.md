# Measurements

Five sections of tables that the repository can print again at any
time (the fifth, a profile, with a tool from outside it). Numbers in the first, the third and the fourth follow from the
seeds and are the same on every machine; in the second, memory depends on
the allocator's rounding and may move by a few kilobytes, and time
depends on the machine.

## 1. Which oracle catches which bug, and how often

`zig build bugbench-rates -Doptimize=ReleaseSafe` (`plan3.md` A5). Each
program in [`examples/`](../examples) has one class of bug planted. For
each, the table names the oracle that catches it and counts in how many of
20 campaigns, each with its own campaign seed, the bug was found, at three
campaign sizes. The command fails if a campaign of 200 iterations misses
any bug.

| Program | Bug class | Caught by | 10 iterations | 50 iterations | 200 iterations |
|---|---|---|---|---|---|
| `wal_kv` | acknowledged before durable | `always` | 20/20 | 20/20 | 20/20 |
| `dir_sync` | missing fsync of a directory | `always` | 19/20 | 20/20 | 20/20 |
| `rename_unsynced` | renamed before the data is durable | `always` | 20/20 | 20/20 | 20/20 |
| `in_place_rewrite` | a file rewritten in place | `always` | 18/20 | 20/20 | 20/20 |
| `index_before_data` | two files made durable in the wrong order | `always` | 20/20 | 20/20 | 20/20 |
| `id_reuse` | identifier handed out twice after a restart | `always` | 20/20 | 20/20 | 20/20 |
| `jobs` | applied twice after a restart | `always` | 20/20 | 20/20 | 20/20 |
| `short_write` | short write taken for a whole one | `always` | 11/20 | 20/20 | 20/20 |
| `short_read` | short read taken for a whole one | `always` | 13/20 | 19/20 | 20/20 |
| `error_leak` | resource leaked on an error path | leak check | 11/20 | 20/20 | 20/20 |
| `oom_partial` | half-finished update when memory runs out | `always` | 7/20 | 18/20 | 20/20 |
| `counter` | lost update between tasks | `always` | 20/20 | 20/20 | 20/20 |
| `check_then_act` | check, then act | `always` | 19/20 | 20/20 | 20/20 |
| `lin_register` | a compare-and-swap that is not atomic | `tardis.lin` | 13/20 | 19/20 | 20/20 |
| `write_skew` | write skew between transactions | `tardis.elle` | 20/20 | 20/20 | 20/20 |
| `deadlock` | deadlock from lock order | deadlock | 20/20 | 20/20 | 20/20 |
| `livelock` | livelock from retrying in step | `expectProgress` | 19/20 | 20/20 | 20/20 |
| `hidden_state` | state that survives a run | determinism check | 20/20 | 20/20 | 20/20 |
| `never_retried` | code the test never reaches | `sometimes` | 20/20 | 20/20 | 20/20 |
| `lease` | a duration measured with the wall clock | `always` | 20/20 | 20/20 | 20/20 |
| `udp_retry` | a retry applied twice | `always` | 20/20 | 20/20 | 20/20 |
| `udp_order` | trusting the order of arrival | `always` | 20/20 | 20/20 | 20/20 |
| `udp_no_timeout` | waiting for ever for a lost message | deadlock | 20/20 | 20/20 | 20/20 |
| `stale_read` | a stale read from a follower | `always` | 20/20 | 20/20 | 20/20 |
| `replica` | replica left behind by a partition | `always` | 20/20 | 20/20 | 20/20 |
| `workload_kv` | a deletion undone by a restart | `tardis.lin` | 15/20 | 20/20 | 20/20 |
| `rolling_upgrade` | a new version that misreads an old one | `always` | 18/20 | 20/20 | 20/20 |
| `http_retry` | a retry of something that was done | `always` | 20/20 | 20/20 | 20/20 |
| `object_lock` | a retry refused since the first try worked | `always` | 12/20 | 20/20 | 20/20 |

Measured on Windows at revision 87. `syscall_rename` (system-call mode,
Linux on x86_64) is not in this run; its bug is caught by `always`.

How to read it:

- The bugs that need a fault at the right moment (a short transfer, an
  allocation that fails, an I/O error on one path) are the ones a campaign
  of 10 iterations can miss. The default campaign is 100.
- These oracles have a row: `always`, `sometimes`, the deadlock and
  livelock detectors, the leak check, the determinism check, and the two
  history checkers (`tardis.lin`, `tardis.elle`).
- No row yet: the stray-system-call trap (Linux; its tests are in
  `syscall_test.zig`).
- The security layer's oracles have a table of their own, below.

### The security layer's oracles

`zig build secrates -Doptimize=ReleaseSafe` (`plan3.md` A5). Each row is
a planted bug from the layer's own tests (`src/sec/tests/pillar1_test.zig`,
`pillar2_test.zig`), run with the layer options its test uses, in 20
campaigns at three sizes; the last column runs the test's fixed version
of the same program in the same 20 campaigns of 200 iterations and counts
those that failed. The 20 campaign seeds are the same in every column, so
the columns are nested, not independent samples. The command fails if a
campaign of 200 iterations misses a bug or a fixed version fails.

| Program | Planted bug | Caught by | 10 iterations | 50 iterations | 200 iterations | Fixed version, 200 iterations |
|---|---|---|---|---|---|---|
| uninitialized tail | uninitialized heap bytes written to a file | CWE-908 | 20/20 | 20/20 | 20/20 | 0/20 |
| use after free | freed bytes written to a file | CWE-416 | 20/20 | 20/20 | 20/20 | no fixed version |
| write past the end | a copy longer than its buffer | CWE-787 | 20/20 | 20/20 | 20/20 | 0/20 |
| over-read | a reply longer than its buffer | CWE-125 | 20/20 | 20/20 | 20/20 | 0/20 |
| secret logged | part of a marked key in a log file | CWE-200 | 20/20 | 20/20 | 20/20 | 0/20 |
| secret not zeroed | a marked key freed without zeroing | CWE-226 (ReleaseFast only) | 20/20 | 20/20 | 20/20 | 0/20 |
| Heartbleed | one tenant's record echoed to another tenant | CWE-668 | 20/20 | 20/20 | 20/20 | 0/20 |
| lock order | two `sec.Mutex` classes taken in both orders | CWE-833 | 20/20 | 20/20 | 20/20 | 0/20 |
| file lock order | two file locks taken in both orders | CWE-833 | 20/20 | 20/20 | 20/20 | 0/20 |
| double fetch | a shared length checked, then read again | the program's `always` | 18/20 | 20/20 | 20/20 | 0/20 |
| check-then-use | stat a name, then open the name | CWE-200 | 17/20 | 20/20 | 20/20 | 0/20 |
| path from the network | a received name in a path | CWE-22 | 20/20 | 20/20 | 20/20 | 0/20 |
| command from the network | a received name in a process's arguments | CWE-78 | 20/20 | 20/20 | 20/20 | 0/20 |
| capability after start | a connect after `enterSandbox` | CWE-272 | 20/20 | 20/20 | 20/20 | 0/20 |
| equivocation | followers that trust one frame of a two-faced leader | the program's `always` | 20/20 | 20/20 | 20/20 | 0/20 |
| replay | a frame recorded before a reboot accepted after it | the program's `always` | 20/20 | 20/20 | 20/20 | 0/20 |
| length desync | a frame shortened in flight smuggles another | the program's `always` | 20/20 | 20/20 | 20/20 | 0/20 |

| Program | Exploration | 5,000 iterations | 50,000 iterations |
|---|---|---|---|
| hash flooding (CWE-407) | guided | 0/20 | 11/20 |
| hash flooding (CWE-407) | random | 0/20 | 0/20 |
| hash flooding, hash seeded from the run | guided | 0/20 | 5/20 |

Measured on Windows at revision 109, ReleaseSafe; the same on ReleaseFast
except the row marked, which finds nothing in a safe build because
`free` there already overwrites the key (`sec.engine.safe_fill`).

How to read it:

- Most of these programs leak in every run, so the first campaign finds
  them; what the table adds for them is the last column: no false alarm
  on the fixed program in 20 campaigns. The rates that depend on the
  search are the rows the layer steers: the double fetch (a forced switch
  between two reads, `double_fetch_preempt_ppm` 500,000), the
  check-then-use swap (`vfs_toctou_race_ppm` 200,000), and the three
  hostile-peer rows (`byzantine_ppm` 500,000).
- Hash flooding needs a set of colliding keys that random search does not
  find in 50,000 runs; guided exploration finds it in 11 campaigns of 20.
  The test's "fixed" program, whose hash is seeded from the run's seed, is
  still flooded in 5 of 20: a mutated input keeps its parent's run seed
  (`Corpus.mutate` in `src/search/explore.zig` copies the entry), so a
  secret derived from the run seed is the same across a family of inputs
  the search refines. Within the simulator, no program secret is hidden
  from guided exploration. The two hashes also use different multipliers,
  so 11 against 5 is not a controlled comparison.
- No row yet: the timing and information-flow assertions, glitched
  decisions, the Spectre-v1 shape, the C shims and the instrumented
  objects (shadow memory, data races), which have their own tests.

## 2. Memory one simulator takes

`zig build membench` (`plan3.md` E3). Each row runs a one-iteration
campaign of a small body (one file, one allocation) through an allocator
that counts, and prints the most that was live at once, the fiber stack
reservation and the largest single allocations. The first of those:

| Options | Most memory live at once |
|---|---|
| defaults (`.{}`) | 1.5 MiB |
| `nodes = 3` | 3.8 MiB |
| `nodes = 8` | 9.6 MiB |
| `nodes = 32` (the most with a security layer) | 37.7 MiB |
| `nodes = 100` | 117.2 MiB |
| `nodes = 128` (the most there can be) | 150.0 MiB |
| `limits.tasks_max = 1024` | 3.7 MiB |
| `explore = .guided` | 1.7 MiB |
| `workers = 4` (four simulators and the caller's) | 7.2 MiB |
| `limits.trace_ring_len = 4096` | 1.8 MiB |
| security layer (`tardis_sec`, its defaults) | 2.2 MiB |
| security layer with `shadow_memory` | 10.3 MiB |
| security layer with `data_races` | 4.1 MiB |

Measured on Windows at revision 104.

The same command prints what a run costs in time as nodes are added (a
campaign of 200 runs of the small body, its start included, divided by
200; `-Doptimize=ReleaseSafe`). This one depends on the machine:

| Options | Time of one run |
|---|---|
| `nodes = 1` | 58 us |
| `nodes = 3` | 69 us |
| `nodes = 8` | 102 us |
| `nodes = 32` | 256 us |
| `nodes = 100` | 575 us |
| `nodes = 128` | 877 us |

The body does nothing on the other nodes, so this is what the nodes cost
by being there: the campaign's start, which allots every node's tables
once, and each run's formatting of every node again. The two were not
taken apart, and with 200 runs the start weighs on the figure. A hundred
nodes cost ten times one; why 128 cost more than their share was not
looked into. What a test's own tasks on those nodes cost comes on top
and was not measured.

What the numbers are made of:

- **Per node, about 1.2 MiB:** two tables of 256 KiB that map each file's
  pages (`limits.vfs.inodes_max` times `file_pages_max`), the directory
  entries, and the first 256 KiB chunk of the page pool. The pool grows by
  one chunk when a run first needs a page of it, up to
  `limits.vfs.pages_max` (8 MiB by default), and keeps what the fullest
  run of the campaign used. Before revision 84 every node took the whole
  8 MiB at the start: 10.2 MiB for the defaults and 72.6 MiB for 8 nodes.
- **Once, 1 MiB, from the first socket:** the network's receive buffers
  (`limits.net.sockets_max` times `rx_buffer_bytes`). The benchmark's body
  opens no socket, so the table does not include them. Before revision 86
  they were allocated at the start (a default simulator took 2.4 MiB).
- **Fiber stacks are not in the count.** They are reserved address space,
  `limits.tasks_max` times `limits.fiber_stack_bytes` (16 MiB by default,
  256 MiB with 1024 tasks), and only the pages a task touches become
  memory.
- **The security layer's large tables are behind their options:** 8 MiB of
  shadow for `shadow_memory`, about 2 MiB for `data_races`. Neither is
  allocated otherwise.
- The files a test writes, `env.allocator` (up to
  `limits.heap_bytes_max`) and a guided corpus come on top, as the test
  uses them.

### What a task costs in time

`zig build bench -Doptimize=ReleaseSafe` runs 51,200 sleeps of one
nanosecond spread over 2, 64 and 512 tasks, and 51,000 over 1,000, and
prints the campaign's time divided by the sleeps. On the same machine, at
revision 106:

| Tasks | Time of one sleep |
|---|---|
| 2 | 176 ns |
| 64 | 223 ns |
| 512 | 352 ns |
| 1,000 | 396 ns |

A sleep is a switch to another task, a timer set and a timer taken. With
a thousand tasks it costs about twice what it costs with two (the figures move by a fifth from one run of the benchmark to the next). The
timers are a heap and the choice of the next task counts bits, so
neither looks through the tasks one by one; `plan.md` puts most of the
growth down to a thousand stacks not fitting the processor's cache,
which was not measured again here. The figure is not a switch alone:
the campaign's start, twenty runs, and the start and end of every task
are in it, and with a thousand tasks that is one start for 51 sleeps
where with two it is one for 25,600. The tasks have stacks of 64 KiB
(`limits.fiber_stack_bytes`); with the default 256 KiB a thousand tasks
reserve 256 MiB of address space, as the table above says.

## 3. What each part of the exploration contributes

`zig build bugbench-baselines -Doptimize=ReleaseSafe` (`plan3.md` F2).
Each program runs the campaign of its own options four times, and a cell
says whether the bug was found. A campaign counts only if the fixed
program passes the same one.

- **No faults:** schedules are explored and nothing is injected. Every
  rate in `Options.faults` is zero, the ones the example sets included;
  file operations take no modeled time; a power loss neither tears a file
  nor loses metadata; `net.blackhole_ppm` is zero.
- **No preemption:** faults are injected, `preempt_ppm = 0` and
  `async_inline_ppm = 0`. A task is never switched out at a call that
  does not block. When a task does block (a lock, a sleep, a socket, the
  modeled time of a file operation) the scheduler still draws the next
  one among those that can run.
- **Neither:** both at once.
- **Default:** the campaign as the example asks for it. The last column is
  its failing run: decisions before shrinking and after.

No option takes away what an example's body does itself. The second
column names it, and the fault rates the example's options set. A power
loss the body calls still keeps or drops each unsynced file's data, whole,
by a draw, in every column. The inputs a body draws with `env.fuzz` and
the network's latency are drawn in every column too.

| Program | The example's own trouble | No faults | No preemption | Neither | Default | Failing run of the default |
|---|---|---|---|---|---|---|
| `wal_kv` | power loss | yes | yes | yes | yes | 52 -> 3 decisions |
| `dir_sync` | power loss | no | yes | no | yes | 13 -> 2 decisions |
| `rename_unsynced` | power loss | yes | yes | yes | yes | 25 -> 1 decisions |
| `syscall_rename` | not run: no system-call mode on this system | | | | | |
| `in_place_rewrite` | an I/O error on a write it chooses, power loss | yes | yes | yes | yes | 15 -> 0 decisions |
| `index_before_data` | power loss | yes | yes | yes | yes | 86 -> 3 decisions |
| `id_reuse` | power loss | yes | yes | yes | yes | 34 -> 2 decisions |
| `jobs` | power loss | yes | yes | yes | yes | 112 -> 1 decisions |
| `short_write` |  | no | yes | no | yes | 22 -> 2 decisions |
| `short_read` |  | no | yes | no | yes | 19 -> 2 decisions |
| `error_leak` | `io_error_ppm = 50000` | no | yes | no | yes | 28 -> 4 decisions |
| `oom_partial` | `oom_ppm = 100000` | no | yes | no | yes | 14 -> 2 decisions |
| `counter` |  | yes | yes | no | yes | 41 -> 1 decisions |
| `check_then_act` |  | yes | no | no | yes | 27 -> 4 decisions |
| `lin_register` |  | yes | yes | no | yes | 63 -> 2 decisions |
| `write_skew` |  | yes | yes | no | yes | 25 -> 1 decisions |
| `deadlock` | a sleep while holding one lock | yes | yes | yes | yes | 18 -> 0 decisions |
| `livelock` | sleeps while holding one lock | yes | yes | yes | yes | 521 -> 1 decisions |
| `hidden_state` |  | yes | yes | yes | yes | not shrunk |
| `never_retried` | `io_error_ppm = 100000` | no: the fix fails too | yes | no: the fix fails too | yes | not shrunk |
| `lease` | a step of the wall clock | yes | yes | yes | yes | 16 -> 1 decisions |
| `udp_retry` | `datagram_loss_ppm = 200000`, `datagram_duplicate_ppm = 0` | no | yes | no | yes | 96 -> 1 decisions |
| `udp_order` | `datagram_loss_ppm = 0`, `datagram_duplicate_ppm = 300000` | yes | yes | yes | yes | 30 -> 1 decisions |
| `udp_no_timeout` | `datagram_loss_ppm = 150000`, `datagram_duplicate_ppm = 0` | no | yes | no | yes | 22 -> 1 decisions |
| `stale_read` |  | yes | yes | yes | yes | not shrunk |
| `replica` | a partition | yes | yes | yes | yes | not shrunk |
| `workload_kv` |  | yes | yes | yes | yes | 496 -> 7 decisions |
| `rolling_upgrade` |  | yes | yes | yes | yes | 532 -> 1 decisions |
| `http_retry` |  | yes | yes | yes | yes | 122 -> 2 decisions |
| `object_lock` |  | yes | yes | yes | yes | 285 -> 2 decisions |

Measured on Windows at revision 89. `syscall_rename` (system-call mode,
Linux on x86_64) is not in this run.

How to read it:

- **Bugs that need a fault** are the ones with "no" under "No faults":
  metadata lost in a power loss (`dir_sync`), a short transfer
  (`short_write`, `short_read`), an I/O error (`error_leak`), an
  allocation that fails (`oom_partial`), a datagram lost (`udp_retry`,
  `udp_no_timeout`). `never_retried` belongs here as well: its `sometimes`
  needs an I/O error, so without faults the fixed program fails it too and
  the campaign tells nothing apart.
- **Bugs that need schedule exploration** are `check_then_act`, `counter`,
  `lin_register` and `write_skew`: found with no faults, not found with
  neither. Only `check_then_act` needs preemption as such. The other
  three are still found with `preempt_ppm = 0`, because each file
  operation's modeled time is a point where a task blocks and the
  scheduler draws; take that away too and they pass.
- **Bugs that need neither** are the rest. Six need only the power loss
  their test calls and the draw of what unsynced data it keeps (`wal_kv`,
  `rename_unsynced`, `in_place_rewrite`, `index_before_data`, `id_reuse`,
  `jobs`). `deadlock` and `livelock` sleep while holding a lock, and the
  draw among the tasks that can run when one blocks is enough. `lease`
  steps the clock itself, `replica` partitions the network itself, and
  `udp_order` and `stale_read` are found with what is still drawn in
  that column (the network's latency, the task that runs when one
  blocks). `hidden_state` is caught by running a seed twice.
- Of those, `in_place_rewrite`, `deadlock` and `replica` fail in a plain
  run as well (`zig build bugbench`); the first two shrink to 0 decisions.
- The default campaign finds every bug, and the command fails if it does
  not. `hidden_state` and `never_retried` are not shrunk because their
  failure is not one run's; `stale_read` and `replica` turn shrinking off.

Zig's built-in fuzzer is not run as a baseline. `std.testing.fuzz` hands
the test a `std.testing.Smith` and chooses the values the test draws from
it, so what it drives is a program's input. Which task runs next, whether
a write is short and what a power loss keeps are decided by the `std.Io`
the test uses, which the fuzzer does not supply. A test binary that is
not built in fuzz mode runs only the corpus the test passes.

## 4. Switching tasks at random, or by priority

`zig build bugbench-schedules -Doptimize=ReleaseSafe` (`plan3.md` E5).
`Options.schedule` chooses how the next task is picked:

- **`.random`** (the default): at each simulated operation, with
  probability `preempt_ppm` (a quarter), the next task is drawn again,
  uniformly among those that can run, the current one included. With two
  tasks that is a switch at one operation in eight.
- **`.pct`**: priorities, after PCT (Burckhardt, Kothari, Musuvathi and
  Nagarakatte, ASPLOS 2010). Each task gets a random priority when it
  starts, and the runnable task with the highest one always runs. At
  `pct_depth - 1` steps of the run, drawn at its start, the running task
  drops below the others. Depth 1 changes nothing during a run: each run
  is one order of the tasks. A task stops only where it blocks, at a
  change point, when a task above it becomes runnable, or when a task
  below it has waited more than 4,096 steps.

Each cell is the number of campaigns, of 20 with different seeds, that
found the program's bug, at 10 and at 50 iterations. Only the failure a
campaign of the usual size finds is counted. Everything but the schedule
is as the example asks for it. The last column is the fixed program under
priorities at depth 3, at the usual size: a schedule must not fail a
correct program.

| Program | random, 10 | random, 50 | pct 1, 10 | pct 1, 50 | pct 2, 10 | pct 2, 50 | pct 3, 10 | pct 3, 50 | The fix under pct 3 |
|---|---|---|---|---|---|---|---|---|---|
| `wal_kv` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `dir_sync` | 19/20 | 20/20 | 19/20 | 20/20 | 19/20 | 20/20 | 19/20 | 20/20 | passes |
| `rename_unsynced` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `syscall_rename` | not run: no system-call mode on this system | | | | | | | | |
| `in_place_rewrite` | 18/20 | 20/20 | 18/20 | 20/20 | 18/20 | 20/20 | 18/20 | 20/20 | passes |
| `index_before_data` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `id_reuse` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `jobs` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `short_write` | 11/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | passes |
| `short_read` | 13/20 | 19/20 | 13/20 | 19/20 | 13/20 | 19/20 | 13/20 | 19/20 | passes |
| `error_leak` | 11/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | passes |
| `oom_partial` | 7/20 | 18/20 | 7/20 | 18/20 | 7/20 | 18/20 | 7/20 | 18/20 | passes |
| `counter` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `check_then_act` | 19/20 | 20/20 | 0/20 | 0/20 | 1/20 | 9/20 | 3/20 | 13/20 | passes |
| `lin_register` | 13/20 | 19/20 | 1/20 | 7/20 | 1/20 | 9/20 | 1/20 | 12/20 | passes |
| `write_skew` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `deadlock` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `livelock` | 19/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `hidden_state` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `never_retried` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `lease` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `udp_retry` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `udp_order` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `udp_no_timeout` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `stale_read` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `replica` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `workload_kv` | 15/20 | 20/20 | 15/20 | 20/20 | 15/20 | 20/20 | 15/20 | 20/20 | passes |
| `rolling_upgrade` | 18/20 | 20/20 | 18/20 | 20/20 | 18/20 | 20/20 | 18/20 | 20/20 | passes |
| `http_retry` | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | passes |
| `object_lock` | 12/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | 11/20 | 20/20 | passes |
| `(one long stretch)` | 0/20 | 1/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | 20/20 | |
| `(many short stretches)` | 20/20 | 20/20 | 0/20 | 0/20 | 0/20 | 0/20 | 0/20 | 0/20 | |

The last two rows are not examples. They are in the benchmark's own
source (`src/cmd/bugbench/main.zig`), two tasks and one assertion each,
with no faults: in the first the bug shows when one task does all forty of
its operations while the other does its one; in the second, when the two
tasks have taken turns twelve times.

What the table says:

- **Most of the benchmark does not care.** Twenty-four of the 27 programs
  that run give the same count in every column: their bugs come from a
  fault, a power loss or the network, or from an order that a task
  blocking is enough to reach.
- **Bugs that need a switch at one exact place are found sooner at
  random.** `check_then_act` and `lin_register` need a task stopped
  between two particular operations. Under `.random` every operation may
  be such a stop; under `.pct` a run has at most two, at steps drawn from
  a length the run does not know in advance. At depth 1 there are none,
  and `check_then_act` is never found.
- **Bugs that need a long stretch are found only by priority.** One task
  running forty operations without the other starting has a chance near
  one in two under `.pct`, and about one in a thousand runs under
  `.random`: 1 campaign of 20 at 50 iterations.
- **Bugs that need many switches are found only at random.** Twelve
  alternations in one run are out of reach of two priority changes.

**The recommendation: `.random` stays the default.** On the bugs people
planted here it is never worse by more than one campaign in twenty
(`livelock` at 10 iterations), and it is far better on two. `.pct` is
for a suspicion of the first shape: a starved task, a queue that fills
because its reader never runs, a timeout that fires only if something
else runs for a long time. A nightly campaign can run both, as two checks
of the same body.

Limits: the two shapes were written to tell the schedules apart, so they
say what each can do, not how often such bugs occur; the examples are
small (two to four tasks, tens of operations), and PCT's guarantee is
about depth, which matters more as programs grow; `pct_steps` was left at
0, where each run draws a length from 16 to 16,384, and a length close to
the run's own would place the change points better.

Measured on Windows at revision 90.

## 5. Where a run's time goes

`plan3.md` E6. A profile of the simulator on the bug benchmark's
detection table (`zig build bugbench-rates`): 25 of the examples, each
found 20 times by campaigns of 10, 50 and 200 iterations, so the runs are
the examples' own programs, not empty ones. The example that runs by
system call is left out, since the profiler cannot run a program that
traps its own system calls. Linux x86_64 (WSL2), static musl,
ReleaseFast, Valgrind's callgrind; the count is of instructions, which
callgrind counts the same on every run, where time on this machine moves
by a fifth from run to run.

```
zig build install-bugbench -Dtarget=x86_64-linux-musl -Doptimize=ReleaseFast
valgrind --tool=callgrind ./zig-out/bin/tardis-bugbench --rates --without=syscall_rename
callgrind_annotate --inclusive=yes callgrind.out.<pid>
```

At revision 116, 6.96 billion instructions. The largest costs, each with
what it calls (inclusive), as a share of the whole:

| Part | Share | What it is |
|---|---|---|
| Recording a trace event (`Trace.record`) | 25.2% | Every event is folded into the run's hash with Wyhash's streaming interface (two updates and a finish, about 180 instructions), then copied into the ring of recent events with a division for the wrap. |
| Drawing a decision (`Decider.nextRaw`) | 9.3% | About 100 instructions a keyed draw: four SplitMix64 rounds to make the key from the stream, the task's path and the counter, one more for the value, and the checks for the shrinker's and the explorer's hooks. Two of the four rounds depend only on the stream and the task, and could be kept per task. |
| Looking for the network's next event (`Net.nextEventAfter`) | 7.9% | Each wait on the network scans all 64 socket slots, most of them free, about 570 instructions a call. A mark of the highest slot in use would end the scan early. |
| The examples' own parsing (`Io.Reader.peekDelimiterInclusive`) | 8.1% | Not the simulator: `replica` reads its messages a line at a time. |
| Copying memory (`memcpy`) | 5.2% | Spread over many callers. |

Not in the count: more than half of the wall-clock time of this run is
spent in the kernel (2.0 seconds of user time, 4.4 of system time, on
this machine), which the profiler does not see.

**Fixed: the first item** (revision 117). One call of `Wyhash.hash` over
the event's words and label gives the value the streaming interface
gives, so every trace hash is unchanged (the golden hash test passes as
it was) and the bug benchmark's detection table is printed the same.
The ring's wrap is a comparison. After: 5.81 billion instructions, 16.5%
fewer (1.15 billion), and
`Trace.record` takes 8.4% of them; its own drop looks larger (1.27
billion), as some of what it did is now counted to the functions it was
inlined into. In time, the median user time of five runs went from 1.70
to 1.51 seconds, an indication only, inside the noise of this machine.

**Fixed: the other two the table lists as fixable** (revision 119),
measured from revision 118.
The network keeps a mark one past the highest slot a socket was opened
in since the run began, and its scans of open sockets stop there; most
runs open a few sockets, so `Net.nextEventAfter` falls from 552 to 104
million instructions. And each task keeps the part of its decision key
that depends only on the stream and the task (two of the key's four
rounds), made at the stream's first draw; every key is unchanged, so
are every replay token and trace hash, and the detection table is
printed byte for byte the same. `Decider.nextRaw` falls from 649 to 518
million. In all, 5.81 to 5.20 billion instructions, 10.5% fewer.

Measured at revision 116 and with the first change; the second, from
revision 118.

## What the benchmark's tests would not notice

`zig build bugbench-strength` (revision 206): each fixed program's test
with one operation left out at a time (`tardis.strength`), on the
program's own options, which for these is the `linux_ext4` persona and
200 iterations. The programs not listed make no sync, set-length,
delete, rename or file lock.

| Fixed program | Omissions tried | Noticed | Not noticed without |
|---|---|---|---|
| `dir_sync` | 2 | 2 | |
| `id_reuse` | 6 | 5 | the sync of / |
| `in_place_rewrite` | 4 | 2 | the sync of /; the rename to /document |
| `index_before_data` | 11 | 5 | call 1 of the sync of /data; call 1 of the sync of /index; call 2 of the sync of /index; call 3 of the sync of /index; call 4 of the sync of /index; the sync of / |
| `jobs` | 7 | 5 | the sync of /; the sync of /done |
| `rename_unsynced` | 6 | 2 | the sync of /settings; call 1 of the sync of /; call 2 of the sync of /; the rename to /settings |
| `wal_kv` | 6 | 4 | call 1 of the sync of /wal; the sync of / |
| `workload_kv` | 6 | 2 | the sync of /; call 1 of the sync of /log; call 2 of the sync of /log; call 4 of the sync of /log |
| `rolling_upgrade` | 5 | 1 | call 1 of the rename to /register; call 2 of the rename to /register; call 3 of the rename to /register; call 4 of the rename to /register |

28 of 53 are noticed (27 until revision 228, when a rename on ext4 stopped
keeping the data). The rest are of three kinds:

- **ext4 does it anyway.** An `fsync` of a new file commits its name with
  it: hence "the sync of /". `posix_strict`, without that rule, needs it.
- **The test does not ask.** `rename_unsynced` and `in_place_rewrite`
  accept the old file or the new one, whole, after the crash, so losing
  the rename altogether passes.
- **A later call covers it.** The first syncs of a run make an empty file
  durable, or one that is synced again before the crash.

## What each planted bug needs

`zig build bugbench-explain` (revision 209): what the shrunk failure of
each planted bug needs, in the order the run decides it, and which of
those told it from the nearest run that passes (`Options.explain`). A
"class" is a swarm draw that turns a class of faults on for the run.

| Program | Bug class | What the failure needs | What told it from a passing run |
|---|---|---|---|
| `wal_kv` | acknowledged before durable | class torn_write, class metadata_loss, crash_survival | crash_survival |
| `dir_sync` | missing fsync of a directory | class metadata_loss, crash_survival | crash_survival |
| `rename_unsynced` | renamed before the data is durable | crash_survival | crash_survival |
| `syscall_rename` | renamed before the data is durable, by system call | not run: no system-call mode on this system | |
| `in_place_rewrite` | a file rewritten in place | | nothing: it always fails |
| `index_before_data` | two files made durable in the wrong order | class torn_write, class metadata_loss, crash_survival | crash_survival |
| `id_reuse` | identifier handed out twice after a restart | class metadata_loss, crash_survival | crash_survival |
| `jobs` | applied twice after a restart | input | input |
| `short_write` | short write taken for a whole one | class short_io, short_io | short_io |
| `short_read` | short read taken for a whole one | class short_io, short_io | short_io |
| `error_leak` | resource leaked on an error path | class io_error, class short_io, short_io, io_error | io_error |
| `oom_partial` | half-finished update when memory runs out | class oom, out_of_memory | out_of_memory |
| `counter` | lost update between tasks | class latency | latency |
| `check_then_act` | check, then act | preemption, task_order, preemption, task_order | task_order |
| `lin_register` | a compare-and-swap that is not atomic | preemption, task_order | task_order |
| `write_skew` | write skew between transactions | class latency | latency |
| `deadlock` | deadlock from lock order | | nothing: it always fails |
| `livelock` | livelock from retrying in step | input | input |
| `hidden_state` | state that survives a run | not shrunk | |
| `never_retried` | code the test never reaches | not shrunk | |
| `lease` | a duration measured with the wall clock | input | input |
| `udp_retry` | a retry applied twice | datagram_loss | datagram_loss |
| `udp_order` | trusting the order of arrival | latency | latency |
| `udp_no_timeout` | waiting for ever for a lost message | datagram_loss | datagram_loss |
| `stale_read` | a stale read from a follower | not shrunk | |
| `replica` | replica left behind by a partition | not shrunk | |
| `workload_kv` | a deletion undone by a restart | input, fault_other, input, input, input, input, input | fault_other |
| `rolling_upgrade` | a new version that misreads an old one | fault_other | fault_other |
| `http_retry` | a retry of something that was done | class short_io, service | service |
| `object_lock` | a retry refused since the first try worked | task_order, service | service |

For the bugs of durability it is what the crash left; for the bugs with an
error or a short transfer, that fault; for the lost messages, the loss;
for the races, a switch between tasks, or the latency that makes the tasks
meet. `jobs`, `lease` and `livelock` draw their trouble themselves, as an
input. `deadlock` and `in_place_rewrite` fail on every run and need
nothing. Two programs are caught by a whole campaign, not by one run
(`hidden_state`, `never_retried`), and two turn shrinking off
(`stale_read`, `replica`): there is nothing to explain.

## Several workers

`TARDIS_BENCH_SCALE=400000 zig build bench`, runs a second, revision 226,
on a 12th-generation Core i7 with 6 fast cores (two threads each) and 8
small ones, so twenty threads are far from twenty times one.

| Campaign | 1 worker | 4 | 8 | 12 | 20 |
|---|---|---|---|---|---|
| empty body | 978,000 | 3,128,000 | 4,359,000 | 4,971,000 | 6,123,000 |
| a file, synced, and a power loss | 208,000 | 711,000 | 1,110,000 | 1,329,000 | 1,711,000 |
| two tasks, 1,000 sleeps each | 4,580 | 13,200 | 17,400 | 22,100 | 33,500 |
| a TCP echo | 251,000 | 877,000 | 1,176,000 | 1,550,000 | 2,114,000 |
| C's stdio, on processes (Linux, system-call mode, `-Dlibc`) | 31,100 | 120,000 | 181,000 | 233,000 | 224,000 |

Windows, but for the last row, and with `Options.full_speed`. **Without
it**, started from a script and so in the background, Windows gave the
same program 92,000 runs a second of the file campaign on one worker,
367,000 on eight and 401,000 on twenty.

What revision 226 changed, both at full speed, two rounds, twenty workers:

| Campaign | Windows before | after | Linux before | after |
|---|---|---|---|---|
| empty body | 4.9M, 5.2M | 6.1M, 5.8M | 4.4M, 4.6M | 4.5M, 4.0M |
| a file, synced, and a power loss | 1.38M, 1.46M | 1.61M, 1.56M | 1.01M, 0.98M | 1.15M, 0.97M |
| two tasks, 1,000 sleeps each | 27,500, 27,300 | 32,600, 32,300 | 30,600, 27,700 | 32,100, 28,800 |
| a TCP echo | 1.85M, 1.70M | 1.97M, 2.07M | 1.53M, 1.37M | 1.75M, 1.62M |

What workers still share, and what it costs:

- The machine: its memory, its last cache, and a clock that falls as more
  cores are busy. Eight one-worker programs side by side ran 1,119,000
  file runs a second in all, one program with eight workers 1,110,000.
- The next iteration to take (once in up to 16 runs) and the lowest
  failure so far, which is read at every run and written once.
- A guided campaign's corpus. It plans and merges each epoch on one
  thread (`Options.epoch_iterations`, 64 by default) while the others
  wait. With runs of a microsecond, eight workers are no faster than one;
  it pays for runs of tens of microseconds and more.
- The allocator given to `check`. The testing allocator has one lock for
  all; a run allocates little, but a campaign that allocates in its body
  waits there.
