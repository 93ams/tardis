# TARDIS: thirty-one features

| | |
|---|---|
| **Scope** | The features the owner asked for on 2026-12-27, in the order of their value as estimated then; and four asked for on 2026-12-28 (E). |
| **Relation to the other plans** | Takes over the open rows of `plan3.md` (A1, A3, A4, C8, C10, D2, D4, E2, F3) and `plan4.md` (P0.3, P3, P5, M3) that it names. `plan3.md` §5 says "cut, do not add, until 1.0"; the owner chose to add. |
| **Process** | As in `plan4.md`: each item is one or more revisions, reviewed by a fresh agent that did not build it, its confirmed findings fixed before commit, with an entry in `CHANGELOG.md` and `plan.md`. New public declarations say "Experimental (docs/stability.md)." A run that does not use a new feature keeps its trace. |
| **Sizes** | S, M, L: estimates, not measurements. |

An item is **done** when its last column holds. What cannot be done from this repository alone is said in the item.

## A. Finding more bugs

| # | Item | Size | Done when |
|---|---|---|---|
| 1 (revision 205) | **Silent disk faults.** Reads that return changed bytes; writes that are acknowledged and lost, or land at another place of the file. Off by default; keyed decisions, so they replay and shrink. | M | A store without checksums is caught, the same store with them passes; the call rules reach each kind. |
| 2 (revision 206) | **Test-strength check.** The simulator leaves out one sync, one directory sync or one lock at a time, or turns one error into success, and says which of these a check does not notice. | S-M | On the examples, each omission that matters is noticed by the fixed example's test, and the report names the ones that are not. |
| 3 (revision 207) | **Workload generator.** The test gives operations with typed inputs and a model; TARDIS draws sequences, one task or several, checks each result against the model, and shrinks to a short sequence. | M | A planted bug in a store is found and shrunk to its shortest sequence, without a hand-written loop. |
| 4 (revision 208) | **Richer chaos.** Slow disks, full disks, killed processes, one-way partitions, a crash during recovery, node 0, and the test's own actions. | S-M | Each action is found by a test that needs it; a campaign that does not name them draws what it drew before. |
| 5 (revision 209) | **Failure explanations.** The failing run beside the nearest passing one, and the decision that told them apart. | M | On the bug benchmark the decision named is the one the bug needs. |
| 6 (revision 210) | **Realistic networks.** Latency by link, bandwidth, slow nodes. | M | A timeout that only a slow link reaches is found; a transfer takes the time its size says. |
| 7 (revision 211) | **Cluster helper.** Start, stop, restart and upgrade the services of several nodes, with two versions running at once. | M | A replicated example is written with it, and a planted upgrade bug is found. |

## B. More kinds of code

| # | Item | Size | Done when |
|---|---|---|---|
| 8 (part: revision 213, under emulation) | **macOS and Linux on arm64.** Needs runs on those machines: the workflows run there once the owner pushes. | M-L | The suite passes on both in CI, and `docs/stability.md` lists them. |
| 9 (revision 215) | **Threads that switch between system calls** in system-call mode, so that a spinning thread does not hang a run. | L | A spin lock and a lock-free queue run; the switch points replay. |
| 10 (revision 216) | **Data races in ordinary tests**, without a separate object. May need a change in Zig, which only the owner can propose. | L | A planted race in a test's own module is reported, or the obstacle is written down with the change that would remove it. |
| 11 (revision 217) | **ARM and C11 memory ordering** for `tardis.atomic.Value`. | L | The litmus tests MP, LB, SB, IRIW and CoRR give the outcomes C11 allows and no others. |
| 12 (revision 212) | **Owners and permission bits.** | M | The filesystem comparison covers them as an ordinary user, and in revision 239 between several. |
| 13 (revision 214) | **IPv6.** | M | The network comparisons run on both families. |
| 14 | **More Linux calls:** `fork`, signals, `io_uring`. | L | Each compared with the kernel by random sequences. |
| 15 (revision 218) | **Fuller child processes:** signals other than kill, inherited files; what a program started by `std.process.spawn` left open is closed when it ends, as `Env.spawnProcess`'s is. | S-M | A program that handles a termination request is tested. |

## C. Smarter search

| # | Item | Size | Done when |
|---|---|---|---|
| 16 (revisions 222, 234) | **Finish directed exploration:** pairs, source lines, targets kept between runs (`plan4.md` P0.3, P5). | M | As there. |
| 17 (revision 223) | **Proofs for larger tests:** `verify` skips orders that are equivalent, soundly. | L | Same verdicts as without, on every example small enough for both, in fewer runs. |
| 18 (revision 224) | **Branching from a point in the middle of a run.** | L | A bug behind a rare state is found in fewer runs than from the start. |
| 19 (revision 225) | **Parallel campaigns for C libraries**, in processes of their own. | M | Same result for any number of workers. |
| 20 (revision 226) | **Better scaling over cores.** | M | Measured before and after; what is shared is named. |
| 21 (revision 227) | **More consistency checks:** snapshot isolation, causal consistency. | M | Each accepts what its definition allows, and refuses the published anomalies. |

## D. Trust and ease of use

| # | Item | Size | Done when |
|---|---|---|---|
| 22 (revision 228) | **Crash rules measured on more real filesystems.** xfs and btrfs can be measured on Linux here; APFS and NTFS need other means. | L | Each rule of each persona has a measurement or says it has none. Done for ext4 by 3,040 random programs, and in revision 238 for XFS and btrfs; the others say they have none (docs/power-cut.md, "Rule by rule"). |
| 23 (revision 237) | **Trials on outside projects.** Local trials on public code can be done here; reporting anything to its maintainers is the owner's to decide. | M | Three projects tried; what was found is written down. |
| 24 (revision 229) | **A failure as a page:** one HTML file with the timeline of the failing run. | M | Opens without a network; shows tasks, nodes, faults and the failing step. |
| 25 (revision 230) | **Editor integration.** | M | Run and replay from one editor. |
| 26 (revision 231) | **Ready-made services:** HTTP and object storage that fail as real ones do. | M | A client with a planted retry bug is caught by each. |
| 27 (revision 236) | **TLA+ trace checking** (`plan4.md` M3). | M-L | A run's history is accepted or refused by TLC against a small spec (TLC itself run in revision 238). |

## E. Added on 2026-12-28

In the order they are done.

| # | Item | Size | Done when |
|---|---|---|---|
| 28 (revision 232) | **A directed campaign with nothing to aim at says so in one line,** or nothing. | S | No table for 0 targets. |
| 29 (revision 232) | **Canned answers of subprocesses.** `Env.registerProgram` runs a function for a program's name; an answer without a function, by the arguments: standard output, standard error and exit code, one after another, or a spawn that fails. | S | A program that runs `git` in three ways is tested without a function; a command that no answer matches fails and is named. |
| 30 (revision 235) | **`inotify` in system-call mode.** It is a stray call now. Files are mapped already (`mmap`, `msync`, revision 123). | M | A watcher that loses an event when its queue overflows, or a rename between two watches, is caught; compared with a real kernel. |
| 31 (revision 233) | **A file lock held by nobody in the test.** Locks already contend between tasks and simulated processes (`lock`, `tryLock`, `flock`, `F_OFD_SETLK`); a fault in which another program has the lock for a while is missing. | S | A lock file taken without a retry, or waited for without a limit, is caught; both modes. |
