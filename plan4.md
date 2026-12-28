# TARDIS: verdicts, directed exploration and call rules

| | |
|---|---|
| **Scope** | Three workstreams: (M) prove or disprove, within stated bounds, that an implementation follows a model, and say what the simulator's own models rest on; (P) drive the simulation toward every reachable combination of paths, and say which are reached; (R) let a test state rules and expectations on the operations its software already makes, simply, in both modes. |
| **Relation to the other plans** | Builds on `plan.md` §9 (M3 guided exploration, M4 oracles, §9.2 system-call mode) and `plan2.md` §7.2 (bounded exhaustive exploration). |
| **Status** | Proposal. Nothing in it is done. A first draft was reviewed by three fresh agents, one per workstream, against the code at revision 170; their 47 findings (8 blockers) are folded in below, and where a finding changed the design it says so ("review: …"). |
| **Process** | Each revision is built, reviewed by a fresh agent that did not build it, and its confirmed findings are fixed before commit. Each revision goes in `CHANGELOG.md` and `plan.md`, claim and evidence. New public declarations say "Experimental (docs/stability.md)." |

## 0. What exists, stated precisely

- **Decisions** (`src/sim/decide.zig`). Inside a run, a draw is keyed by `(stream, task spawn path, per-task per-stream counter)` and its value derived from the key (decide.zig:44-48). Keys are **positional, not semantic**: forcing one decision of a task can change how many draws that task makes afterwards, and then its later keys name other operations; a schedule change reorders everything. Values are stable per key. `Overlay.forced` forces a key's value; draws made under the fixed setup seed or a temporary context (PCT priorities) are not useful to force.
- **What the simulator can actually vary.** `Sim.injected(E, op)` (Sim.zig:3044) draws one probabilistic fault, `InputOutput`, for read, write and sync only; every other error of every other operation comes only from targeted faults. Short I/O, latency (`range`, 0–100 µs file, up to 2 ms network) and the crash countdown (`range(.fault, 0, within-1)`, Sim.zig:2779) are wide draws. Survival at a crash is per-inode booleans plus `uniform(journal_len+1)` (vfs.zig:1621-1689), and a torn write draws one boolean per sector. A `chance` at 0 ppm is never drawn (decide.zig:404).
- **Hook coverage.** `injected` is not called by `dirStatFile`, `dirAccess`, `dirStat`, the seeks or the permission calls (Sim.zig:3758, 3774, 3871, 3892). `fault.OpKind` folds mkdir, delete, rename and chmod into `.metadata`, and set-length into `.write`. In read, write and sync the handle is resolved before `injected` (Sim.zig:4057-4061), so nothing that yields may run there. Harness tasks (the nemesis, hostile peers) are not excluded.
- **System-call mode** translates file and IPv4 calls into `std.Io` operations, but not one to one: fsync of the root opens and syncs `.` (sysemu.zig:1660), `truncate(path)` opens and sets a length (1696), a Unix-domain `bind`/`connect` opens a path file (2451, 2468), stores to a mapped file reach the VFS through `syncOut` without the hook (1831), and a non-blocking connect may go on in a daemon task (sysnet.zig:645-716). Pipes, eventfd, timerfd, epoll, Unix-domain sockets, futexes and threads are the emulator's own objects. Errors pass `castError`, which falls back silently to `InputOutput`, `Unexpected` or the set's first member (fault.zig:130-137), then `errnoOf`, which maps `Unexpected` to `EBADF` and the unknown to `EIO` (sysemu.zig:182-214).
- **Guided exploration** (`src/search/explore.zig`): a 64 Ki-bit hashed feature map (event pairs with labels, `sometimes`, `env.cover`, and edge counters mixed in by index); a corpus entry keeps 64 sampled keys and at most 16 forced decisions. Edge features need exactly one engine; guided runs never fork or start warm.
- **Edge counters** (`src/sec/edges.zig`): with `-ffuzz` (LLVM backend, ELF or Mach-O only), one 8-bit counter per edge in `__sancov_cntrs` and one `usize` PC per counter in `__sancov_pcs1`. LLVM's pruning leaves some untaken branches without a counter (edges.zig:26-31); unreferenced Zig functions are never compiled and have none. Zig 0.17 also offers `-fsanitize-coverage-trace-pc-guard` (`Compile.sanitize_coverage_trace_pc_guard`).
- **Exhaustive** (`tardis.exhaustive`, root.zig:3687-3904): depth-first over the first `depth_max` branchable draws (2 to `outcomes_max` outcomes); later draws take the benign value. `reduce` treats steps on different nodes as commuting; `merge` compares states by simulator-visible history only. `complete` = not truncated and no unenumerated draw *inside the window*.
- **Oracles** (`src/check`): linearizability (`lin.zig`: Wing–Gong with Lowe's memoization over a 64-bit key `mix(zobrist(set), hash(state))`, P-compositional, unknown outcomes; `step` returns one `?State`; a pending operation's return time is near infinity), Elle-style anomalies (`elle.zig`), the cost ledger, reachability assertions (`oracle.zig`), hostile peers (`peer.zig`); in `Env`: `always`, `sometimes`, `eventually`, `expectProgress`, `promise`/`fulfil` (leads-to, revision 162).

## S. Soundness fixes to what exists (first; small and independent)

**Done**: S1 and S5 in revision 173, S2 in 174, S3 in 175, S4 in 176 (`CHANGELOG.md`). S4 keeps a run that failed for another reason as the failure even when it hit a limit: a counterexample is not dropped because something unrelated was full.

The review found these in today's code. They are bugs whatever happens to the rest of this plan.

- **S1. `exhaustive`'s hole at the bound.** An execution with exactly `depth_max` branchable draws followed by wide or raw draws reports `complete && !depth_bounded`, though those draws took only their benign value (root.zig:3872-3900). Fix: count unenumerated draws over the whole execution, and set `depth_bounded` when any branchable draw follows the window.
- **S2. No determinism check in `exhaustive`.** It never re-runs an execution, never checks that every forced key was drawn in the child, and never compares the child's prefix with its parent's (root.zig:3818-3835). A body that keeps state across executions collapses children into other executions silently. Fix: assert every forced key is hit and the child's domain-log prefix equals the parent's; re-run a sample and compare trace hashes.
- **S3. `lin.zig`'s cache trusts a 64-bit hash.** A collision of the state hash or of the Zobrist hash of the operation set reports a linearizable history as not. Fix: store the exact (bitset, state) and compare with `M.eql` on a hit.
- **S4. An inconclusive run is reported as a failure, and a limit as a pass.** `exhaustive` takes any error as the failure: `LinearizabilityUnknown` (budget), a simulator limit, a refused call, `StraySyscall`. Fix: classify a run's end as passed, violated (an oracle or assertion), inconclusive (budget, `limits_hit`, refused calls) or infidelity (stray, the simulator's own error).
- **S5. Stale docs.** `exhaustive`'s doc and `sec.verifyExhaustive`'s say no partial-order reduction is applied (root.zig:3765; sec/root.zig:1456).

## M. Verdicts: proving and disproving models

Two meanings: the user's model of their software (M1–M3), and the simulator's models of the operating system, which every verdict rests on (M4).

### M1. Crash refinement

**Done** in revisions 193 and 194. Revision 194 did the recorder from the simulator (the last bullet) as `History.initRecorded(gpa, env.linRecorder())`: each event is an event of the run, which `reduce` and `merge` see, and `check` refuses a history whose events did not come from the run that checks it, in its order. Whether each call and return was recorded at the right moment is not checked. `History.crash(node)` and the model's `fn crash(state, node, i) ?State` (an index in place of an iterator); `History.invokeOn` for the node; `History.indefinite` for an operation that returned without saying whether it took effect, which a failed `fsync` is not: that one stays pending, as the fourth bullet says. There is no `History.sync`: a sync is an operation of the model (`lin.Log`'s `sync`), which moves its durable frontier.

After a crash, the recovered state must be one the model allows, given what was acknowledged. The first draft's "unknown outcome for operations in flight" is not enough (review):

- **Branching successors.** `step` returns one state; a crash has several allowed successors. `lin.zig` gains an optional `fn crash(state, node) Iterator(State)` and a search frame that branches on it.
- **Who was cut off.** An operation pending on the crashed node gets the crash time as its return time; an operation from a surviving client stays open. The history records which node crashed (`History.crash(node)`).
- **Prefix durability.** Per-operation "unknown" accepts any subset of the operations in flight, which a write-ahead log or group commit never produces, and misses their bugs. The model's state can carry `{durable, log}` and `crash` keep any prefix of `log`; a `History.sync` (checkpoint, fsync acknowledged) moves the durable frontier. That expresses SQLite's `synchronous=NORMAL` (acknowledged, then lost back to the last checkpoint) and group commit.
- **An error is not "did not happen".** After an `fsync` that failed, the effect may still persist: such an operation is pending, not failed.
- **No partitioning across crashes.** P-compositionality is unsound with global prefix durability (key A keeps commit 5 while key B loses commit 3); `partition` is turned off for histories with crashes.
- **A recorder from the simulator.** Oracles trust the test's own `invoke`/`ok`; recording late or early changes the real-time constraints. Offer histories stamped from simulator events, and a check that the recorded order agrees with the trace.

### M2. Verdicts

**Done** in revision 196 as `tardis.verify`, except: the persona rules a verdict rests on are not named or given evidence (M4); `reduce` and `merge` are not offered, not even with a recorded history (revision 223 has `VerifyOptions.skip`, which rests on what tasks were seen to share); only the first inconclusive run is listed, the others counted; what is reported of an unfinished search is what it could not enumerate, not P's coverage. `cover` points are not witnesses; `sometimes` and `VerifyOptions.witnesses` are. Latency classes also hold the exact tie with a deadline, not only just before and just after it: since computing takes no time in the model, only a tie lets the work after two deadlines overlap.

```zig
const v = try tardis.verify(gpa, body, options, .{ .depth_max = 16, .preemptions_max = 2, .faults_max = 2 });
switch (v.verdict) { .proved_within_bounds, .disproved, .inconclusive, .not_refuted => {} }
```

- **Disproved:** a run violated an oracle or an assertion (S4). The verdict carries the shrunk replay token, and names the fault classes and persona rules the counterexample relies on (M4), since a counterexample is only as real as those rules.
- **Proved within bounds** requires all of:
  - `exhaustive` complete over the *whole* execution (S1), with its determinism checks passing (S2), and no run inconclusive (S4);
  - no wide or raw draw anywhere: inputs fixed or from small enumerated domains, latency given **classes** (minimum, maximum, and just before and just after each pending deadline) instead of a range;
  - neither `reduce` nor `merge`, unless the oracle's history is recorded through the simulator as a global event (today's `History` is test memory: swapping two "commuting" steps changes its real-time order, and `merge`'s state hash does not include it);
  - every declared witness (`sometimes`, `cover` marked as such) hit in some execution, so the property is not vacuous; the ones never hit are listed;
  - in system-call mode, no vDSO lift and no carried C state (`droppedInCallSeed`).
- **Inconclusive:** some run ended inconclusive; they are listed.
- **Not refuted:** anything else, with P's coverage report.
- **Assumptions, machine-readable, in the verdict:** the bounds (`depth_max`, `outcomes_max`, `preemptions_max`, `faults_max`); the `Options` that decide what is ever drawn (fault rates and ranges, `swarm`, nodes, `preempt_ppm`, `async_inline_ppm`); the latency classes; the interleaving granularity (tasks switch only at simulator calls and `atomicPoint`: data races between them are not explored); the crash survival space (lengths are "current" or "durable", not every length in between); the personas; the TARDIS version; and the M4 evidence of each rule used. Liveness is stated as "within N ns or steps".
- **Small configurations.** Today's only passing exhaustive test fixes latency, sets `preempt_ppm = 0`, and still reports `depth_bounded` (15 decisions against 12; pillar45_test.zig:289-325). Proofs are for small configurations; the guide says so plainly, with the sizes that are tractable.

### M3. TLA+ trace validation (optional, later)

A run's history exported through a user-written mapping (hidden variables included) and checked with TLC against the user's spec. One behaviour at a time: evidence for a disproof and for conformance, never part of "proved".

### M4. The simulator's own models

- **Direction.** A proof needs the model to allow at least what the real system can do (over-approximate); a disproof needs the counterexample to be possible on the real system. `docs/power-cut.md` already records the model promising more durability than ext4 gives (revisions 96, 98): the direction that makes proofs unsound. Each persona rule is tagged with its evidence and its direction; a verdict cites the rules it used, and a rule without evidence is named as such.
- **Crash fidelity.** `diff_fs_test` runs without faults and says nothing about crashes. Extend the dm-flakey measurements (which run on WSL2, kernel 6.18; power-cut.md:99) and, if `dmsetup targets` lists `log-writes`, record block writes and replay cut points at flush and FUA, as CrashMonkey does; above a loop device it cuts only at those points (power-cut.md:298), which is stated. A disproof can be replayed on dm-flakey as confirmation.
- **Emulator objects.** Differential tests against the kernel for pipes, eventfd, timerfd, epoll, futexes and `SCM_RIGHTS`, which have none.
  **Done** in revision 198 for one thread and non-blocking descriptors (`src/tests/sysfd_diff_test.zig`): 100,000 random sequences of 48 calls agree. Not compared: calls that wait, and a futex another thread waits on.

## P. Directed exploration

**Done so far** (revision 197): P0.2, P1 and P2 for the simulator's faults, and P5's report, as `Options.explore = .directed` and `Options.targets_report`. A site is a call-recorder group (kind, node, path or peer), not yet a call site. Every untaken fault draw inside an operation is an open target with its run as parent; the child keeps all the parent's forced keys and forces the one; a target is tried three times and then filed as not reached. Revision 200 added P0.4, crash points. Revision 202 added P0.1, edges, with their attribution, frontier and report by source line. Revision 222 added pairs (P0.3), call sites by line, and what one campaign keeps for the next (P5): runs and hashes of runs, not targets, so nothing is keyed by a counter's index. Not done: P3. Hashing attribution into the digest was dropped (see P1).

Goal: drive runs toward targets not yet reached, and report each target as reached or open. "Unreachable within the bound" is claimed only by `exhaustive` (review: a window of one run is not a proof of anything; other prefixes, schedules and draws can still reach it).

### P0. Targets, each in an exact table

The guidance map is hashed and collides; targets get exact tables of their own, separate from it (review).

1. **Edges**: every counter LLVM emitted for code that was compiled, in the user's `Scope`. Pruned branches and uncompiled functions are reported as unmeasured, not as covered. ELF and Mach-O only.
   **Done** in revision 202 (`Options.edge_scope`, `src/search/edges.zig`). A branch without a counter cannot be told from the counters, so the report does not name it; a function with no edge is named.
2. **Call site × outcome class**, for the classes the simulator can produce. Today that is success, `InputOutput` on read/write/sync, short and latency; R1 adds a keyed decision per (operation, error) for the environmental errors, and then those become classes. The denominator is "observed so far", not a known total.
3. **Pairs** of (call site × class, edge) within a window, on request.
4. **Crash point × survival class.** A crash point is today one countdown over all operations; P adds a keyed "crash here?" draw at each sync, rename and directory sync, and summarises survival as the journal prefix kept.
   **Done** in revision 200, without that draw: `Env.crashAt`'s own countdown draw is forced, at every file operation it counts. Survival is a class (all, nothing, names only, data only, a part), forced through one key that is no draw; a part, and which part, is left to the crash's own draws.
5. **Schedules with at most k preemptions** (P4).

### P1. Attribution

- Simulator features: the key of the draw before them is known when they are recorded.
- Edges: a dedicated build with `trace-pc-guard` records the first hit's key in O(1) (std and TARDIS excluded with `@disableInstrumentation` or a scope filter; whether Zig emits a PC table with it is to be checked). Fallback with `-ffuzz` alone: at each decision, sweep only the counters still unseen in the campaign, a set that shrinks.
- A window is a **set of keys from the parent run's recorder**, each with its call site, so a key that drifted to another operation in the child is seen; the child is attributed afresh, not re-identified.
- Re-runs for the determinism check do not attribute; first-hit keys are hashed into the run's digest when attributing, so a nondeterministic attribution is caught.
- **Done** for edges in revision 202, with `-ffuzz` alone: every counter in scope is compared at each draw, so the first and last few times an edge ran in a run are known, not only the first in the campaign. Not hashed into the digest: a first run that initializes something would be called nondeterministic.

### P2. Flip

- Frontier: lines partly run (some of their edges ran, some did not; `aggregate` computes it), in the user's `Scope`, not every untaken `try` in every entered function.
- For a target, replay the parent with a full recorder and domain log, and force each key in its window to each other value of its domain, nearest first. Directed children keep all their forced keys (no random eviction).
- Each target has a replay budget; one whose window holds no draw that could change it is filed as "no decision reaches", for a human.
- `Options.explore = .directed`: one worker, no fork, cold start, with its throughput measured; edges from forked children (shared-memory counters from the fork server) later.
- **Done** for edges in revision 202, with another frontier: an edge that has not run is gone for from the nearest edges of its function that have, since the body of an `if` on its own line is on no line partly run.

### P3. Outcome classes

Merging outcomes whose runs reach the same targets in the following window is a search heuristic only. Proofs do not use classes (they enumerate domains, M2); the wide draws are what proofs must remove.

### P4. Bounded preemptions (with M2, not after it)

**Done** in revision 196 (`ExhaustiveOptions.preemptions_max`, `faults_max`). A fault not taken does not count towards `depth_max` either. With `reduce` the bounds are refused.

- `DomainKind.preempt` tells a preemption from the other `.schedule` chances (store hold, async inline), which the domain log cannot today.
- A preemption taken counts against `preemptions_max`; untaken preemption points do not count toward `depth_max`; non-preemptive scheduling choices stay enumerated (dropping them would be unsound); faults count against `faults_max`. The pick after a preemption is enumerated even when more than `outcomes_max` tasks are runnable.
- The claim: polynomial in the number of steps for fixed k, number of tasks and fault budget.

### P5. Report and persistence

**Done** in revision 222, otherwise than below: the runs that reached something are kept and made again, and tell their targets themselves.

- Per class: reached and open, listed by source line and call site; edges also unmeasured. In the evidence bundle.
- Persisted targets are keyed by (file, function, line, ordinal on the line), not by counter index, which changes with every build; a new corpus file version; edge bits dropped on a build-id mismatch.

Not in scope: a constraint solver for input bytes; branches that depend on input go to `tardis.fuzz` and Zig's fuzzer.

## R. Call rules and expectations

**Done so far** (revision 177): R0's kinds for file operations and R1's `fail` and `delay` with path, node, `skip`, `times` and `until_reboot`, in both modes, with every review point of R0 and R1 above that concerns them. The call API is `env.calls().fail(kind, match, err, count)` and `.delay(kind, match, ns, count)`, not a chained builder: a chain's last value cannot be dropped silently in Zig. Revision 178 added `chance_ppm` and `short`; revision 179 network kinds (`connect`, `accept`, `send`, `recv`, `lookup`); revision 182 R2's expectations, with `CallExpect` fields in place of a chained builder. Revision 183 did R3 as `strayReturns(number, value)` and `strayFile(path, contents)`. Revision 184 did R4 as `Options.record_calls`, without call sites or path patterns. Revision 186 did R5 as `Calls.heldByAnother`: a sharing violation another program causes, for a time. Revision 188 did `seedOnce` as `Env.seedFile(path, contents)`, made at once rather than at the first open. Section R is done.

### R0. The operation vocabulary (public; designed first)

```zig
pub const Op = struct {
    kind: Kind,          // finer than fault.OpKind: open, create, stat, read, write, set_length,
                         // sync, mkdir, delete, rename, chmod, connect, accept, send, recv
                         // (+ system-call mode: pipe, eventfd, epoll_wait, futex_wait: decided in R0)
    node: NodeId,
    process: ?ProcessId,
    path: ?[]const u8,   // only at open/create/stat/mkdir/delete/rename: the directory's path + sub_path
    peer: ?Address,
    bytes: ?u64,
};
```

- Kinds are set at each vtable function, not translated from `OpKind`; the hooks missing today (stat, access, seeks, permissions) are added (review).
- **Paths are matched once**, when a file is opened or created, with the persona's name equality (case folding, normalization, separators, short names); the ids of the rules that matched are stored as a bitmask on the handle, and read, write and sync test the bitmask. With no rule registered the cost is one branch. A rename of an open file keeps its bitmask; an unlinked file keeps it; a hard link matches by the name it was opened by (review: going from an inode back to a name is a scan of the dentry table).
- **The call site is lazy**: computed only when a rule or expectation asks for it, or in recording and coverage modes; module-relative, normalised to the first frame outside std, TARDIS and libc; documented as stable only in debug builds. In system-call mode it needs an unwind from the signal frame, which takes `std.debug`'s lock: done untrapped, as revision 169 does for allocations (review).
- **One system call, one operation.** On entering the emulator a system call pushes its operation as the outer one; the `std.Io` calls it makes inside (root fsync's open, `truncate`'s open, a Unix socket's path file) are internal and match no rule. A connect continued in a daemon task keeps the operation of the call that began it. Stores to a mapped file are not operations.
- **Tasks under test only.** Harness tasks (the nemesis, hostile peers) match no rule unless the rule asks.

### R1. Rules

```zig
var calls = env.calls();
try calls.on(.open, .{ .path = "/etc/app.conf" }).seedOnce(.{ .contents = "port=8080\n" });
try calls.on(.connect, .{ .peer = .host("db", 5432) }).fail(error.ConnectionRefused).times(2);
try calls.on(.sync, .{ .path = "data/*.wal" }).delay(.ms(40));
try calls.on(.write, .{ .path = "data/*" }).chance(10_000).short();
```

- `on(comptime kind, pattern)`: the kind is comptime, so `fail` is checked at compile time against the intersection of the error sets that kind covers; `failErrno(E)` for system-call mode; a silent fallback in `castError` becomes a panic (review).
- **Where actions run.** `delay` runs at the latency point, before the handle is resolved; only non-yielding actions (`fail`, `short`) run in `injected` (review: a yield after `fileHandle` resumes on an inode another task or a crash may have dropped).
- **Consistency.** `seedOnce` writes the contents if the file is absent, once, and is durable like a setup file (revision 188: `Env.seedFile`, made when called, since a file made at the first open would be missing to a `stat` before it). `fail` is limited to environmental errors (I/O, no space, access, quota, resources) unless `.inconsistent()` is given, since `fail(FileNotFound)` on an open contradicts a later `stat`. The model's semantics after a failed sync (data stays dirty and a later sync persists it, Sim.zig:4142) are documented, with an option to drop the dirty pages as Linux may.
- **Counting.** Every matching rule counts an operation; the first that is due acts (`injectIoErrorAfter`'s current behaviour, fault.zig:113-125, kept under its regression test, fs_test.zig:139). `.times(n)`, `.skip(n)` (renamed from `.after(n)`, which R2 uses for order). Several rules on one operation: the first due acts, the others only count.
- **Draws.** `chance` is keyed by (rule id, task path, that rule's match count) on a new stream appended at the end of `Stream`, so adding or removing a rule does not shift the others' draws or existing tokens; it registers as a boolean domain, so `exhaustive` enumerates it.
- **Storage and lifetime.** A fixed table owned by the simulator (like the targeted plan's 16 slots), patterns copied in; cleared at the end of a run; kept across a reboot unless `.untilReboot()`. Registering a rule makes the run ineligible for a warm start; rule counters are part of `merge`'s state.
- `injectIoErrorAfter` becomes a rule.

### R2. Expectations

```zig
try calls.expect(.rename, .{ .path = "data/current" }).atLeast(1)
    .after(.sync, .{ .path = "data/current.tmp" });
try calls.expectNone(.open, .{ .path = "/home/**" });
```

- Counts checked at the end of the run. An order broken online fails the operation's task with `error.ExpectationFailed` through the same path as `always`, naming the expectation and the call site. Per run; `.perBoot()` per boot.
- The guide steers toward invariants ("the rename always follows the sync"), not scripts.

### R3. Rules for calls the simulator does not answer

```zig
try calls.onStray(.{ .syscall = 102 }).returns(1000);                         // getuid
try calls.onStray(.{ .path = "/proc/self/cgroup" }).reply(.{ .contents = "0::/\n" });
```

- A stray call matching a rule is answered by it. Linux system-call mode only; not portable. The harness's own calls (`expected`, `hostPath`) never match, so a `/proc/**` rule cannot capture the harness reading `/proc/self/exe`.
- No pass-through to the host.

### R4. Record, then edit

`TARDIS_RECORD_CALLS=path` writes the operations a check made, grouped by (kind, path pattern, peer, call site) with counts, as commented-out `on` and `expect` lines.

### R5. Persona errors

An error only one persona has. Two were named: an NTFS sharing violation and an APFS normalization clash. The clash is in the model (`Persona.normalizationInsensitive`). The sharing violation is not one the model gives by itself: since revision 181 the test's own handles share everything, as Zig opens them, so it comes from another program and the test says when (`env.calls().heldByAnother(pattern, ns)`, revision 186). The error is `error.FileBusy`, which `std.Io` already has; in system-call mode it is `EBUSY`. No differential test checks it.

## Order

1. **S1–S5** (independent; each its own revision).
2. **R0**, then **R1** with the keyed per-(operation, error) decisions, then **R2**.
3. **M1**, and the M4 crash-rule evidence it needs before any proof involving crashes.
4. **M2 with P4.**
5. **P0–P2** with simulator features first, then edges; **P5**.
6. **R3, R4, R5, P3**, the rest of **M4**; **M3** last.

M does not depend on R0 (`lin.zig` histories use the model's own `Input` and `Output`); the simulator-stamped recorder of M1 does.
