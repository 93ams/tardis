# Stability and versioning

This is the policy TARDIS holds from version 1.0. Until then the version
is `0.x` and anything may change between releases. The
[changelog](../CHANGELOG.md) says what did, including every revision known
to change what existing seeds do, and 0.x release notes say so too.

One person maintains TARDIS (plan3.md H2). Every promise on this page is
that person's, and is sized to what one person can keep.

## Versions

Semantic versioning, read for Zig. From 1.0:

- **Patch** releases fix bugs. A test that compiled still compiles.
- **Minor** releases add things: declarations, struct fields with
  defaults, enum tags, members of error sets, options, faults. A test that
  compiled still compiles and checks the same properties, with two
  exceptions you can avoid:
  - a `switch` that names every tag of a TARDIS enum (`Persona`, `OpKind`,
    `CrashMode`, `SimMode`, ...) or every member of `tardis.Error` stops
    compiling when one is added. Give such a switch an `else` branch;
  - the runs a seed selects may change (see Seeds below).

  A new fault or behaviour in a minor release is off by default and draws
  nothing from the seed while off, so existing seeds keep their runs.
- **Major** releases may remove or change public declarations.
- **Moving to a new Zig version** happens in a minor release (see The Zig
  version). What Zig's own standard library changes in that move is
  outside this promise; TARDIS's declarations stay compatible otherwise.

Only the latest release is supported: fixes are not backported, and older
Zig versions get no fixes.

## What is public

Public from 1.0, by name:

- From `@import("tardis")`: `check`, `sim` and `Simulation`, `exhaustive`
  with `ExhaustiveOptions` and `ExhaustiveResult`, `traceHash`,
  `traceJson`, `Env` (its methods; not its `sim` field), `Process`,
  `Options` and the types its fields use (`Preset`, `Persona`,
  `CrashMode`, `OpKind`, `FaultOptions`, `NetOptions`, `Limits`,
  `Schedule`, `SimMode`, `Ppm`, `NodeId`, `ProgressBound`, the report
  types), `Error`, `FailureLog`, `Chaos` and `Nemesis`, `atomic`, `lin`,
  `elle`, `ledger` and `Histogram`, `fuzz.Generator` (as `Generator`),
  `fuzzInput`, `assertSometimes`, `isSimulated`, `yield`, `threadId`,
  `runSeed`, `default_campaign_seed`, `nodes_max`, and the `*_supported`
  constants and `*Available` functions.
- From `@import("tardis_sec")`: `SecurityConfig`, `withSecurity`,
  `default_config`, the `assert*` functions, `verifyExhaustive`,
  `Campaign`, `evidence`, `writeSarif`, `signEvidence` and `merkleRoot`,
  and the functions a test calls to mark data or scope (`markSecret`,
  `markSanitized`, `markTenant`, `withTenant`, `bindNodeTenant`,
  `requirement`, `criticalCheck`, `criticalEql`, `Shared`, `Mutex`,
  `work`, `untrustedInput`, `enterSandbox`).
- In `build.zig`: `addInstrumentedObject` and the fields of
  `InstrumentedObject`, `addRaceTest` and those of `RaceTest`
  (experimental), and the options `-Dsec` and `-Dlibc`. The other
  build options are for developing TARDIS itself.
- The environment variables in the README's "When a test fails" table,
  and `TARDIS_SEC`.
- The `tardis` program's commands and their `-o json` output.
- Three lines of a failure report, which programs read (`tardis scan`, the
  reusable `.github/workflows/campaign.yml`): the `tardis: FAILED ...`
  line with its `iteration`, `persona=` and `seed=` fields, and the two
  `replay with:` lines, `TARDIS_SEED=... TARDIS_PERSONA=...` and
  `TARDIS_REPLAY=<token>`. The rest of a report is for people and may
  change in any release.
- The replay token's syntax (`persona:seed:keys:forced`), so tools can
  pass it on. Its meaning is not stable across releases (below).
- The VS Code extension in `editors/vscode/` (revision 230).
- The page a failure leaves in `trace_dir` (revision 229): its name, its
  markup and what it says.
- The structure of the Chrome trace JSON (`traceJson`, `trace_dir`); not
  its event names.
- The inputs of `.github/workflows/campaign.yml`.
- The file formats of an evidence bundle. A bundle replays only under the
  release that made it: it holds trace hashes, which change when seeds do.

Not public, although Zig lets a test reach them: `tardis.Sim` (and
`Env.sim`), `decide`, `fault` (but for `FaultOptions` and `OpKind`),
`vfs` and `net` (but for the types named above), `trace`, `shrink`,
`explore`, `sec_seam`, `Options.task_locals_resolved`, and in
`tardis_sec` the shadow-memory types, engine internals and constants.
In `tardis` their doc comments say "Internal"; in `tardis_sec` whatever
the list above does not name is internal. Anything under `src/` that the
two modules do not export is internal too.

## Seeds and replay tokens

This is the promise that matters most to a test suite, and the one most
easily broken by accident. It holds for a test body that is itself
deterministic (`check` re-runs every 16th iteration to find one that is
not), with `Options.shrink_seconds_max` unset (a time budget makes which
shrunk run you get depend on the machine's speed).

- **Within one release, a seed means one run.** The same seed, persona and
  options give the same decisions in every build mode and on every
  platform the suite runs on. What pins this: a recorded trace hash of
  one scenario in `src/tests/determinism_test.zig` (one node, the
  `linux_ext4` persona, three tasks, a mutex, file writes and a power
  loss), checked by CI in Debug and ReleaseSafe on Linux (x86_64 and
  arm64), macOS and Windows; and the seed-derived numbers on the `exact`
  lines of `scripts/bench_budgets.txt`, checked on Linux and at release.
  Other features (the network, generated input, PCT, system-call mode)
  are covered by the suite's replay tests, not by a pinned hash.
- **Within one release, a replay token replays the run it was printed
  for**, given the same code under test, options and Zig version.
- **Across releases, a seed may mean a different run**, in any release,
  patches included. New faults and decision streams are added so that old
  seeds keep their meaning (off by default, drawing nothing while off),
  but this is not promised. The release notes say when a release is known
  to change what existing seeds do; the release script warns when the
  pinned hash or an `exact` budget changed and the notes do not say so.
- **A token from another release is not detected.** Tokens carry no
  version: one from another release replays whatever run its decisions
  now select, which may pass. Likewise a token stops reproducing its
  failure when the code under test changes how many decisions it draws
  before it; `TARDIS_REPLAY_FUZZY` exists for that case.

So: commit seeds and tokens for regressions if you like, and expect to
refresh them when you upgrade TARDIS or change the code they exercise. A
regression test that states its property and runs a few hundred seeds is
more durable than one pinned token.

## Supported platforms

Windows and Linux on x86_64, as the README's Requirements say. CI also
runs the suite on macOS (arm64) and Linux on arm64; until those pass
there in full they are not supported, and the promises above that name
platforms mean the supported ones. At revision 213 the library's suite
passed as an arm64 Linux program under emulation (QEMU, on an x86_64
kernel), which is not a run on an arm64 machine.

## The Zig version

TARDIS implements `std.Io`, which is still changing. Each release names
the one Zig version it supports. When a new Zig version is released, a
TARDIS release for it follows as soon as practical; no date is promised.
The previous Zig version is not supported after that. A scheduled build
against Zig's master branch (`.github/workflows/zig-master.yml`) gives
early warning of what the next version breaks.

## Experimental features

Free to change in any release, and marked "Experimental
(docs/stability.md)" in their doc comments:

- system-call mode (`Options.mode = .syscalls`) and what it emulates,
  with `Options.processors`, `Options.thread_preempt_ppm`,
  `Options.thread_preempt_instructions`, `syscall_root_fd`, `syscallThreadsAvailable`
  and `droppedInCallSeed`, and several processes per node
  (`Env.spawnProcess`, `Env.killProcess`, `Env.processAlive`,
  `Env.processOf`, `Env.signalProcess`, `Signal`, `catchSignal` and its
  three relatives of `Env` and `Process`, `Process.inherited_files`,
  `inherited_dirs`,
  `ProcessId`, `Env.CrashAt.process`);
- the stray-system-call trap (`Options.trap_syscalls`);
- the virtual time-stamp counter (`Options.virtual_tsc`);
- answers for commands (`Env.answerProgram`, `Answer`, `Answered`,
  `Process.answer`, `Error.UnexpectedCommand`);
- a file lock of another program (`Env.lockedByAnother`);
- `inotify` in system-call mode, `ResourceLimits.watches` and
  `ResourceLimits.watch_events`;
- hostile peers (`tardis.peer`), and services that fail
  (`tardis.services`);
- the instrumented-object detectors of `tardis_sec` (shadow memory, the
  race detector, lock order for `std.Io.Mutex`);
- state merging in the exhaustive search (`ExhaustiveOptions.merge`).
- rules and expectations on operations (`Env.calls`, `tardis.rules`,
  `CallKind`, `CallMatch`, `CallCount`, `CallExpect`, `CallAfter`,
  `Error.ExpectationFailed`), and answers for stray calls
  (`Calls.strayReturns`, `Calls.strayFile`), recording a check's
  operations (`Options.record_calls`), a file another program holds
  on NTFS (`Calls.heldByAnother`), and files seeded before the code
  starts (`Env.seedFile`).
- what revision 187 added: devices and clones (`Env.mountDevice`,
  `DeviceOptions`, `tardis.cloneFile`, `CloneError`, the rule kinds
  `.hard_link`, `.clone` and `.spawn`); the locks that are scheduling
  points (`tardis.sync`); a spawned program's working directory,
  environment and end (`Process.cwd`, `Process.environ`,
  `Process.getEnv`, `Process.term`, `tardis.any_program`); and in
  `tardis_sec`, declared sinks (`markTainted`, `labelsOf`, `isSecret`,
  `isTainted`, `checkSink`, `checkSinkFor`, `SinkWriter`, `Labels`,
  `DeclaredSink`) and `CheckedMutex` and `CheckedRwLock`.
- what revision 189 added: the system's resource limits
  (`Env.setResourceLimits`, `ResourceLimits`, `faults.no_space_ppm`,
  `faults.fd_quota_ppm`) and the regressions file
  (`Options.regressions`).
- what revision 190 added: a mounted device's own size
  (`DeviceOptions.disk_pages`), and sockets and pipes counted among
  `ResourceLimits.open_files`.
- what revision 191 added: a mounted device's own number of files
  (`DeviceOptions.files`), and system-call mode's descriptors counted
  among `ResourceLimits.open_files` from the call that makes them.
- what revision 192 added: every number of a descriptor in system-call
  mode counted among `ResourceLimits.open_files` (`dup`, `F_DUPFD`,
  `dup2`, a descriptor received in a message).
- what revision 193 added: crashes in linearizability histories
  (`lin.History.crash`, `History.invokeOn`, `History.indefinite`,
  `Status.indefinite`, `History.Crash`, `Op.node`,
  `Violation.stuck_crash`, a model's `crash`) and the `lin.Log` model.
- what revision 194 added: linearizability histories recorded through
  the simulator (`Env.linRecorder`, `lin.History.initRecorded`,
  `lin.Recorder`, `lin.Event`, `lin.Stamp`, `Op.call_ns`, `Op.ret_ns`,
  a model's `hashInput` and `hashOutput`, `error.HistoryMisrecorded`).
- what revision 196 added: verdicts (`tardis.verify`, `VerifyOptions`,
  `Verdict`, `DrawClass`, `tardis.version`), bounds on the exhaustive
  search (`ExhaustiveOptions.preemptions_max` and `faults_max`,
  `ExhaustiveResult.preemption_bounded`, `fault_bounded`, `truncated`
  and `unenumerated_classes`) and `Options.latency_classes`.
- what revision 197 added: directed exploration (`Explore.directed`,
  `Options.targets_report`, `TargetsReport`, `Target`, `TargetStatus`,
  `TargetOutcome`) and a domain entry's `path`.
- what revision 200 added: crash points as directed targets
  (`CrashSurvival`, `TargetOutcome.survival`, `nth`,
  `crashes` and `process`; `Target.persona`; a `Target.kind` that is null for a crash the body made).
- what revision 202 added: edges as directed targets
  (`Options.edge_scope`, `EdgeScope`, `TargetsReport.edges`,
  `EdgesReport`, `EdgeTarget`, `EdgeStatus`, `edges_instrumented`).
- what revision 205 added: a disk that lies (`faults.disk_lost_ppm`,
  `disk_misplaced_ppm`, `disk_flip_ppm`, `read_flip_ppm`,
  `Calls.damage`, `Calls.flip`, `DiskDamage`, `DrawClass.disk_damage`).
- what revision 206 added: `tardis.strength` (`StrengthOptions`,
  `Strength`, `OmitKind`, `OmitSite`).
- what revision 207 added: `tardis.workload`.
- what revision 208 added: `Env.slowDisk`, `fillDisk` and `healDisks`,
  and `Nemesis`'s `node_0`, `recovery_crashes`, `one_way`, `slow_disks`,
  `slow_disk_ns`, `full_disks`, `process_kills`, `process_killed` and
  `actions`.
- what revision 209 added: `Options.explain`, `ShrinkReport.explanation`
  and `tardis.explain`.
- what revision 210 added: `NetOptions.bytes_per_s` and `links`,
  `LinkShape`, `LinkRule`, `Env.shapeLink`, `slowLink`, `slowNode` and
  `healNodes`, and `Nemesis`'s `slow_links`, `slow_link_ns`, `slow_nodes`
  and `slow_node_ns`.
- what revision 211 added: `tardis.cluster` and `tardis.Cluster`.
- what revision 212 added: `Options.permissions`, `Env.setUser`,
  `fileAttrs` and `setFileAttrs`, `tardis.User` and `FileAttrs`.
- what revision 214 added: `NetOptions.ipv6`, `Env.address6`, `cutIp6`
  and `healIp6`.
- what revision 215 added: `Options.thread_preempt_ppm` and
  `thread_preempt_instructions`.
- what revision 216 added: `addRaceTest` and `RaceTest` in `build.zig`.
- what revision 217 added: `Options.atomics`, and `tardis.sync`'s
  `Event`, `Condition`, `Semaphore` and `Queue`.
- what revision 218 added: `tardis.Signal`, `Env.signalProcess` and
  `processOf`, and the `catchSignal`, `ignoreSignal`, `waitSignal` and
  `takeSignal` of `Env` and `Process`.
- what revision 219 added: `Limit.sys_signal_processes`.
- what revision 220 has in system-call mode: processes (docs/threads.md).
- what revision 221 has there: `io_uring`, and `Limit.sys_rings`,
  `sys_ring_requests`, `sys_ring_completions` and `sys_ring_buffers`.
- what revision 224 added: `Explore.branching` and `ExploreReport.places`,
  `places_named` and `branched_runs`.
- what revision 223 added: `VerifyOptions.skip` (`Skip`,
  `Assumptions.skip`, `error.NotInstrumented`) and `tardis.instrumented`.
- what revision 236 added: `tardis.tla`.
- what revision 234 added: `TargetsReport.lines.no_room`, and in
  `TargetsReport.pairs` on which side of a branch the fault came
  (`edge.after`).
- what revision 222 added: `Options.directed` (`DirectedOptions`),
  `TargetsReport.pairs` (`TargetPairs`) and `again`, `Target.line` and
  `file`, and what directed exploration keeps in a corpus file. Another
  build of TARDIS may start such a file afresh.
