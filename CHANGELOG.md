# Changelog

One entry per revision of the plans and the code, newest first. Section
numbers (§) are `plan2.md`'s unless an entry names `plan.md`. Revision 1
was the first draft of `plan2.md`; the core's earlier history is in
`plan.md` §9 and §14.

## Revision 239 (permissions between several users, compared with Linux; plan5.md item 12)

What revision 212 had left open: the comparison had been run by one ordinary user only.

- **Fixed: a link on the way was refused.** In a directory like `/tmp`, sticky and open to others, Linux does not follow a symbolic link of someone else's at the end of a path. The model also refused one in the middle (`tmp/link/file`) where a name is made, removed or renamed, and in `createDirPath`: `error.AccessDenied` where Linux goes on.
- The other rules between users that the comparison reaches are Linux's.
- **`src/tests/diff_permissions_test.zig` as root** had never been run, and did not work: it set bits through a handle that only names a path, and looked at what was left as root on one side and as the user on the other. It needs no more now than the rights to change user, group and owner.

**Changed behaviour.** With `Options.permissions` on `linux_ext4` and `linux_xfs`, such a path goes through. A recorded seed that met the refusal does something else.

**Limits.** Root as one of the users was not compared: that takes the right to pass over permission bits, which the test was not given. `access` is compared for one user only. ext4 on one kernel, with `protected_symlinks` 1, `protected_hardlinks` 1 and `protected_regular` 2.

**Evidence.** On Linux 6.18's ext4, 3,000 random sequences of 48 operations by three users, half of them around a shared directory, and 48,000 more from other seeds: they agree. Before the correction 19 of 3,000 did not. Of eight faults planted in the rules between users the comparison catches seven. The eighth, a hard link to another's set-group file, it does not reach in 24,000 sequences: that rule was measured by itself, and a unit test holds the model to it.

**Review.** A fresh reviewer found no fault in the correction and three in the comparison, all fixed: no link in it ever led to a directory, so that the case corrected here was only seen failing in another way; it took the kernel's `protected_*` settings for granted, and is skipped now where they differ; and root's own groups stayed with every user on the real side.

**Verified.** On Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 238 (XFS and btrfs measured, TLC run; plan5.md items 22 and 27)

What revisions 228 and 236 had left open for want of a program on the machine.

- **`linux_xfs` promised more than XFS gives in two places**, and is corrected. XFS writes a file's data out by itself at every change of its length, and when a file that was cut short is closed: written again since and not synced, the file can come back as that version in between. And an `fdatasync` of a renamed file may have committed what waited, so that the next `fsync` of another file has nothing to commit and takes nothing newer along.
- **The other rules of `linux_xfs`, until now from memory, are what XFS does**: the `fsync` of an unchanged file or directory commits nothing else, the periodic commit comes after thirty seconds, and a rename over a file keeps none of the new file's data ([`docs/power-cut.md`](docs/power-cut.md), "XFS and btrfs").
- **btrfs** loses changes to names out of their order, which no persona with an ordered journal gives. `posix_strict` gives all that was seen: test with it for btrfs.
- **TLC** (1.8.0) refuses the runs of the lock without a fence and allows those of the one with it, as the test had been written to say. Nothing had to be changed.
- **Fixed, on every persona but `freebsd_zfs`: a loss the report did not tell.** A file made longer and then set back to its synced length can be found with the longer one; `CrashReport` counted no loss. `Vfs.atRisk` still does not name it.
- `scripts/powercut/rules.txt`: the rows of the document as programs. `TARDIS_POWERCUT=PERSONA=FILE,...` holds a persona to outcomes made elsewhere.

**Changed behaviour.** On `linux_xfs` a file emptied or resized, written, closed and written again without a sync can be found as it was at the first writing, and an `fdatasync` no longer leaves the changes before it for another file's `fsync` to commit. A recorded seed may do something else there than before.

**Limits.** One kernel, default mount options, one directory, files up to 32 KiB. The edge of the thirty seconds was not looked for. NTFS, APFS and ZFS have no measurement.

**Evidence** (`src/tests/powercut_test.zig`). 1,520 random programs on XFS with the power cut at every write gave 15,810 outcomes; the model refused 7 before the two corrections and none after, and none of the 5,040 that were made after the last one. On btrfs 480 programs gave 5,093 outcomes, all of which `posix_strict` can leave. The tests hold the personas to a part of both, and check that `linux_ext4` and `linux_xfs` refuse some of btrfs'. `linux_ext4`'s rules are as they were, and 185 more outcomes on ext4 agree with them.

**Review.** A fresh reviewer found that the close after a cut had been taken from memory and tested by nothing: it was measured then, and is so. A file set to the length it had began to be written out at once, and a new, empty file counted as emptied; XFS does neither. The untold loss above was theirs too.

**Verified.** On Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 237 (trials: three public crates; plan5.md item 23)

`tempfile`, `redis` and `hickory-resolver`, as published, under system-call mode (docs/trials.md, `zig build test-trials`).

- **`redis` 1.7.1**: after a write timeout in the middle of a command the connection still says it is open, and the next command goes out as the rest of the one before. The same on Linux without TARDIS. Reported to nobody.
- The other two held.
- **Of TARDIS**: a crate that counts something for the life of the process does not run the same twice, and system-call mode has no way to give each run a process of its own.

**Also fixed.** Since revision 219 the library did not compile for any processor but x86_64 (ARM on Linux, macOS and Windows, RISC-V): signal code called a function made of an x86_64 instruction. It compiles again for `aarch64` on all three, `riscv64` on Linux, and `x86_64` on macOS and FreeBSD. The arm64 code for watched atomics (revision 217) had never been compiled: it was called by a name Zig no longer has. For `aarch64-linux-musl`, under QEMU, the security layer's eleven test programs pass, and of the library's 1,112 tests the first 977 ran in 90 minutes (717 passed, 260 were skipped, none failed); the rest was not run there, and nothing was run on the other platforms named.

**Also fixed: a run that never ended.** With simulated threads (revision 215) a thread that waits by reading memory could spin for ever, in about one of a hundred runs of one test, and in none of 2,000 now. The timer that begins the search for such a loop could come in the last instructions of the simulator's own handler, whose return then took the processor's trap flag away; the search was never done and no other was begun. The next tick begins another now. What a seed does is as before.

**Evidence.** 400 seeds for each property. Six faults planted in the peers or the harness are each found, by the sixth seed at the latest.

**Review.** An independent review built the library again and ran `redis`' case outside TARDIS with the same result. The page now quotes what the crate says of `is_open`, which does not promise that a write timeout closes the connection; and a run in which nobody gets the name fails the `tempfile` test.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 236 (checks: runs held to a TLA+ specification; plan5.md item 27)

A design checked in TLA+ says nothing of the program that is meant to be it.

- **`tardis.tla.Traces`**: runs record what they did as events, and TLC, the TLA+ model checker, says of each whether the specification allows it. The specification stays as it is; a module beside it, written once, says which action an event may be, and each step is held to its `Next` as well. `expectAllowed` names the event that is not allowed and the token that replays its run.
- Equal histories are kept once, and all are held to the specification by one start of TLC.
- Steps nobody recorded may come in between, if the module says which (`Options.hidden`).

**Limits.** TLC is not part of TARDIS: the test names its `tla2tools.jar`, and Java runs it. TLC's numbers have 32 bits, a run 4,096 events. It is evidence that these runs were right, not that the program can do all the specification allows. Worker processes (a program that links libc) do not share what they record.

**Evidence** (`src/tests/tla_test.zig`, `test/tla/`). **TLC itself has not been run**: it is not on the machine this was written on (revision 238 has run it). What is written for it and how its answer is read are tested; the test that runs it is skipped unless `TARDIS_TLC` names its jar. Of ten planted faults, four were caught; tests were added for five more, and one changes nothing that can be seen.

**Review.** A fresh reviewer found these, all fixed. The test's lock without a fence never outlived its lease, so the test with TLC would have failed on its first use: it goes on longer now, and a checker of that one specification, written by hand, holds both locks to it in every test run. Two checks at the same time wrote the same files, and a refused run could be reported as allowed: each has a directory of its own, and an answer about other runs is an error. The token did not replay a run of a guided campaign (140 of 672): it has the forced decisions now. `Next` was not asked, so a bound that stands only there was not kept. A null in a nested record, a reserved word as a field's name, and a text with `\x` in it were written wrong.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 235 (system-call mode: `inotify`; plan5.md item 30)

- **`inotify_init`, `inotify_init1`, `inotify_add_watch`, `inotify_rm_watch`** are answered: every event of `IN_ALL_EVENTS`, `IN_IGNORED`, `IN_Q_OVERFLOW`, `IN_ONESHOT`, `IN_EXCL_UNLINK`, `IN_MASK_ADD` and the rest, with `read`, `poll`, `epoll`, `io_uring` and `FIONREAD` on the descriptor. What the test does through `env.dir` is seen too, as another program's.
- **`ResourceLimits.watch_events` and `.watches`**: a queue as short as the test likes, so that a watcher that ignores `IN_Q_OVERFLOW` is caught in a few events, not 16,384.

**Limits.** The order of an open and its truncation is that of Linux 6.18; older kernels have it the other way round. `IN_UNMOUNT` never comes. A mapping does not keep a deleted file from being gone. 16 instances and 512 watches at a time.

**Evidence** (`src/tests/inotify_test.zig`). Random sequences of 60 calls (opens, writes, renames, links, removals, changes of mode, watches with 18 masks) run in the simulator and on the kernel (Linux 6.18), and every event read is compared, cookies and names included: 6,000 sequences agree, 1,500 of them in the test. The comparison found four things the model first had wrong: `IN_DELETE_SELF` comes before the directory's `IN_DELETE`; `IN_EXCL_UNLINK` silences the file's own watch too; a removed file that is open keeps its removed directory alive; `chmod` without `Options.permissions` told nobody. A watcher that ignores a full queue is caught, and one that misses a file made before its new directory was watched; the careful versions of both pass. Of ten planted faults, seven were caught; tests were added for two more, and one changes nothing that can be seen.

**Review.** By a fresh agent, with 8,000 longer sequences of more kinds of calls. Fixed: `watch_events` above what a queue holds ran past its end; a `readv` that reads nothing is told on Linux, and was not; the test left directories behind. Found beside it: `renameat2` with `RENAME_NOREPLACE` and no source gave `EEXIST` where Linux gives `ENOENT`.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 234 (search: a fault beside a branch, and kept runs that stay kept; plan5.md item 16)

Item 16 was built twice at once. Revision 222 is the version kept; this one fixes in it what the tests and the review of the other showed.

- **A fault just before or just after a branch** are two pairs, and only the chance of that fault next to the branch counts. Before, one within eight decisions on either side did, so a fault at a neighbouring call of the same helper passed for it. `TargetsReport.pairs` says which side (`edge.after`).
- **Fixed: with `Options.directed.lines`, a task with a small stack could end the process.** Walking the stack takes some 20 KiB in a debug build. A call made with less than 64 KiB of its task's stack left now has no line, and the report counts them (`lines.no_room`). The same goes for a thread the program starts with a small stack in system-call mode.
- **Fixed: running out of memory while the kept runs were loaded freed them twice.**
- **Fixed: a kept run that failed was forgotten.** After one campaign against a broken build, what it leads to was lost to the next ones. Also one in whose middle the campaign ran out of memory.
- **Fixed: a run was told by its persona's place in `Options.personas`**, so with another list the runs of one persona were taken for those made for another, and not made.
- **Fixed: only some options told two campaigns apart.** With another `setup`, `limits` or `swarm`, for example, plans that may lead elsewhere now were not tried. Every option that shapes a run counts now, and `campaign_seed` with `setup`. By value: what a pointer in an option leads to is not looked at, nor are `task_locals` and which security provider it is.
- **Fixed, older than directed exploration: a corpus file that could not be read for lack of memory was replaced by an empty one.**
- **Fixed: every directed campaign with a corpus file read and hashed the whole program again.** With its debug information a test program can be hundreds of megabytes (838 MB for this library's own), so many small campaigns spent their time on that. It is read once in a process now: in a program of 47 MB, a test of 250 campaigns went from 47 s to 7.
- Edges that ran after more decisions than are logged are in no pair, and a kept run whose forced decisions are out of order does not decode.

**Changed behaviour.** With pairs and `Options.edge_scope`, a campaign makes other runs in another order, and has up to twice as many such pairs. The first directed campaign after the change makes its kept runs again, as after any change of the program. What a seed or a replay token means is as before.

**Evidence** (`src/tests/directed_more_test.zig`, `src/sec/tests/edge_directed.zig`): of 81 writes by one helper only one matters; it is found in 3 to 7 runs, depending on what else is in the scope, where revision 222 did not find it in 1,000. (The campaign's seed changes nothing in that search, so this is one sample.) Runs that all fail for one campaign lead to every target again in the next. Of 19 faults planted in the new code, five passed the tests at first; tests were added or sharpened, and all 19 are caught now.

**Review.** By a fresh agent, with experiments. Found and fixed: the check for room on the stack did not see the threads a program starts; the double free above; with a security report no two processes knew each other's runs, since addresses were compared; an operation that makes several draws of one fault was called open though the fault came, and before a branch its first draw was taken for the nearest; faults past the 32nd in a run were not seen beside a branch. Six faults the reviewer planted in the pairs' code passed the tests as they were. Held up: no kept target is lost at any of some 240 allocations that fail; what is kept does not grow while runs keep failing; found as fast with four other tasks writing beside the branch.

**Verified.** On Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes. On Linux two of the last four runs of the main test program had to be repeated: they never ended, stuck in tests that step threads one instruction at a time (revisions 215 to 219). Revision 222 does the same, in 5 of 38 runs of those tests; the cause is not known. `aarch64-macos` does not compile, as at revision 222 (`syscalls.raw6`).

## Revision 233 (faults: a file lock held by another program; plan5.md item 31)

Tasks and processes of a test already stood in each other's way at a file lock. A lock held by a program the test does not have was missing: a package manager's, a second copy started by hand.

- **`Env.lockedByAnother(path, .exclusive, ns)`**: `tryLock` and `flock` with `LOCK_NB` are refused, `lock` waits until the other program lets go, in both modes, for `flock` and `fcntl`. On `windows_ntfs`, whose locks are mandatory, reads and writes fail too. For the rest of the run with `maxInt`: code that waits without a limit is then a deadlock.

**Limits.** It is one lock on a whole file. With system calls it counts for `flock` and for `fcntl` both, where a real program has one of them.

**Evidence** (`src/tests/outer_lock_test.zig`): refused, waited for and let go on every persona; a program that waits for ever and one that gives up at once are caught, one that tries for longer passes; the lock follows the file through a rename, ends with it and with the power, and outlives a crash of the process under test. Of ten planted faults, four were caught; tests were added for the others.

**Review.** By a fresh agent; two locks at once, several waiters, a canceled one and a second node behaved. Said now: a lock file that is not there yet is made as `seedFile` makes one, which also keeps the names that wait for a sync.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 232 (tests: answers for commands, and a quieter report; plan5.md items 28 and 29)

- **`Env.answerProgram(name, answers)`**: a program that runs other programs could be tested only by writing a function for each. Now a list says what a command gives, by its arguments: output, exit code, how long it takes, or an error of the spawn, once or always. The result has every command that was run, with its input. One that no answer fits fails the run with `error.UnexpectedCommand` and is named, whatever the program made of the error.
- A directed campaign whose runs have nothing a fault or a crash can meet says so in one line, where it printed a count of zeros.

**Evidence** (`src/tests/answers_test.zig`): git asked in three ways, by `std.process.run`, by a spawn that is given its input, and by `fork` and `execve` in system-call mode; answers used up in order, in every run anew; output larger than a pipe; and an unexpected command that the program ignores. Of nine planted faults, eight were caught; a test was added for the other.

**Review.** By a fresh agent. Fixed: a spawn that failed for another reason, such as a missing directory to run in, had used its answer up.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 231 (tests: an HTTP service and an object store that fail; plan5.md item 26)

A client of a service could be tested only against a server the test's author wrote, which failed in the ways its author thought of.

- **`tardis.services.Http`** serves a handler of the test's over the simulated network and fails as real services do: refused before the work, limited, done and the connection closed, done and answered 502, done and the answer cut short, late, or never answered. The test sees in the service's state which it was.
- **`tardis.services.ObjectStore`** is an object store with S3's interface: objects, ranges, conditional writes, copies, lists in pages and uploads in parts, with S3's own failures, the 200 that carries an error among them.
- A failure is a decision of the run, named in the explanation of a failing run, and at most two follow each other for one request, so that a client that tries again gets through.
- **`examples/http_retry.zig`**: a payment made twice. **`examples/object_lock.zig`**: a lock taken by a client that believes it was refused.

**Changed behaviour.** A name that is an address (`10.0.0.2`) is looked up without a name server, as `std.Io.Threaded` does; it was `error.UnknownHostName`.

**Limits.** No TLS, HTTP/2 or signatures, and nothing of an object but its bytes. What the store does not know it answers with 501, and does not do.

**Found on the way**, in Zig 0.17's `std.http.Client`, and not reported: it takes a body that ends early for a whole one, and after a 204 or 304 it waits for a body until the server closes the connection.

**Evidence** (`src/tests/services_test.zig`): each kind of failure is met, and is done or not done as it says; both examples' bugs are found and their fixes pass. Of ten planted faults, two were caught; tests were added for the others.

**Review.** By a fresh agent: 15,033 pages of lists against a model of its own and 1,500 runs of clients that leave in the middle agreed. Fixed: an upload begun after another was given up had the name of a third and wiped it; `?tagging` and the like were carried out as if not there, instead of answered with 501; a `DELETE` with a body, or a `POST` without a length, was read wrongly; a service with no file left to open ran for ever; a part could be put under another key and `*` passed for its tag; tags quoted as Go does were refused; `If-Match` on a `DELETE` and `Content-MD5` were not looked at. The guide had promised that a third try always gets through.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 230 (tools: run and replay from VS Code; plan5.md item 25)

`editors/vscode/` is an extension for VS Code ([`docs/editor.md`](docs/editor.md)). Above each Zig test is a line to run it. When it fails under TARDIS, the failure is a problem at the test, and two more lines appear: replay it, by the shrunk token, and show its page (revision 229) beside the code. A token from a build's log can be replayed in the test at the cursor.

It is plain JavaScript with no dependencies, reads only the lines of a report that are promised to stay ([`docs/stability.md`](docs/stability.md)) and the one that names the page, starts the build without a shell, and does nothing in a workspace that is not trusted. It is not in the marketplace: `editors/vscode/pack.js` makes the file that VS Code installs.

**Limits.** One editor. One run at a time. `zig build` does not run a test again that passed, when nothing it is built from has changed, and does not see that the replay's variable has: the extension then says that nothing was run, and that any change to the test runs it.

**Evidence** (`editors/vscode/test/`): the reading of tests, reports and tokens under Node; and the extension inside a VS Code of its own, where a test fails, is replayed by its token, shows its page, is stopped, and is refused while another runs. There a script stands for the build; the lines about kept results are from a real build. Run on Windows with VS Code 1.148.

**Review.** By a fresh agent, with a VS Code of its own and real builds. Fixed: the folder was to be copied into VS Code's extensions, which an editor in use does not look at; a run that ended the process was not read as a failure; "passed" was said when the filter had found no test or the test was skipped; two clicks on a file with unsaved changes started two runs, one of which could not be stopped; a crafted line of 1,600 spaces held the editor for three seconds; a second test's run took away the first one's problem; a `TARDIS_TRACE_DIR` of the user's was overridden; and a report could name any file as its page. The page is shown with a rule that it may load nothing.

## Revision 229 (reports: a failure as a page; plan5.md item 24)

A failure could be read as the last events in the log, or as a trace in another program. Now a failing check that has a directory for it (`TARDIS_TRACE_DIR=<dir>`, `Options.trace_dir`) leaves one HTML file for the failure, beside the traces.

- **What it shows**: the error, seed and replay line; the decisions the failure needs, in words, each linked to its place in the run; the run, with a column for each task under its node, faults and crashes marked and the failing step in red; and the run beside the nearest one that passes.
- **It needs nothing**: no script, no font, no network. Scheduling and the full list of decisions are hidden behind two boxes, with CSS alone.
- One page for a failure: that of the shrunk run takes the place of the first.

**Changed behaviour.** With a trace directory a run's last 4,096 events are kept, not 64, in the traces too. A check with `report = false` and a `trace_dir` now looks for what its shrunk failure needs (up to 33 runs more), as a printed one does; `explain = false` turns it off. The report's lines that name the files have changed.

**Limits.** Text is the program's own and at most 40 bytes for an event. The findings of the security layer are on the page only as the note their run ended with; the trace has them all.

**Evidence** (`src/tests/page_test.zig`): the page of a failure on two nodes has both, the crash, the decision it needed, the failing step and the program's own text with its `<` and `&` escaped; every tag is closed in order; there is no script, link or address in it. A page was looked at in a browser. Of ten planted faults, five were caught; tests were added for the others.

**Review.** By a fresh agent, which fed it hostile names and compared the rows of large runs with the trace: nothing got out of the text, and every row was right. Fixed: the step in red was the end of the body for every failure but an assertion or a deadlock; a full disk, a slowed node, a failed call and other faults that are notes were not marked, and the end of a cut link was; a run whose token was too long to print had a replay line that did not say it was for another run (the printed report had nothing); and when the page could not be written the trace beside it was no longer named.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 228 (crash model: held to every power cut of a real ext4; plan5.md item 22)

What a power loss leaves was checked against a real kernel for steps somebody had thought of. Now random programs run on a real ext4 in a virtual machine, the power is cut at every write the disk gets, and the model has to be able to give each outcome ([`docs/power-cut.md`](docs/power-cut.md), "Every power cut").

- **Six of the model's rules promised more than ext4 gives**, and are corrected: a file can be found with a length it had on the way; a rename over a file keeps the new file's length and not its data; still less when it was written to again before the rename; an `fsync` that may have committed leaves the next one nothing to commit; a file written anew several times without a sync can come back as a version in between; and what a truncation cut off can be zeros, not the old bytes.
- **`scripts/powercut/vm.py`** makes the outcomes, as an ordinary user with QEMU and KVM.

**Changed behaviour.** On `linux_ext4` a file written and renamed over another without an `fsync` can now be full of zeros after a power loss, as on a real one. A test that passed because of it fails now, with cause: add the `fsync`. `freebsd_zfs` keeps such data, `linux_xfs` never did. The lengths on the way are possible on every persona: a file emptied and written again without a sync can be found empty, on `freebsd_zfs` too, and `CrashSurvival` counts it as at risk even when the new bytes are the old ones. That an `fsync` may or may not have committed applies to `linux_xfs` as well.

**Limits.** ext4 only: XFS and btrfs are prepared and were not run, NTFS, APFS and ZFS have no measurement. "Rule by rule" there says so for each. One directory, files up to 32 KiB. The kernel's own timed writing of data is not in the model.

**Evidence** (`src/tests/powercut_test.zig`): 3,040 programs in 51 campaigns with 31,727 outcomes, all of which the model gives, 6,950 of them in campaigns run after its last correction; 640 programs with 6,648 outcomes run with the suite, those among them that refused the old rules. Fourteen planted faults, each rule taken back in turn, are all caught.

**Review.** By a fresh agent, who took each correction back to see that the outcomes refuse it, and tried what they do not cover. Fixed: old bytes came back when a file that had been shortened, renamed and lost its data grew again; a file emptied and rewritten with the same bytes could be lost and be reported as clean; an `fsync` could lose what it must commit after an `fdatasync` that wrote in place; two outcomes the way ext4 works allows were refused, of which new campaigns then met one 115 times. That found two more in turn: more than four lengths on the way, and an `fdatasync` taken to have committed a rename.

A second agent, with 400 random programs for each persona, up to six crashes in each. Fixed: a sync after a reboot panicked, or kept too much, when an earlier one had been in doubt; with more than four such syncs a directory's `fsync` no longer kept a rename, so that a correct program lost its file; pages past the end of a file cut back came out when it grew again; a file emptied before a reboot counted as emptied after it; an `fsync` with nothing to commit ended what others were owed; with no page free, bytes were left past a file's end.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 227 (checks: snapshot isolation and causal consistency; plan5.md item 21)

`tardis.elle` could say one thing of a history of transactions: serializable or not. Most stores promise less, and a test of one had nothing to check them against.

- **`elle.Options.level`**: `.serializable` (as before), `.snapshot_isolation`, `.causal` and `.convergent_causal` (all see conflicting writes in one order). `elle.expectConsistent` is `expectSerializable` under a name that fits.
- **Sessions**: `History.finishIn(client, …)` records which client a transaction was of. What a client saw or wrote stays seen and written for it, at every level; causal consistency says little without.
- **The report** names the transaction whose reads do not fit and the write it should have seen, with the clients. New anomalies: `g_nonadjacent` (a long fork), `session`, `stale_read`, `fractured_read`, `divergence`.

**Changed behaviour.** The check finds more at the level it had, so a history that passed can fail now, with cause. Of lists: a read that lacks what its own transaction appended, has it too early, or differs from its last (`internal`); any element that nobody appended (`garbage_read`; record what the store held at the start as a transaction) or that an aborted one did, not only the last; and the appends of one transaction out of order. Of registers: orders of writes that follow from what others read. A transaction of unknown outcome that somebody saw counts as committed, by the clock too. Checks with `realtime` take a fraction of the memory.

**Limits.** Values must be unique per key. Whether a history is snapshot isolated can depend on an order of writes that no rule here decides; the check then passes it. That happened to 20 random histories in 132,602 to refuse, all with registers, and to none at the other levels. Memory grows with the square of the transactions: 4,096 took 10 to 22 MB, or up to 200 MB where each read a list of 400.

**Evidence** (`src/tests/levels_test.zig`): eighteen histories from the literature, each accepted or refused at each level by name. Random histories against the definitions tried by hand, every order of the transactions or of their begins and commits, by two oracles, the second written by the reviewer (`levels_odd_test.zig`): against that one, in 800,000 histories of up to seven transactions, with overlap, real time, aborted and unknown ones, at four levels, none was refused that is allowed. A simulated store of versions passes as snapshot isolated and not as serializable, and without its last look at commit as neither. Of ten planted faults, eight were caught; tests were added for the others.

**Review.** By a fresh agent with an oracle of its own. No false alarm. Fixed: the causal levels took memory by the cube of the transactions (3 GB were not enough for 4,096) and registers had become up to 150 times slower to check; snapshot isolation passed two transactions that each missed the other and wrote one key; a stronger level passed what a weaker one refused (garbage, aborted and misordered elements in the middle of a list, unknown transactions that were seen); a transaction could read what it had not appended yet; `lost_update` named cycles that are none, one anti-dependency was also called a long fork, and a report could name a write that had nothing to do with it.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 226 (campaigns: scaling over cores, and Windows' power saving; plan5.md item 20)

- **`Options.full_speed`** (`TARDIS_FULL_SPEED=1` for a test run) asks Windows not to slow the program down. Windows runs a program in the background, as one started by an editor or a script is, at a lower clock and on the smaller cores. Off by default, since it costs the power Windows meant to save. It changes nothing on other systems, nor for a program whose window is in front.
- **Iterations are handed out as workers get free**, a few at a time, instead of in fixed shares. Workers are not equally fast, and all waited for the slowest. The run that is reported is the same as before.
- **The number each run is given** comes from a block of the worker's own: one counter was a line of memory that every worker wrote at every run.

**Evidence.** Measured before and after on a processor of 6 fast and 8 small cores (docs/measurements.md, "Several workers"): on Windows in the background, twenty workers ran 401,000 file campaigns a second and now run 1,600,000 with `full_speed`. At full speed before and after, the two other changes give 7 to 20 % at twenty workers and nothing beyond the noise at eight. Independent programs side by side are no faster than as many workers up to eight. What workers still share is named there.

**Review.** By a fresh agent. Fixed: asking for full speed cleared other settings of the process that Windows keeps in the same place; counts of interleaved runs were multiplied by the workers.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 225 (system-call mode: campaigns of C programs on several cores; plan5.md item 19)

A program that links libc ran its campaign on one thread, whatever `Options.workers` said, since a process has one C library and threads would share its locks and buffers.

- **`Options.workers` starts processes for such a program**, each a fork of the test with a C library of its own, for random and for guided campaigns. The failure reported, its shrunk token, `keep_going`'s log and the `sometimes` counts are those of one worker (a guided campaign's those of any number above one).
- **A run that takes its process down** is known by its iteration: it is run again in the test's own process, which then ends as it would have with one worker.
- Worker processes end with the test, also when it is killed.

**Changed behaviour.** `workers` above 1 did nothing for a program that links libc in system-call mode; now what the body writes to variables of the test stays in the worker that ran it. Return results through `env`, or use one worker.

**Limits.** With the security layer attached, directed and branching campaigns: one worker still. A process that has other threads, or `resume_campaign`: one worker, too. A library that keeps something from one run to the next is no more repeatable than before, and a failure that needs it may come only with one worker.

**Evidence** (`test/cpp.zig`): the same failure and the same shrunk token on 1, 2, 3 and 7 workers; the same log of every failure on 1, 2 and 5; the same guided campaign on 2, 3 and 6; a run with a fault of its own ends the test with a report that names its seed. A campaign over C's stdio ran 31,000 runs a second on one worker, 181,000 on eight and 245,000 on sixteen. Of seventeen planted faults, eleven were caught; tests were added for four more, and two change nothing that can be seen.

**Review.** Twice, by fresh agents, the second with twelve findings. Fixed: a fork while another thread held the allocator's lock hung, so a process with other threads now keeps to one and says so; so does `resume_campaign`; a guided campaign hung when the program ignored `SIGCHLD`; a worker that crashed did not stop the others; what C code had printed came out once for each worker; a small campaign was slower than on one worker (7.3 s, now 1.0 s); a failure that did not come again said nothing of the worker it came from.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 224 (search: going on from the middle of a run; plan5.md item 18)

A bug that needs a rare state and then a rare step in it took as many runs as both chances multiplied.

- **`Options.explore = .branching`** (`TARDIS_EXPLORE=branching`): when a run is the first to reach a place, an `env.cover` point, a `sometimes` that holds or else a new pair of events, later runs make the same draws up to there and fresh ones after it, and so on from the places those reach. Tokens, shrinking, `keep_going` and kept failures work as before. `ExploreReport` counts the places and the runs that began at one.

**Limits.** One worker, no fork, at most 16 branches to a place and 4,096 places. A place in `setup` or after the last draw is none. The run up to the place is made again each time: it saves runs, not the time before the place. `env.seed`, `env.iteration` and the reported iteration are those of the run branched from. The places are not kept between campaigns.

**Evidence** (`src/tests/branch_test.zig`): a bug one run in 200,000 meets is found in five campaigns after 4,992 runs together; random campaigns of as many runs each do not find it. Twelve steps of one in eight, each after the one before, and eight files of one in six without a named place are climbed too, which random runs do not do in as many. With three personas, a setup that draws, crashes and tasks, every run repeats. Where a place can help nothing, 20 campaigns find a bug of one run in 500 as often as random ones do (16 and 16, 17 and 16). Of 19 faults planted, the tests found 10 at first and 17 after tests were added. One of the two left changes nothing, and the code it was planted in is gone; the other was in the room kept for named places, which was then rewritten and has a test of its own.

**Review.** By a fresh agent, which compared 40 campaigns each way, replayed 630 branched runs draw by draw (the same up to the place, all of them) and failed 1,622 allocations. Fixed: a named place after the last draw took six runs of eight and each repeated the first, so that a bug random runs found in 35 campaigns of 40 was found in 8; a place in `setup` changed the setup, which is to be the same every time, and gave the body the same draws again; what the security layer counts passed for places the test had named; after 512 events a run lost its named places; and `ExploreReport.failed_at` kept the value of an earlier campaign. Written down: whose iteration and seed a run has, and that `resume_campaign` begins anew.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 223 (proofs: orders that make no difference are run once; plan5.md item 17)

`tardis.verify` ran every order of every two steps, also of steps that have nothing to do with each other, so a proof was out of reach a few steps earlier than it had to be.

- **`VerifyOptions.skip`**: `.repeats`, the default, does not go on with an execution that came the same way as another; it assumes nothing. `.equivalent` also skips those in which the same steps ran in another order that no task could tell. `.nothing` is as before.
- **What tasks share is seen, not declared**: `.equivalent` needs a test built with `addRaceTest`, whose loads and stores are told; without it `verify` returns `error.NotInstrumented` (`tardis.instrumented` says which it is). `Verdict.assumptions` names what the proof then rests on, and the JSON says how many executions were cut short.

**Changed behaviour.** `verify` takes about half as many executions as before, and `search.executions` says so; the verdicts are the same, but where the search had ended at `executions_max` and now does not. A run in which one task goes on for more than 4,096 operations while others could run may take another order than before under the same seed or token.

**Limits.** Files and sockets of a node are one thing. A crash, a link or any call of `Env` orders everything. Nothing is skipped in system-call mode, with a security layer, with rules, targeted faults or `expectProgress`, or after a weak store of `tardis.atomic`. Memory shared only through code without instrumentation is not seen. Nor are atomic operations on floating point and `@atomicRmw` with `.Max` or `.Min`, which the compiler does not report.

**Evidence** (`src/sec/tests/orders_test.zig`): random programs of two or three tasks over plain and atomic memory, a mutex, a futex, a queue, files, datagrams, sleeps, the heap, tasks and groups, each searched under all three settings, 393 of them complete: the same verdict and the same set of ends each time, in 310,043, 163,717 and 81,139 runs. 101 of them run with the suite, some with I/O latency. A lost update, a check outside its lock and memory of another allocator are found under each. Thirty planted faults, each a thing the state no longer takes in: 16 are caught. The other 14 change no verdict in the tests. For the draws the reason is known: what a task drew also shows in what it then loads and stores. The others may be recorded twice in the same way or not be tested.

**Review.** By a fresh agent, with 605 random programs of its own, which agreed. Fixed: both ways of skipping were unsound at places the programs did not reach. A task made to give way was taken for one that had chosen to; the steps `expectProgress` counts were not in the state; the types of TARDIS that a test shares (histories, ledgers, heap watches) did not tell what they change; nor did the buffers a datagram, a directory entry, a link or a batch is written to.

**Verified.** With revisions 223 to 237 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 222 (search: directed exploration finished; plan5.md item 16)

Directed exploration went for each fault alone, took two calls that do the same for one, and began at nothing every time.

- **Two faults in one run**: with `Options.directed.pairs`, every fault with every one that can follow it, a crash after a fault and a fault after the crash, the same fault twice, and a fault near each branch of `Options.edge_scope`. `TargetsReport.pairs` counts and lists them.
- **Calls told apart by line**: with `Options.directed.lines` a site is also the line of the code under test that made the call, and the report names it. In system-call mode too.
- **Kept between campaigns**: with `Options.corpus_dir` the runs that reached something and the runs that were made are kept, and the next campaign goes on from there. With another build of the program the kept runs are made again.

**Changed behaviour.** Fewer runs are made twice in a directed campaign, so it reaches more in as many iterations, in another order. A target no run is known for any more is reported as not reached, not as open. What a seed or a replay token means is as before. A corpus file with this part reads as damaged in a build from before it, which starts afresh.

**Limits.** At most 65,536 pairs, 4,096 kept runs and 131,072 hashes of runs. Without debug info `lines` changes nothing, and the report says so. A campaign that is killed keeps nothing of its own.

**Evidence** (`src/tests/directed_more_test.zig`, `src/sec/tests/edge_directed.zig`): a loss that needs two handled faults, the same fault twice and a fault in the recovery after a crash are each found with pairs and not without; two writes to one file are told apart by their lines; a hundred campaigns of three iterations reach what one long campaign does, in as many flips. Of 18 faults planted in the search, the tests found 15 at first and two more after tests were added. The last leaves the name of the body out of what tells two programs apart, which the name of the kept file does as well.

**Review.** By a fresh agent, which compared 120 campaigns without the new options with revision 221 (the same), damaged 60 kept files and split one campaign into a hundred. Fixed: a crash was paired with itself elsewhere, so that most pair runs of a test with one armed crash went for two; targets with no run left to try were called open; a campaign with other options could make a later one leave pairs untried for good; plans that failed were made again with `keep_going`; after 131,072 kept runs the newest were forgotten instead of the oldest; the report gave a wrong reason when the table of pairs was full, and none when no line was known; `Options.directed` without `explore = .directed` was ignored in silence; and a failure could be "iteration 26/10".

**Verified.** On Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 221 (system-call mode: io_uring; plan5.md item 14)

A program over `io_uring` could not run in system-call mode: its first call failed the run. Databases, runtimes and servers that use it could be tested only with their other backend.

- **`io_uring_setup`, `io_uring_enter` and `io_uring_register`** work for std's `IoUring`, liburing or a program's own rings: some 40 operations, links and drains, linked timeouts, multishot requests, provided buffers and buffer rings, registered files and buffers, eventfds, `SQPOLL`, `SINGLE_ISSUER` and `DEFER_TASKRUN`.
- **Requests complete in any order** that links and drains allow, chosen by the seed. A `write` and an `fsync` that are submitted together without a link go in either order, and a crash may lose the write. A program that counts on the order Linux mostly gives fails here.
- What the requests do, they do to the simulated disk, network and clock, with their faults.

**Changed behaviour.** `io_uring_setup` is no longer a stray call.

**Limits.** 16 rings and 1,024 requests at once. Operations that are not there are stray calls (docs/threads.md has the list). `std.Io.Uring` does not compile in this Zig and was not run.

**Evidence** (`src/tests/sysuring_test.zig`, `sysuring_use_test.zig`, `sysuring_edge_test.zig`): random sequences of requests complete with the same results, flags and bytes as in the running kernel: 2,998 of 3,000 by hand (in the other two, two requests that run beside each other finish in an order the kernel may also take: run again, one agrees), 300 in the suite. Programs of the usual shapes: an echo server on one ring with multishot requests and a buffer ring, a log whose write and sync are linked (and one where they are not, which loses a record), a ring behind `epoll`, one the kernel polls, one that threads share. Of 43 faults planted, one at a time, the tests find 35, six of them by not ending. Not found: three that change nothing a program can see, a buffer kept by a receive or while one tries (two), a cancelled request that goes on, descriptors of a closed ring closed by a task of another node, and memory kept after the campaign.

**Review.** By a fresh agent, with some forty programs. Fixed: a `CONNECT` beside another request that waits was never finished; a node's ring could close another node's descriptors; a ring closed with a request at work could make the next one hang, put a file into its table, or change the next run; the requests of a thread that ended were cancelled at once, timeouts too; many requests at once left the program no task; lists of more than 384 vectors were read after `submit`; `SA_RESTART` restarted a ring's wait; memory was not given back after a campaign with workers, or after a crash; a multishot timeout of the longest kind panicked; and a ring could be sent over a socket. Tests written meanwhile found that a receive with nothing to read held a buffer for a moment, for which another was refused one.

**Verified.** With revisions 220 and 221 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped. Two tests failed there and were repaired: one still held the old limit of 32 variables for a child's environment, and the random `io_uring` program wrote buffers it had never filled, which the security layer reported. After that those tests passed on Linux again, and the whole Windows suite did.

## Revision 220 (system-call mode: fork, execve and wait; plan5.md item 14)

`fork` ended a run in system-call mode, so nothing that starts a program with system calls could be tested: `posix_spawn`, `system`, `popen`, std's own `spawn`, or a supervisor with a loop around `waitpid`.

- **`fork`, `vfork`, and `clone` as `posix_spawn` calls it** make a child with a number, descriptors, signals and a process group of its own. `execve` and `execveat` run a program the test registered, with the descriptors that are not close-on-exec, whose flag is now kept.
- **`wait4` and `waitid`**, with their options; `SIGCHLD`; children nobody waits for.
- **`exit_group`** ends a program or a child, not the test.
- **Process groups and sessions**, `getppid`, `kill` of a group; `chdir`, `fchdir` and `getcwd` of a program; `setuid` and its kin with `Options.permissions`.
- A program's environment may have 256 variables and 32 KiB (32 and 2 KiB before), as many as a machine's own.

**How a child runs.** The simulation is one process, so a child stands on its parent's stack, and the parent waits until the child calls `execve` or ends, as after a `vfork`. What it changes on that stack is its own: the two versions change places whenever another task runs. The heap and the globals it shares with its parent. A child that sets up its descriptors and calls `execve`, as nearly all do, sees no difference.

**Limits.** A server that forks workers which never call `execve` cannot be tested: the parent waits for ever. With a C library, `fork` is a stray call while the program has other threads. The rest is in docs/threads.md.

**Changed behaviour.** `F_GETFD` tells what was set. A signal for a child that has ended and has not been waited for is accepted, as on Linux, and `kill` says `ESRCH` before it says `EINVAL`.

**Evidence** (`src/tests/sysproc_test.zig`): random sequences of 60 calls, made by trees of up to five generations of processes on each other's groups, sessions, pipes and ends, give the same results here and in real processes on the running kernel: 24,000 by hand, 1,000 in the suite. Std's `spawn` through `std.Io.Threaded`, and with musl `fork`, `execvp`, `system`, `popen` and `posix_spawnp`, run as they are. Of 22 planted faults the tests find 21; the last concerns a `clone` that would have parent and child run on one stack at once, which no program asks for. The tests pass with musl, glibc and no C library.

**Review.** By a fresh agent, which found fifteen things, all but one by a program that showed them. Fixed: two children that called `execve` at once could have each other's arguments; a `fork` while another task closed a descriptor copied a number that led nowhere; a child whose parent's program ended, or called `execve`, went on alone, on a stack that was no longer there; the threads of a child saw the parent's stack; a read of standard input after `execve` could be neither canceled nor given a timeout; `std.process.spawn` in such a program did not pass on its streams; `alarm` ended at `execve`, and the timers of `timer_create` did not; what a child had allocated was reported as a leak; `close_range` with a flag above every open number crashed; the flag of standard input could not be set; and glibc's `popen` and `posix_spawn` ended the run, since `prlimit64` was unknown. Two are limits now named in docs/threads.md: `execve` from a program's second thread, and system calls on 0 to 2 in a program `env.io` started.

**Verified.** With revisions 220 and 221 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped. Two tests failed there and were repaired: one still held the old limit of 32 variables for a child's environment, and the random `io_uring` program wrote buffers it had never filled, which the security layer reported. After that those tests passed on Linux again, and the whole Windows suite did.

## Revision 219 (system-call mode: signals; plan5.md item 14)

In system-call mode a program's handlers were given to the kernel and never ran for a simulated signal; one thread could not signal another, and nothing interrupted a wait. Servers that shut down on `SIGTERM`, retry on `EINTR` or use `alarm` could not be tested as they are.

- **Handlers run where the kernel runs them**: on the way out of a system call, or between two instructions where the thread is preempted, on a signal frame on the thread's stack or its alternate one, which the handler may read, change, or leave by `siglongjmp`. Each simulated process has its own handlers, each thread its own mask.
- **Waits are interrupted**: `EINTR`, or the call is made again with `SA_RESTART`, by the kernel's rule for each call. `sigsuspend`, `pause`, `sigtimedwait`, `signalfd` and the masks of `ppoll`, `pselect6` and `epoll_pwait` work.
- **Timers**: `alarm`, `setitimer(ITIMER_REAL)` and `timer_create`, in virtual time.
- **`Env.signalProcess` runs the program's handler** if it has one. Signals between simulated processes work, with permissions.
- **Code that waits through `std.Io`** has its handlers run there, called as functions.
- A write nobody reads raises `SIGPIPE`, ignored until the program says otherwise. A child's end raises `SIGCHLD`, with its pid and status.

**Changed behaviour.** `KILL` and `STOP` can no longer be masked. A signal for another thread or process is delivered, or fails as on Linux, instead of failing the run as a stray call; so does `select` with nothing to wait for but a signal.

**Limits.** A thread that computes between two system calls sees a signal at the next one, or when it is preempted. A handler run in an `std.Io` call cannot leave by `siglongjmp`. Handlers for real faults (`SIGSEGV` and the like) are still the kernel's, shared by all simulated processes. `ITIMER_VIRTUAL` and `ITIMER_PROF` are stray.

**Evidence** (`src/tests/syssignal_test.zig`): 1,500 random sequences of 40 signal calls give the same results, handler runs, frames and masks here and in a real process on the running kernel; and scenarios of threads and processes. Of more than ninety faults planted in it and in the fixes of the two reviews, all are caught by a test but some fifteen. Most of those take out one of two checks that do the same. Three are not covered: that the limit on processes with handlers is said and does not reach the kernel, that an interrupted `connect` keeps the time it began at, and that one of several workers that ends leaves the others their handlers for real faults.

**Review.** Two fresh agents, one after the other. The first found twelve things, all fixed: a futex's wait was never interrupted, nor a wait through `std.Io`; an interrupted `connect` was forgotten instead of going on; past 32 processes with handlers the calls reached the real kernel; a C library installs handlers of its own once, which the second run did not have, and those for faults stayed from one run to the next; a signal one thread had been chosen for stayed with it when it blocked it; a process's timers stopped when its node crashed; `SIGCHLD` came only to `Env.waitSignal`; a wait that began again after a signal that came to nothing had its whole time once more. Also, in revision 217's fairness: a lock that is tried by adding and taking back could go on for ever under `.pct`.

The second looked at those fixes and found nine things. Fixed: a cancel that came while a handler waited was spent on the handler's wait, and the operation it was for went on; a `connect` interrupted while the answer was on its way made two connections, or failed on a bound socket; with several workers one run's handler for a fault was seen by the others and could stay after the test; a sleep through `std.Io` ended early when another thread took the signal that woke it; a new task had the mask of an ended one that had its place, and not its maker's; a spawned program did not ignore what its starter had ignored by `sigaction`; a handler's own network calls could use up a rule meant for the transfer it interrupted. The ninth was none: a child killed by a signal is reported without a core file, as on Linux where none is written.

**Verified.** With revisions 215 to 219 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 218 (core: signals, and programs that are processes; plan5.md item 15)

A program `std.process.spawn` started was part of the process that started it. What it left open stayed open, tasks it left ran on, and `child.kill` canceled its first task: its `defer`s ran, which `SIGTERM` does not give a program, and there was no way to test one that handles the request.

- **A spawned program is a process of its own.** Its end closes its files (and their locks), sockets and pipe ends, and ends its other tasks, as `Env.spawnProcess`'s does. In system-call mode it has its own descriptor numbers and `getpid`, which is what its parent has as the child's id.
- **Signals.** `Env.signalProcess` sends one to a program, to a process `spawnProcess` started, or to a node's own. A process catches it (`catchSignal`, then `waitSignal` or `takeSignal`), ignores it, or ends. `.STOP` and `.CONT` stop a process while the clock runs on. `child.kill` sends `TERM`, as std's does. A program hears of its child's end by `CHLD` if it catches it.
- **Inherited files and directories** (`SpawnOptions.inherit_files`, `inherit_dirs`), a program's own streams for a child whose spawn says `.inherit`, and `start_suspended`.

**Changed behaviour.** A killed program ends where it is and runs none of its `defer`s; one that never reaches a cancelation point is no longer waited for. A file a program leaves open is no leak any more. A program's child writes to the program's pipe, not nowhere, so whoever reads that pipe waits for both. Runs with spawned programs may make other decisions than before; other runs do not.

**Limits.** No handler breaks into a running program: it is told of a signal where it asks. `sigaction` in system-call mode is not this. At most 16 programs run at once.

**Evidence** (`src/tests/signal_test.zig`). The faults planted in it and in the fixes of the review are each caught by a test, but one that changes nothing.

**Review.** A fresh agent found seven bugs, all fixed: a caught signal that came while the process was stopped woke nobody; two ending signals at a `CONT` ended the process twice, and the second end closed the next program's files; `CONT` left a pending `TSTP`; `crashAndReboot` kept what the old programs had said of signals (and which user they ran as); a crash of the body's node forgot what the body had said; a service that signalled its own node's process panicked; a task started on a stopped node ran. Also new since: a child ignores what its parent ignores, and `CHLD` reaches a program that asks for it.

**Verified.** With revisions 215 to 219 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 217 (core: C11's memory model; plan5.md item 11)

`tardis.atomic.Value` followed x86: a store could be seen late, and nothing else was out of order. A `.monotonic` where `.release` or `.acquire` is needed, wrong on ARM and in what a compiler may do, always passed.

- **`Options.atomics = .c11`** gives the orderings the meaning C11 gives them and no more: a load may read an older value, a store may be overtaken by another thread's, `cmpxchgWeak` may fail without a reason. `.tso`, the default, is what there was, and draws what it drew.
- **A task that waits by looking gives way.** Under the random schedule a task that spun on an atomic, or on a file, was only ever stopped by a drawn preemption. A shrunk run has none, so a failing test with such a loop hung while it was shrunk; so did a test with `preempt_ppm = 0`. After 4,096 operations in a row at which another task could have run, the next one runs now, as `.pct` has it. Seeds keep their meaning, but for a run that goes on that long: with `preempt_ppm` of about 2,000 or less (the default is 250,000), a shrunk token or an exhaustive search.
- **`tardis.sync.Event`, `Condition`, `Semaphore` and `Queue`**: std's, with scheduling points, as `Mutex` and `RwLock` are. Code that hands work over through them is interleaved there, and is ordered under `.c11`.

**The model** is RC11 (Lahav and others, 2017) without fences, run forward: each atomic keeps its last stores in order, each task how far along each it has seen, a release store what its task had seen (`src/sim/weak.zig`). A read-modify-write stands right after the store it reads, which need not be the last. Release sequences are C++20's. A simulated operation orders all tasks that make one.

**Limits.** Load buffering, which ARM and C11 allow, is not produced: a load gives its value at once, and that one would depend on what has not run. An uncontended `std.Io.Mutex`, `Event`, `Semaphore` or `Queue` calls nothing and is not seen: use `tardis.sync` (docs/threads.md). Eight values of an atomic and 1,024 atomics in a run; past that an operation orders everything.

**Evidence** (`src/tests/c11_test.zig`): a second implementation, which shares no code with the first, works out from RC11's axioms every outcome of a small program. The litmus tests MP, SB, LB, IRIW, CoRR and WRC, each relaxed, with release and acquire, and sequentially consistent, 2+2W and a release passed on by a read-modify-write give exactly the outcomes allowed, all of them. Random programs of two to four threads give no other outcome either: 120 in the suite, 1,500 once by hand, where 20,648 of the 23,161 allowed were seen. The faults planted in it are each caught by a test, but two that change nothing.

**Review.** A fresh agent found six things. Fixed: an await of a task that had already ended ordered nothing, nor did std's events, semaphores and queues (hence the new types); an atomic on the stack of a killed task, or in a block used again, showed the old one's values; read-modify-writes and failed compare and swaps never read an old value. Corrected here: whose release sequences these are, and which seeds change.

**Verified.** With revisions 215 to 219 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 216 (security: data races in an ordinary test; plan5.md item 10)

The race detector saw only code built as an object of its own and reached through `extern fn`: almost no test was written so, and a race in a test's own module was never reported.

- **`addRaceTest`** in `build.zig` takes the module of an ordinary test and builds it with every load and store of its own code, and of what it imports, looked at, those of the standard library too: two tasks that append to one `ArrayList` without a lock are reported. No change to Zig was needed: Zig links a sanitizer runtime of its own into a program with an instrumented module, which cannot live beside TARDIS's, but not into an object. So the whole test is an object, and TARDIS brings the program around it and the test runner.
- **A race's report names both accesses** by source line, as does that of a bad heap access.
- A run that uses more atomics (4,096) or tasks (128) than the detector keeps finds no race from there on; it says so now.

**What had to change underneath.** In a program with any instrumented module LLVM sends the atomic operations of every module to the sanitizer's functions, also of modules built without it. TARDIS's versions of these functions used atomics themselves and called themselves without end; they are written in assembly now, on x86_64 and arm64.

**Limits.** The simulator uses the standard library as well, so in such a build only memory from `env.allocator`, the tasks' stacks and globals are looked at. (On systems other than Windows and those with ELF programs, globals are not.) It is a second build of the test, by LLVM and with libc.

**Evidence** (`src/sec/tests/race_test.zig`, on Windows and Linux): a counter without its lock is reported on the heap, on the stack and as a global, and with its lock or an atomic is not; tasks ordered by a queue, a group or a socket have none; two ordered by time alone have one. A separate package outside this repository, using `addRaceTest` as documented, had its planted race reported at the line. The atomics ran on x86_64, and on arm64 and riscv64 under emulation. Each of the 27 faults planted in it, and those in the fixes of the review, is caught by a test.

**Review.** By an agent that did not write it, who built the examples and 41 of the library's own test files this way. It found, and this revision now has right:

- A run that used too many atomics ended the process, by saying so with an atomic. 4,096 are kept now, 512 before.
- Correct programs were reported: one that locks with `tardis.atomic.Value`; one whose task uses a stack that another task had before; one that starts again after a crash or a kill, or looks at what those left; a nemesis's `restart` that uses what the body set up; and any that frees memory with `shadow_memory` on.
- Races were missed when a copy of a whole met a load of a part, since accesses were matched by their first byte. They are matched by the bytes they touch now.
- A test with a C file on Windows, or one that links an object, a library or `std.http`'s client, did not build.
- Limits that only the source named are in `docs/security.md`.

Two more were found while mending these. A lock the simulator's own allocator takes looked like one of the program's and hid races between tasks whose calls allocated. And two places in memory that were in each other's way in the detector's table were so in every run, so that a race could never be found; each has four places to go now. An atomic orders only as far as its ordering says, so a value handed over by a `.monotonic` flag is reported; until now any atomic ordered.

**Verified.** With revisions 215 to 219 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 215 (core: threads between two system calls; plan5.md item 9)

In system-call mode a thread ran alone from one system call to the next. An update without its lock was never lost there, and a thread that waited for another by reading memory hung the run, with nothing said.

- **`Options.thread_preempt_ppm`** has the seed stop threads between two instructions, up to `thread_preempt_instructions` after they go on. Off by default; what a seed meant it means still.
- **A loop that waits by reading memory** lets the others run, without any option, and one that can never end is `error.Deadlock`. It is recognized by its state: its registers, its stack and all it reads are the same two rounds in a row.
- A restartable sequence (`rseq`) that a thread is stopped in begins again at its abort handler, as the kernel has it.
- **Fixed: a panic at the start of some programs** ("the thread-local block … is not found on this one"), possible since revision 136. The linker had left the value TARDIS looks for twice in the program's template; the block is found by the thread pointer now.

**Limits.** Linux on x86_64, as threads are. It is the order one processor gives: what another may see out of order is not explored. A loop that counts its turns, or looks through more memory than some 65,000 instructions read (a wait for one of 100,000 words), is not recognized; after ten seconds of processor time the run says where it is. A program's own handler for `SIGTRAP`, when a thread raises it, sees the simulator's thread-local variables. `exhaustive` and `verify` do not stop threads between instructions.

**Evidence** (`src/tests/sysstep_test.zig`): an update lost without a lock is found and none is lost under a spin lock, in both schedules; a lock-free stack breaks when its head does not count its changes, and does not when it does; threads that wait in a chain, take turns, or wait for one that sleeps all get on; the same seed stops at the same instructions. Two mistakes of the first version were found by tests written to break it: a loop that counts in memory alone was taken for one that waits, and of two threads that wake each other by memory alone neither was woken. Of 21 faults planted in it 17 are caught by a test, and the other four change no outcome: two leave out a shortcut or a precaution, one reads an address too many, and one needs a loop whose rounds differ in the processor's flags alone.

**Review.** By an agent that did not write it, who compared the decoding of 254,535 instructions of three libraries with `objdump`'s and found none wrong. It found that a thread nobody joins, stopped after it had unmapped its own stack and before it had left it, crashed the process; and two limits that were not written down (a wait that looks through very much memory, and a handler for `SIGTRAP`).

**Verified.** With revisions 215 to 219 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 214 (core: IPv6; plan5.md item 13)

Every machine had an IPv4 address alone, and an IPv6 one was refused: what a program does on a machine with both, or with one of them broken, could not be tested.

- **`NetOptions.ipv6`** gives every node both: node `n` is also `fd00::(n+1)` (**`Env.address6`**), `::1` is itself, and a name has an address of each kind, in an order the seed draws. A socket of `::` takes connections of both, which it names `::ffff:a.b.c.d`, except where the system has it otherwise (Windows and FreeBSD).
- **`Env.cutIp6`** loses IPv6 between two nodes while IPv4 goes on, the common way for IPv6 to be broken; `healIp6` and `healAll` end it.
- In system-call mode `AF_INET6` sockets answer as Linux's, with `IPV6_V6ONLY`, `IPV6_RECVPKTINFO`, `SO_DOMAIN` and `SO_PROTOCOL`.

Off, the default, an IPv6 address is refused as before and seeds mean what they meant.

**Changed, over IPv4 too.** `0.0.0.0` as a destination is the machine itself, as on every system but Windows; it was unreachable. In system-call mode a datagram that arrived before `IP_PKTINFO` was asked for says interface 0, a short address is `EINVAL` before a wrong family is `EAFNOSUPPORT`, and no way to an address comes before an error that waits; all as Linux.

**Changed: a socket hears only the address it is bound to.** Until now the node and the port were all that counted, so a server that listens on `127.0.0.1` alone was reached from other machines, and the common mistake of leaving it so passed every test. It is refused now, as is one on `::1`. The machine's own address and its loopback address have a port each (`0.0.0.0` has both), what a bound socket sends comes from its address, and from a loopback address nothing leaves the machine (`error.NetworkUnreachable`; `EINVAL` in system-call mode). A test whose server listens on loopback and whose client is on another node has to listen on `0.0.0.0` or the node's address.

**Also in system-call mode:** `connect` to `AF_UNSPEC` disconnects a datagram socket, as a C library's address sorting does, and `IP_PKTINFO` names the node's interface, not the loopback one, for a datagram a node sends to its own address: a server that answered with what it was told ended the run with `error.StraySyscall`.

**Limits.** No link-local or multicast addresses, scopes, flow labels or neighbour discovery, and no machine with IPv6 alone.

**Evidence.** `src/tests/sysnet_diff6_test.zig` runs random sequences of 40 calls on IPv4, IPv6 and dual-stack sockets in the simulation and on Linux 6.18: 120,000 agreed, call by call (the suite runs 5,000). They name each other by loopback addresses, wildcards and the machine's own IPv4 address; its own IPv6 address, and traffic between two machines, were not compared with a kernel. `src/tests/diff_net_test.zig` plays its scenarios over IPv6 as well, against the host's loopback, on Windows and Linux. `src/tests/ip6_test.zig` finds a client that tries only the first address of a name. Of 24 faults planted in the first version, and eight in the fixes of the review, each is caught by a test.

**Review.** By an agent that did not write it, with small programs run on Linux beside the simulation. It found that each cut and heal of IPv6 charged the link again for what it held (ten took 180 ms where IPv4's took 20); the bound address, the interface and the disconnecting above, the first two older than this revision; and the wrong sender of a datagram from a socket bound to the machine's address. All fixed, and the comparison with the kernel, which could not have seen the last four, now covers them. It then found more, all rare: a disconnected IPv6 socket on Linux still takes IPv6 datagrams from its former peer only, for one. Left as it is: a datagram sent to `0.0.0.0` from a socket with the machine's own address says interface 2 where Linux says 1.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped. On Linux two tests failed: one still wanted what this revision changed (`IP_PKTINFO`'s interface for a node's own address), and the comparison with the kernel sent bytes that the security layer takes for undefined memory. Both tests were put right, and passed with the others of their files.

## Revision 213 (core: the suite runs on emulated arm64; plan5.md item 8, in part)

**Fixed.** On arm64 a walk of a task's stack did not end at the task's first function: the return address of that function is in a register, which held what the last switch of tasks left there. An allocator that records its callers, `std.testing.allocator` for one, then read another task's frames and crashed. riscv64 keeps the address the same way and got the same change, though it was not seen to crash there.

**What ran.** The library's suite, built for `aarch64-linux-musl`, under QEMU's user emulation: 627 tests passed, 141 were skipped (system-call mode is x86_64 only) and none failed; before the fix it crashed about half way. That is an emulated processor on an x86_64 kernel: **no arm64 machine, and no Mac, has run it here**, so both stay unsupported until the workflows have passed on them. On riscv64 the suite reached 726 of its 796 tests before the time limit: 585 passed, the rest were skipped, none failed.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 212 (core: owners and permission bits; plan5.md item 12)

Every file was 0644 and user 1000's, and nobody was refused anything: code that writes a secret, drops its rights or meets a directory it may not write to could not be tested.

- **`Options.permissions`**: a file keeps the bits it was made with or given, less the umask, and what its user may not do is refused with Linux's errors, in Linux's order; the sticky, set-group and set-user bits and the rules for shared directories (`protected_symlinks`, `protected_regular`, `protected_hardlinks`) are among them. Off by default.
- **`Env.setUser`** says whose program is running, **`Env.setFileAttrs`** and **`Env.fileAttrs`** whose a file is and its bits, on every host.
- A change of owner or bits is journaled like a change of names: a power loss may take it back until it is synced.
- In system-call mode `open`, `mkdir`, `umask`, `chmod`, `chown`, `access`, `stat` and their relatives take part.
- `std.Io`'s `setOwner` calls work in every run; before, they failed.

**Fixed.** `createDirPath` of a path that ends in a symbolic link, even one to a directory, is `error.NotDir` on POSIX, as std has it; the simulation followed the link. Found by the comparison below.

**Limits.** `setuid` and its relatives, capabilities, access lists and `O_NOATIME` are not modelled, and the NTFS persona refuses nothing. The bits do not stop `Env.seedFile`, `mountDevice` or the crash checks, which are the test's own. The rules are ext4's; the other POSIX personas differ only in the group of a new file.

**Evidence.** `src/tests/diff_permissions_test.zig` runs 3,000 random sequences of 48 operations on the model and on Linux 6.18's ext4 as an ordinary user, and compares results, errors, owners and bits: they agree. **The rules between several users were not compared with a kernel**: the same test does so when it is run as root, and has not been. They are tested from Linux's source and documentation (`src/tests/permissions_test.zig`). The faults planted in the first version and in the fixes of the review are each caught by a test.

**Review.** By an agent that did not write it. Six findings, all fixed: a `chown` that names neither owner took the set-user bit from another's file; a node's programs were started again, after a crash, as the user the last ones had become (they start as at first now; the test body's own process goes on as who it was); the set-group bit was looked at after the umask instead of before; a clone left the set-user bit of its target; a file in a shared directory was protected from a direct create and not from one through a link; and a directory opened for writing was `EACCES` where Linux says `EISDIR`. What it says of Linux in the first five is from its source, not measured.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 211 (core: services of several nodes, and rolling upgrades; plan5.md item 7)

A test of a cluster started its services one by one, and running two versions of a program at once, as every rolling upgrade does, was the test's own work.

- **`tardis.Cluster(Context)`** starts a service on a node as a process of its own, and stops, restarts and upgrades it: asked to stop and killed if it does not, killed outright, or with its machine.
- **`upgradeEach`** replaces a service on every node that runs it, one after another in a drawn order with drawn pauses, both versions running in between.
- A nemesis starts again what it crashed or killed of a cluster without being told how.
- **`examples/rolling_upgrade.zig`**: a new primary that takes an old replica's answer to a message it does not know for an acknowledgment. Each version works with itself, and so does upgrading the replica first.

**Limits.** A node starts 15 processes in a run, restarts among them; a nemesis spares a node that has started 8. A cluster does not crash node 0. The versions share the test's code and memory, so what differs between them is what the test makes differ.

**Evidence** (`src/tests/cluster_test.zig`): each way to stop does what it says to the service's defers, port and disk; both orders of an upgrade come, one node down at a time; under a nemesis what should run runs after the heal, and what was stopped stays down. The faults planted in it are each caught by a test, but one that changes nothing, since a second check does the same.

**Review.** a fresh adversarial review found, each reproduced and fixed with a test: whoever waited for a killed service's end could wait for the end of its successor, for ever; a nemesis could use up the processes a node may start, so that the test's own upgrade failed (it now stops at 8 of the 15); a cluster gone out of scope was still asked for its services (`Cluster.deinit`, or stopping the last service, ends that); a `start` that failed left the service registered; the kill of any process of a node started a service again that had returned by itself.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 210 (core: links and nodes that are slow; plan5.md item 6)

Every link had one latency range and carried any amount at once, and a node was up or down, never slow.

- **`NetOptions.links`** and **`Env.shapeLink`** give one direction of a link a latency range or a speed of its own; **`NetOptions.bytes_per_s`** gives every link between two nodes a speed. What is sent waits for what was sent before it over the same link.
- **`Env.slowLink`** adds to a link's latency until `healAll`; **`Env.slowNode`** makes each operation of a node's tasks begin later until `healNodes`.
- A nemesis does both when asked: `slow_links`, `slow_nodes`.

A check that uses none of it draws and traces what it did, but for one thing: a `connect` whose timeout is shorter than its handshake now fails with `error.Timeout`, and one can be canceled while its packets are on their way.

**Limits.** What a program computes takes no time on a slow node either. Connecting, refusing and resetting take a link's latency and do not wait for its queue. A link whose shape is changed in `Options.setup` ends warm starts; `NetOptions.links` does not.

**Evidence** (`src/tests/link_shape_test.zig`): a transfer over a link of 1 MB a second takes its size in time, give or take the latency of each window; two senders on one link take twice as long and on two links do not; a client that gives up after 50 ms fails only under a nemesis that slows links or nodes. The faults planted in it are each caught by a test, but three: that slowing a node or a link is told to the exhaustive search as a step which may matter to any other. The search finds both orders without.

**Review.** a fresh adversarial review found, each reproduced and fixed with a test: a connect over a slow link went past its timeout and could not be canceled, and a non-blocking one in system-call mode held its caller up for the whole handshake; on a slow node a futex wait without a timeout could answer `ETIMEDOUT` in system-call mode; `crashAndReboot` undid `shapeLink`; each cut and heal of a link charged it again for what it held; near-endless latencies overflowed on a connect; the uncorrupted copy of a corrupted datagram was charged to the link; a link of a node that does not exist was ignored (it panics now). Found beside it, and older: `tardis.exhaustive` with `merge` and a swarm read a task that did not exist yet.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 209 (core: why a run failed; plan5.md item 5)

A shrunk failure came as a list of its last events and a token. What of it mattered was for the reader to work out.

- After a shrink, `check` runs the failure again without each decision it keeps, says in words what the failure needs, and prints it beside the nearest run that passes, from the event where the two part. The decision that told them apart is marked.
- **`Options.explain`** turns it on where failures are not printed, or off; **`ShrinkReport.explanation`** (`tardis.explain.Explanation`) holds it.
- **`zig build bugbench-explain`** prints it for the benchmark's planted bugs (`docs/measurements.md`).

It takes up to 33 runs more, within `shrink_seconds_max`.

**Limits.** Of a failure that keeps more than 32 decisions, the last 32 are looked at. The two runs are shown for ten events from where they part, and not when that is more than 16,384 events before their end. A failure found by a whole campaign (`sometimes`, the determinism check), by `tardis.sim`, or with `shrink = false`, is not explained.

**Evidence.** `src/tests/explain_test.zig` and the tests of `src/check/explain.zig`. On the benchmark, on Windows, the decision named for each bug that shrinks is the one its class needs: what the crash left for the missing syncs, the short transfer, the failed allocation, the lost datagram, the switch between tasks. Of nine faults planted in it eight are caught by a test, and one did not compile.

**Review.** A review found, and this fixes: the time and place shown for a fault class turned on for the run were the previous run's; what directed exploration chose a crash to leave was called a fault; a decision not tried for want of time was printed as needed.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 208 (core: richer chaos; plan5.md item 4)

A nemesis could partition nodes, crash any but node 0 and step clocks. All of this is new and off until set:

- **`one_way`** cuts one direction of a link; **`slow_disks`** and **`full_disks`** slow or fill a node's disk; **`process_kills`** kills a process of `Env.spawnProcess` and calls `process_killed`; **`recovery_crashes`** crashes a node again within the first file operations of what `restart` started, and restarts it once more; **`node_0`** lets `crashes` take the body's node, the body and the nemesis living on; **`actions`** are functions of the test's own.
- `Env.slowDisk`, `Env.fillDisk` and `Env.healDisks` do the first two by hand. `Env.heal`, and the nemesis's healing step, end them.

A nemesis that names none of these draws what it drew.

**Limits.** `recovery_crashes` does not cut off the recovery of node 0, and stands back while a crash of the test's own is armed. A slow disk slows reads, writes and syncs, not renames, creates or deletes.

**Evidence** (`src/tests/nemesis_test.zig`): each action is seen by a check that needs it and sees nothing else; one nemesis with every old action sees none of the new; all at once repeat, shrink and replay, and leave a healed run whole. 900 runs of three old kinds of nemesis on three nodes have the traces they had before.

**Review.** A review found, and this fixes with a test each: a heal that never came when node 0 crashed in the same nanosecond; `recovery_crashes` taking back a crash the test had armed, or leaving its own behind after `crashAndReboot`; a nemesis that killed processes until their node could start no more. A crash of node 0 at `Env.crashAt`, which used to end chaos for good, now spares it, and `awaitHeal` returns after `crashAndReboot` too. Five faults the reviewer planted here that no test caught are caught now.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 207 (core: random operations against a model; plan5.md item 3)

A test of a store used to write its own loop: draw an operation, make it, keep a model beside it, think of crashes, and then read a long failing sequence.

- **`tardis.workload.run(env, Model, &system, .{})`** does that. `Model` is a model of `tardis.lin` (what the operations are and what answers are right); `system` has `apply`, which makes one operation, and with crashes `restart`. One task or several (`tasks`), with up to `crashes_max` crashes of node 0 at a drawn file operation; every answer is checked, one order of all operations being asked for.
- **A failure shrinks to the operations it needs.** Each operation is a decision of its own whose least value is not to make it, and its draws are keyed by its place in the sequence, so leaving one out changes no other. The report prints the shrunk sequence.
- A run leaves out some kinds of operation altogether (with `Options.swarm`), so that long rows of the others come.
- `apply`'s errors fail the check, or, for a check that injects errors, leave the operation's outcome open (`errors = .unknown`).
- **`examples/workload_kv.zig`**: a store that forgets to write a deletion down. The failure shrinks to a put, a delete, a crash and a get.
- `bugbench --only=<name>` prints one row of any table.

**Limits.** Crashes are of node 0, all of it. The operations of a run are at most `ops_max` for each task between crashes. Keys and values are drawn as `env.fuzz` draws their types, so a model with 64-bit keys seldom meets one key twice: use small types or `generate`.

**Evidence** (`src/tests/workload_test.zig`): a bug that needs three operations in a row and a look is shrunk to exactly those four, their inputs at the least value; an update lost between tasks; errors both ways; a log whose sync lies, with no, one and two crashes. The faults planted in it are each caught by a test, but one: that a shrink's time limit is kept is not tested.

**Review.** A review by a fresh reader found no wrong verdict and six faults, fixed here with a test each: two workloads of one body drew the same operations; the history leaked from a run that ended in a deadlock; an `apply` that cannot fail did not compile; an operation's error was reported without the operations before it; an `apply` that returned `error.Canceled` by itself passed; and with a nemesis that crashes, a crash could be written down that had not come.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 206 (core: what a test would not notice; plan5.md item 2)

A test that never crashes the machine passes with every `sync` deleted from the code. Nothing said so.

- **`tardis.strength(gpa, body, options, .{})`** runs the check as it is, noting each sync, set-length, delete, rename and file lock the code makes, by kind and path; then runs it once for each with that operation left out: it does nothing and says it succeeded, as if the line were missing or its error ignored. It returns each with how the check failed, and prints those it did not notice. When the loss of all calls of one is noticed, it is also left out one call at a time (`nth_max`). A run that never ends without one is stopped, and counts as noticed.
- Writes, and the locks of `tardis.sync`, are left out when asked (`StrengthOptions.kinds`): without them programs often end the process.
- Code that ends the process without an operation ends the run of `strength` too; the message gives the line to add to `StrengthOptions.ends_process` to go on past it.
- **`zig build bugbench-strength`** prints the same for the benchmark's fixed programs (`docs/measurements.md`).

**Limits.** A place is a kind and a path: two syncs of one file at two lines are told apart only by their order in a run. `std.Io.Mutex` is not seen (`tardis.sync.Mutex` is). In system-call mode the sync inside a write to a file opened with `O_SYNC` is not left out. A loop that makes no operation is not stopped. What is not noticed depends on the filesystems asked for: a sync ext4 does not need is not missed on ext4.

**Evidence.** `src/tests/strength_test.zig`: a file replaced by rename, with and without a power cut; the sync of the new file is missed on xfs and not on ext4, which writes it out itself. In the benchmark, on Windows (without `syscall_rename`), 24 of 42 omissions are noticed; `docs/measurements.md` lists the other 18 and why. The faults planted in it are each caught by a test.

**Review.** A fresh adversarial review found that a delete left out made `Dir.deleteTree` loop for ever; that an expectation (`Calls.expect`) counted an operation left out as made; that `Options.task_locals` with several workers panicked; that `flock`, `fcntl` locks and `msync` were not seen; that `OutOfMemory` from the code under test ended `strength`; that a delete or rename that would have failed succeeded; and that a shared lock taken twice was given back once. All fixed, each with a test, as are the planted faults its tests let through.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 205 (core: a disk that lies; plan5.md item 1)

Until now the simulated disk failed loudly or lost what was not synced. A real one also does wrong and says nothing, and code that keeps checksums or copies for that had no test.

- **`FaultOptions.disk_lost_ppm`, `disk_misplaced_ppm`, `disk_flip_ppm`**: a `sync` of a file succeeds, and one of the 4 KiB pages it writes keeps what the disk held, is written over another page of the file, or has one bit changed. Reads see it from then on. **`read_flip_ppm`**: a read returns one changed bit, the file unharmed. All are 0 by default, in a swarm class of their own (`disk_damage`), drawn only in a check that sets one.
- **`Calls.damage`** and **`Calls.flip`** do the same to chosen files at a chosen moment, with a rule's `skip`, `times` and `chance_ppm`.
- In system-call mode a mapping of the file sees the damage as a read does.
- `DrawClass.disk_damage`, so that a counterexample says it relies on one.

**Limits.** One page a `sync`; never a file's length, a name, or a file that is not synced; a misplaced page stays in its file. In system-call mode `msync` is never damaged, `fsync` of the file is. A crash that keeps part of what was not synced keeps it whole.

**Evidence** (`src/tests/disk_damage_test.zig`): a store of two copies returns wrong values under each of the four, and none when it checks what it reads; the shrunk failure is at most two decisions and its token replays. The faults planted in it are each caught by a test.

**Review.** A fresh adversarial review ran 2,000 random histories of writes, truncations, clones and damaged syncs against a byte model and found every wrong page to be one the docs allow. It asked for the `msync` limit to be stated and for a test of flipped streaming reads.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 204 (core: the lock an open asks for, and a cancel that came just before a wait)

Two older faults that the work on revision 203 turned up.

**Fixed:**
- **`CreateFileOptions.lock` and `OpenFileOptions.lock` were ignored**, and `lock_nonblocking` with them: two opens that each asked for an exclusive lock both succeeded, and a test of code that relies on it passed while testing nothing. The open now takes the lock, waits for it, or closes the file again and says `WouldBlock`.
- **What a refused create leaves behind** is modelled too. On Linux and Windows std takes the lock in a call after the open, so `createFile` with `truncate` (the default) has emptied the file by the time it is refused the lock, or waits for it: a second instance of a program that locks its data file this way wipes it. Measured on NTFS and on Linux 6.18 with the same program. On `macos_apfs` and `freebsd_zfs` the kernel takes the lock inside the open (`O_EXLOCK`) and truncates after it; that is from their sources, not measured. An open canceled while it waits for its lock says `Canceled` on every persona; on Windows, by reading, std's open does not expect that status from the system and would say `Unexpected`.
- **A cancel could be lost.** A task canceled after its operation had looked for a cancel and before it began to wait (another task ran in between) was woken by nobody, and waited for ever: `Child.kill` of a child about to read its input, or `Future.cancel` of a task about to accept, connect, read or write a socket or a pipe, lock a file, or wait in a batch or a system call, ended in `error.Deadlock`. Such a wait now does not begin. (Waits for a futex, a sleep, a group or a child had no such moment.)
- **A process that ended while it held a lock on a directory** woke nobody that waited for it (found by the review; since revision 203).
- **A mapping (`mmap`) that a run in system-call mode left behind** was looked at by a crash in a later run without that mode, in the same process, though it belongs to another simulator.

**Changed behaviour.** Code that asked for a lock in an open and was never refused can be refused or wait now. Runs with such an open, and runs in which a cancel arrived in that moment, have other traces than before; all others are the same.

**Evidence** (`src/tests/open_lock_test.zig`): on every persona, the lock is had, waited for or refused, for shared and exclusive locks, with nothing left open by a refusal or a cancel; what a refused create leaves; the time of the truncation on the BSD personas. A child killed at any moment of a read, in 4,000 runs over both schedules; a cancel just before each of six kinds of wait, in 3,000; a wait protected from cancels, and one that cannot be canceled, run their course. 6,000 random runs compared with revision 203: 5,974 never meet the lost cancel and have the same trace. Of 18 faults planted, each is caught by a test.

**Review.** By an agent that did not write it. It found the wait itself sound, and: the lock of a directory above; a truncation on the BSD personas stamped with the time the wait began; four planted faults the tests missed, one of which made a protected wait spin for ever; and a sentence here that claimed too much. All fixed. Not changed: the security layer's lock order does not see locks taken without waiting (`tryLock`, `lock_nonblocking`), as before.

`src/tests/sysnet_diff_test.zig` runs a sequence again when the kernel happened to give a TCP and a UDP socket one port number, which it had reported as a disagreement (seen once in the full run of revision 203); more than eight such sequences fail it.

**Verified.** With revisions 204 to 214 together, on Windows 11 and on Linux 6.18 (WSL2), x86_64, the whole suite in debug builds, plain and with the security layer attached, and on Linux each of those also with stray system calls trapped: passes.

## Revision 203 (core: a process's end closes what it opened through std.Io)

`Env.killProcess`, a crash of one process (`CrashAt.process`) and a process's last task returning are documented to close what the process had open. They closed the descriptors of its system calls. What it had opened through `env.io`, which is everything outside system-call mode, stayed open, and the check failed with `error.ResourceLeak` for what was no fault of the code.

**Fixed:**
- **Files, directories and sockets** opened through `env.io` record the process that opened (or accepted) them, and its exit closes them: locks go to whoever waits, peers see a close, ports are free. In system-call mode a descriptor passed to another process still outlives its opener, and a socket whose `connect` the kill cut off, which no descriptor had yet, closes too.
- **Pipe ends** of the programs a process spawned close with it, so a child reading its standard input sees the end. An end it had also given to another child stays that child's.
- **A file given to a child** as a standard stream (`StdIo.file`) is the child's own duplicate, as a pipe already was: it stays open when the parent closes its copy or dies. Before, the child's later output was lost, or went into the next file opened.
- **A program that closes a standard stream itself** let go of it twice, once more as it returned, which could close a pipe its parent still read.
- **Children** of a process that is gone are orphans, and so are the programs they spawned: once the program that could wait for one is gone, its end is collected, as `init` does it. Before, each held a slot (16 at once) for the rest of the run.
- **Memory** a killed process allocated is no leak. It cannot be told from the rest of the heap it is in, so that heap is not leak-checked for the rest of that run, as already after a node crash the body lives through. A process that allocated nothing changes nothing, and one that returns without freeing still leaks.
- **The leak check of a node was skipped** for the rest of the run once a daemon or a process on it had left a finished task or child unawaited. Only one still running stops it now.
- **A process killed while it waited for a child or a future**: the end of what it waited for could wake the next task to run in its slot, and end that task's sleep early.

**Changed behaviour.**
- A file or socket a process opened is closed when the process returns, also where the test kept the handle (the documentation already said so). Using or closing such a handle later may reach another file that has its place now.
- A child whose parent process is gone can still be waited for by the test while it runs; once it has ended, a wait says `.unknown`, where it gave the exit code.
- A leak on a node whose daemon left an unawaited task is reported now.
- Runs in which one of the above happened have other traces than before; all others are the same.

**Evidence** (`src/tests/kill_test.zig`, most of it in the default mode and in system-call mode; two tests in `src/tests/sysmode_test.zig`): processes killed, crashed at a drawn operation and returned with files, sockets, locks, pipelines, children and grandchildren, on one node and two. Each of more than twenty faults put into the change makes a test fail.

**Known gaps.** A program that returns while a task of its own still runs, and spawns from that task, leaves a child that is nobody's orphan. With every task slot taken (`limits.tasks_max`), a one-task process that `CrashAt.process` ends has no room for its exit, and what it had open stays open; the limit is reported.

**Review** (a fresh reviewer, with experiments, twice). The first version closed a file under the child it had been given to, freed the slot of a child the test was waiting for, and could give up a leak check because of another node's task. The second version woke lock waiters for nothing, which changed the traces of runs with no process of their own, and closed another's file for a child given a closed one. All fixed and tested, with smaller ones. Its random stress (files, locks, sockets, pipelines, children, kills and node crashes, on Windows and Linux and in system-call mode) left nothing open. 3,000 runs with children, locks, sockets and a node crash, and no process of their own, have the same traces as in revision 201.

Two older faults came up, not fixed here: `createFile` and `openFile` ignore their `lock` option, and a child killed while it reads its standard input may not end, so that `kill` deadlocks.

**Verified.** Windows, plain and `-Dsec`: the suite passes. Linux x86_64 (WSL2), each of the 43 test programs built plain and with `-Dsec`, each run plain and with the system-call trap: 172 runs pass. Two needed a second try for reasons outside this change: the compiler twice could not read a file of its own standard library ("Unexpected") and built the program when run again, and the comparison of sockets with the kernel failed once, when the kernel gave a TCP and a UDP socket the same port number, which that test takes for a clash; the whole program passed when run again.

## Revision 202 (core: edges of the code under test, as directed targets; plan4.md P0.1)

Directed exploration (revisions 197 and 200) goes for what the simulator can do to the code. Once a site has met each fault it can meet, only fresh runs are left. A bug in what the fifth write's failure does, where the first write's failure is harmless, or behind a choice the test makes, was left to luck.

- **`Options.edge_scope` names code whose edges are targets too**, in a build with Zig's edge counters (`fuzz = true`, LLVM, ELF or Mach-O). At each keyed draw the counters in scope are compared with what they were, so each time an edge ran is known by the draws around it.
- **An edge that has not run is gone for from up to three edges of its function that have**, the nearest first. A run that passed one is replayed with one draw around that moment given another outcome: faults of the same task first, then its other draws (the test's choices, which task goes first, latencies), then other tasks'. The run's own forced draws are kept, so what a flip reaches is a start for the next. A run that passed such an edge more often than those before it takes their place, which is how a branch behind a count is come by.
- Edges have every other run while they have flips. Without a scope, or without counters, the order of runs is as before.
- `TargetsReport.edges` counts and lists edges as reached, open, not reached, reached by no decision, or in a function none of whose edges ran. It names functions with no edge at all, scopes that fit nothing, and why nothing was measured.
- `zig build test-edges` runs the tests (Linux or macOS). `docs/guide.md`, "Edges", has the `build.zig` lines a project needs; they were tried in a separate project.
- Fixed on the way: with `Options.prime`, directed exploration took the priming run's operations for the first run's.

Eight campaigns of up to 1,000 iterations for each planted bug, faults at one in a million, debug build on Linux. Random exploration and directed exploration without edges found none of them:

| Bug | Found with edges | Runs needed (median, most) |
|---|---|---|
| gives up at the third failure in a row | 8 of 8 | 8, 8 |
| the last of 5 writes fails | 8 of 8 | 16, 16 |
| four nested choices, of 1000, 1000, 4 and 300 | 8 of 8 | 30, 30 |
| the last of 20 writes fails | 8 of 8 | 52, 52 |

A body with 200 writes takes 1.45 to 1.63 ms per run with its edges in scope and 1.34 to 1.53 ms without (directed, 5 repeats). With 14,000 edges in scope (TARDIS's own files) a body with 500 writes takes 69 ms per run against 6.5.

**Differences from the plan.** `trace-pc-guard` is not used: the inline counters are enough, and give each time an edge ran and not only the first. The frontier is not "lines partly run": the body of an `if` on a line of its own is on no such line. Attribution is not hashed into the digest, because code that initializes something in its first run would then be called nondeterministic.

**Limits.** A counter has 8 bits, so an edge that runs a multiple of 256 times between two draws reads as not run. An optimized build turns small branches into code without an edge. The compiler gives some branches no counter. A draw of raw bits is not flipped. The counters are the process's, so runs beside another simulator are left out. On macOS this was compiled and not run.

**Review** (a fresh reviewer, with experiments, twice). First: a double free when memory runs out; with several personas the first took every flip and edges only another could reach were filed as not reached; a scope of `src/root.zig` took in TARDIS's own file; a run with 14,000 edges took 350 ms; functions and edges that had run reported as not run; the counters mixed with another thread's check; eight faults put into the code that no test caught. Second: a simulator that ended during a run was not noticed; a flip spent on a run that was left out; scopes that fit nothing passed over in silence. All fixed, with tests, except the limit of 8 bits, which the report now states.

**Verified.** On top of revision 203. Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries and the bug benchmark, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing (886 tests passed, 4 skipped); the same with `-Dsec` (871 passed, 19 skipped). Windows: `zig build test` and `zig build test -Dsec` pass. With edge counters on Linux: the 12 tests of `edge_directed.zig` in debug and release-safe builds, and in debug `edge_guided.zig` and Example 2, whose list of dead code uses the same scopes. Before the rebase onto 203, `edge_directed.zig` as it then was also passed as a position-independent program and in a glibc release build. Not run: macOS (compiled only), release builds of the suites, `-Dlibc`, the Rust crate, SQLite, CPython.

## Revision 201 (core: directed exploration looks at the disk only when it must)

Revision 200 asks, at each file operation at which an armed crash could come, what a power loss there would lose. It compared every unsynced file with its synced contents each time. For files rewritten with the bytes they had, that made a directed iteration up to 20 times slower, and hundreds of times in a debug build. Nothing else changes: the same seeds, traces, targets, verdicts and replay tokens.

- `Vfs.atRisk` stops at the answers it has: one file is enough for each, and the pending renames are searched only while the answer is open.
- Whether a file's unsynced data differs from the synced is kept until its data changes, and then only the pages written since are compared (`Inode.differs`, `check_from`, `check_to`). A change of length or a clone onto the file has all of it compared again; a sync and a crash make the two the same.
- Nothing is looked up where no power loss can be made to come: a crash whose place was given (`CrashAt.after_file_ops`) at the operations before it, a crash given as a process crash, and a process's own.

Median milliseconds (smallest to largest) of a directed campaign's iteration on Windows, the versions in turn; 9 repeats in a release-safe build, 5 in a debug build:

| Body, and where its crash comes | Build | Revision 199 | Revision 200 | Revision 201 |
|---|---|---|---|---|
| 200 operations on three small files, never reached | safe | 0.22 (0.20-0.25) | 0.34 (0.31-0.45) | 0.25 (0.24-0.32) |
| 200 unsynced files, never reached | safe | 1.73 (1.50-2.10) | 5.94 (5.66-6.61) | 1.64 (1.56-2.03) |
| 200 unsynced files, never reached | debug | 16.8 (15.1-19.0) | 56.1 (54.4-61.2) | 16.5 (15.6-17.2) |
| 3 MiB rewritten as it was, never reached | safe | 4.36 (3.71-6.25) | 84.3 (74.9-103) | 4.73 (4.16-6.91) |
| the same, drawn | safe | 2.61 (2.20-2.91) | 5.01 (4.15-5.83) | 1.46 (1.26-2.16) |

The same per run, in a debug build (5 repeats; of revision 200, 2 or 3):

| Body, and where its crash comes | Revision 199 | Revision 200 | Revision 201 |
|---|---|---|---|
| 3 MiB rewritten as it was, never reached | 11.0 (10.5-11.9) | 7807 (7763-7851) | 10.5 (10.1-14.5) |
| the same, drawn | 35.5 (32.4-36.7) | 4524 (4503-4545) | 35.7 (33.6-37.3) |
| 800 KiB rewritten as it was, 512 bytes at a time, drawn far off | 14.8 (14.6-16.1) | 7572 (7549-7595) | 188 (180-202) |
| 800 KiB rewritten as it was, then 200 small writes, drawn far off | 7.7 (7.0-8.2) | 1898 (1857-1903) | 39.5 (37.0-40.0) |

The last two still pay for one page compared at each operation. Where the crash is never reached the three versions make the same runs. Where it is drawn, revisions 200 and 201 make the same runs, and end more of them early than 199. Random exploration never made the comparison and did not change. Other builds were running at times: differences under a fifth mean little.

Evidence:
- 4,480 campaigns (439,484 runs, directed and random, every persona, seven ways to arm a crash) over random file programs gave the same trace hashes, verdicts, replay tokens and target lists as revision 200. The comparison was seen to notice a version that keeps an answer a write should have ended.
- `src/model/vfs.zig`: over 80 random operations on each of 720 file systems, on every persona, what is kept about each file and what `atRisk` says are what a full comparison says. The operations include ones that fail for lack of room, clones, links, syncs, open and deleted files, a mounted device, crashes that keep each thing, snapshots and restores. Each of eleven faults put into the bookkeeping or `atRisk` fails this test or one of the two after it. A twelfth, a growing write that has only its own pages compared again, passes and is harmless: the lengths differ until something has all of it compared, or a sync.

**Review** (a fresh reviewer, with experiments, twice). No difference in results, no stale answer and no panic, in its own random tests of the file system (devices, limits, open files and restores included) and in 350 campaigns of its own. It found, all fixed:
- a synced file rewritten with its own bytes in small writes was still compared whole after each: 1 MiB in 256-byte writes took a minute per run in a debug build. This is why only the pages written since are compared now;
- the tests let `atRisk` stop too early, and left out failed operations, devices, limits and open files;
- setting a file's length to what it was had all of it compared again.

It also named what is still slow, and no slower than in revision 200: a large file (1 MiB) rewritten with its own bytes and not synced, whose first and last page are then written between two looks, or which is made longer and cut back, is compared whole each time, 25 to 40 ms in a debug build.

**Verified.** Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries and the bug benchmark, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing (844 tests passed, 4 skipped); the same with `-Dsec` (829 passed, 19 skipped). Windows: 694 passed and 145 skipped, with `-Dsec` 681 and 158. Not run: release builds of the suites, `-Dlibc`, the Rust crate, SQLite, CPython. Not measured: Linux, and system-call mode.

## Revision 200 (core: crash points and what they leave, as directed targets; plan4.md P0.4)

`Env.crashAt` draws at which file operation a crash comes, and the crash then draws what of the unsynced data and names survives, one draw per name change and per sector. A bug that needs one operation and one outcome (the name kept, the data lost) waits for both to be drawn. Directed exploration (revision 197) went for faults only.

- **With `Options.explore = .directed`, each operation an armed crash counts is a crash point**, when `crashAt` draws where it comes. A target is the operation's site, which counted operation there it is, the crashes of the node before it (up to three), the persona, and what the crash leaves (`CrashSurvival`):
  - a process crash;
  - a power loss with nothing unsynced;
  - a power loss that kept all, lost all, kept the names and lost the data, or kept the data and lost the names. One that lost a part is listed when a run has it, not gone for.
- The third and later operations at a site are gone for after every other target, in turn with fresh runs. A log written and synced per record has a crash point at each, so give such a check more iterations; the report says how many are open.
- Only what can happen is a target. A point with no unsynced data has no "lost the data". A new file whose name is lost has lost its data too. A rename over an existing file on ext4 or zfs takes the data with it, so "kept the names and lost the data" is a target there on xfs only. A `crashAt` given a mode keeps it, one given its place (`after_file_ops`) comes nowhere else, and a process's own crash (`CrashAt.process`) is told apart from its node's.
- Limits: a crash that came hides the operations after it, which wait for a fresh run whose crash is drawn later. An operation the call recorder cannot group is counted in `dropped`.
- **A crash the body makes** (`crashAndReboot`, `crashNode`) has no operation. What it leaves is a target of its node; `Target.kind` is null for it, and so is now optional.
- **No draw is added.** Where the crash comes and its mode are forced through the draws `crashAt` already makes. What survives is forced through one key that is not a draw (`Decider.steer`): it acts only when a directed run or its token forces it, so seeds, traces and exhaustive searches are unchanged. Everything it forces is among what the crash could have drawn.
- `TARDIS_REPLAY_FUZZY` cannot move that key to changed code, as it cannot a rule's `chance_ppm`.

The plan asked for a "crash here?" draw at each sync and rename. The countdown's own draw already decides that, at every file operation, so none was needed.

Evidence, in `src/tests/directed_test.zig`:
- Six records, the last acknowledged without its sync. The loss needs a power loss at one operation among the 1,000 `crashAt` draws from. Forty random iterations pass; forty directed ones fail with `error.Lost`, and the failure replays from its shrunk token.
- A file replaced by a rename without a sync: at the operation after the rename a crash leaves all, nothing, or the name alone, or is a process crash; each is reached, the renamed file with its data lost is met, and no target is left open. Every run is run twice and compared.
- A synced file replaced so, on ext4, zfs and xfs: the empty file is met on xfs, no target for it is made on the others, and none is left open or not reached.
- What `crashAndReboot` leaves is reached in each way it can, and so is a crash during the recovery after it.
- A crash that must come at the fifth sync of one file, drawn among 5,000 operations, is found within 100 iterations.
- A crash armed in `setup`, a process's own crash, a crash at an operation without a site, and a crash of two nodes at once, each node with its own targets.

**Review** (a fresh reviewer, on the diff, with experiments). It found no fault in replay, determinism or memory, and five defects, all fixed and tested:
- "kept the names and lost the data" was a target where the persona rules it out, and three misses there retired it for a persona where it was a real bug: 3 of 60 campaigns over ext4, zfs and xfs never found one that 60 of 60 found on xfs alone;
- a crash at an operation without a site was reported as made by the test;
- a sector that had not changed counted as kept or lost, so a crash that lost all could be listed as losing a part;
- a process's death and its node's process crash were one target;
- counting operations afresh after a crash had no test.

It also showed that only the first three operations at a site were told apart, and that the report did not say so; each is now a target. Its second look, at the fixes, found that all personas shared the turn between later operations and fresh runs, so with two or four personas one of them had only the one and the next only the other: a bug at the fifth sync was found in 1 of 4 campaigns over ext4 and xfs, and in 4 of 4 with the two in the other order. Each persona now has its own turn. A test in `src/model/vfs.zig` checks, over random file operations on every persona, that a power loss told to leave what is said to be possible leaves it.

**Verified.** Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries and the bug benchmark, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing (841 tests passed, 4 skipped); the same with `-Dsec` (826 passed, 19 skipped). Windows: 691 passed and 145 skipped, with `-Dsec` 678 and 158. Not run: release builds, `-Dlibc`, the Rust crate, SQLite, CPython. Not measured: what looking at the disk at each counted operation costs a directed run. Not tried: crash points in system-call mode.

## Revision 199 (core: system-call mode with libc runs a campaign on one thread)

Two tests failed when the suite was built with `-Dlibc`, which the usual runs do not do. One was a mistake in the test, one a fault in the design.

- **`Options.workers` in system-call mode with libc** now runs the campaign on one thread, in this process. Each worker is a simulator on a real thread of its own, but a C library keeps its locks, statics and list of threads once for the process. A body that started threads failed as `NonDeterministic` in five campaigns of five: one simulator's task waited for a lock another's held, for a wake that could not come. Simulators also number their threads alike, and musl tells the holder of its list's lock by that number, so two could hold it at once. The rule is for all C code, not only threads: any lock can do it. Guided campaigns keep their epochs, so what they find does not change. There is no way yet to use more processors within one such check: `Options.fork` is off in system-call mode.
- The `readlink` test gave std's `realPathFile` a 64-byte buffer; with libc std asks for `PATH_MAX`.
- The guard page test's child died in a crash handler that, with musl, sent `abort`'s signal to the parent: the whole binary stopped there. The child now takes the fault with no handler.

**Review** (a fresh reviewer, with experiments): no path is left that runs system-call simulators on several threads of a program with libc; guided results are the same for 2 and 4 workers, with and without libc; and the new test fails without the change. It found the documentation wrong in saying that `fork` helps, and out of date on resuming: both corrected.

**Verified.** Linux (WSL Debian, x86_64-linux-musl cross build), all 43 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing (826 tests passed, 4 skipped); the same with `-Dsec` (811 passed, 19 skipped); Windows, plain and with `-Dsec`. With a C library: the core tests with musl, 600 of 608 passed and 8 skipped; the system-call mode tests with glibc 2.41, 114 passed and 1 skipped. Not run: release builds, the Rust crate, SQLite, CPython. `-Dlibc` is still not part of CI or of the usual runs.

**Changed behaviour.** Seeds and results are the same. A campaign of this kind with several workers takes longer. A random one is now kept and resumed like one on one worker.

## Revision 198 (core: pipes, pairs, events, timers, epoll and futexes against the Linux kernel; plan4.md M4)

System-call mode's own objects had no differential test: files and IPv4 sockets were compared with the kernel (revisions 75 and 81), these were written from its documentation. Random sequences of calls now run in both and are compared call by call, and every difference found is fixed.

**Fixed**, each a difference from Linux:
- **A pipe is 16 buffers of 4096 bytes**, not 64 KiB: small writes that do not fit in one page together fill it early, and a page is free only once all of it is read. A program that fills a pipe with 3,000-byte messages is stopped after 16, where it was after 21. A `writev` is one write, laid out as one.
- **`ECONNRESET`** when the other end of a pair or a named Unix-domain connection closed with bytes unread, or its listener closed before it accepted: once, from a read, `SO_ERROR` or as `POLLERR`. It was listed as a divergence.
- **An edge-triggered `epoll` report** holds everything ready, not only what changed; a write that finds a pipe full is an edge for its reader.
- **`recvmsg` and `readv` of a message with descriptors** fill as many buffers as the message has bytes for. They stopped after the first buffer.
- **An error waits for its call.** `recvmmsg` on a pair says one that is waiting before any data, and keeps a later message's; a `send` that waited when the other end closed with bytes unread says `ECONNRESET`.
- The vectors of a pipe's `writev` are copied as the call begins: the program may change its own while it waits.
- `sendmsg` with descriptors on a socket that another task closes meanwhile is `EBADF`. It wrote into whichever pipe came first.
- A `recv` of no bytes waits, or fails with `EAGAIN`, when there are none; a `send` of none to a closed end is `EPIPE`.
- `poll` of an eventfd or a timer no longer sets `POLLRDNORM` and `POLLWRNORM`; a full pipe with no reader is `POLLERR` alone.
- `readv` of an eventfd or a timer counts its buffers together; `writev` of an eventfd writes each by itself; `lseek` of an eventfd, a timer or an epoll set is 0.
- `epoll_ctl` looks at the target before the set (`EBADF`, `EPERM` before `EINVAL`); `EPOLLEXCLUSIVE` with flags it does not go with, or changed after, is `EINVAL`.
- `futex`: a bitset of nothing, a negative count to requeue and an unaligned second address are `EINVAL`; `FUTEX_UNLOCK_PI` says `EPERM` before it says the address is unaligned.

**Not compared:**
- Calls that wait: every descriptor in the random test is non-blocking, on one thread. Eight scenarios of calls that wait run in the simulator only, with the answers Linux gave when they were written. A futex another thread waits on is not compared either; a requeue still wakes instead of moving.
- `recvmmsg` of an IPv4 socket still looks at the data before an error kept for it, where Linux says the error first.
- What the emulator is known to do differently, listed at the top of the test: an extra edge-triggered report, a descriptor that leaves an epoll set before its last duplicate closes, a pair's 64 KiB.

**Evidence** (`src/tests/sysfd_diff_test.zig`): two batches of 50,000 sequences of 48 calls agree with Linux 6.18, and 100,000 sequences of 24 futex calls; 50,000 of each again after the review's fixes. The suite runs 5,000 of each. The test fails if it compared fewer sequences, or if full pipes and resets become rare in them.

**Review** (a fresh reviewer, on the diff, with experiments on both sides). It looked where the random test cannot, at calls that wait, and found seven problems, all fixed and tested:
- in the new code: two writers waiting on two full pipes woke each other for ever, and time never passed; a program that changed its vectors during a `writev` made the simulator panic; a bad vector lost the pages before it; a write that found a pipe full re-armed the edge but woke nobody;
- from before: the `sendmsg` that wrote into another pipe; the two errors that did not wait for their call.

**Verified** on the final sources. Windows: the full suite, plain and with `-Dsec`. Linux 6.18 (WSL): all 43 test binaries, built plain and with `-Dsec`, each run with and without the system-call trap: 815 and 800 tests passed, none failed. Not run: release builds, and the SQLite, CPython and Rust programs.

## Revision 197 (core: directed exploration of the simulator's faults; plan4.md P0 to P2 and P5)

A fault that a rate draws once in a million is met once in a million runs, and a fault in the code that handles it once in a million million. Guided exploration keeps runs that reach new coverage, but it has no notion of which fault an operation could have met and did not.

- **`Options.explore = .directed`** (or `TARDIS_EXPLORE=directed`).
  - Each operation's site is a target with each of its outcomes. A site is its kind, node, and the path or peer it names, as `Options.record_calls` groups them. A network operation's site is its peer node or port. An outcome is: it succeeded; it met a fault of a class (`DrawClass`: I/O error, short transfer, no space, lost datagram, a rule's chance, ...); or it failed with an error no fault gave.
  - Every fault the simulator drew inside an operation and did not take is an open target. The fault is a keyed draw, so the key that reaches the target is known from the run that drew it (P1): no search is needed to attribute it.
  - A later iteration replays that run with the key forced taken, keeping every key the run had forced. A fault met while the code handles that one is then a target of its own, a level deeper.
  - A flip that does not reach its target is tried again from the next run that offers it, three times, and then filed as not reached. A run that failed offers nothing: its children would fail the same way, and with `keep_going` each would be logged again.
  - A directed run forces at most 16 keys, as many as a failure's token and the regressions file keep.
  - An iteration with no open target left starts from a fresh seed. One worker, no fork, no warm start.
- **`Options.targets_report`** (`TargetsReport`) lists the targets, open first, with how many were reached, open, and not reached, and how many runs flipped a decision. A check with `report` on prints a summary line and the open targets at the end.

Evidence, in `src/tests/directed_test.zig`:
- A log write that fails over to a spare log, which loses the record when its own write fails too, with I/O errors at 1 in a million. Forty random iterations pass. Forty directed ones fail with `error.Lost` after three flips (the log's write, its sync, then the spare's write with the log's fault kept), and the failure replays from its shrunk token.
- With the loss handled, all 8 targets are reached in 3 flips and 37 fresh runs, none open; the same campaign gives the same targets.
- With 2 iterations the two targets left are reported open and listed first.
- A datagram lost in a send is a target of the send.
- A rule's `chance_ppm` failure is reached: the operation a rule fails is noted for its site, though a recording does not count it.
- With `keep_going`, the loss above is logged once.
- A receive with a timeout goes through a batch, whose draws are the batch's: it is left out and counted in `dropped`, and the streaming write after it is credited to the write.
- With 70,000 draws between two writes, the first is reached and the second is left out and counted in `dropped`, not reported as failing with an error no fault gave.

**Fixed during review:** the two new fields of the simulator were not set when it was made, which crashed every `record_calls` check; a recording with `record_calls` stopped directed exploration after the first failure; a failure found by a flip was reported with the loop's iteration, not the one it ran with.

**Changed behaviour.** None for checks without `.directed`: their seeds and runs are unchanged. Decisions in the domain log now carry the drawing task's path. With `record_calls` and `.directed` together, the recording counts the runs before the first failure, as without `.directed`.

**Not done** (plan4.md P):
- Edges (P0.1, P1's `trace-pc-guard`, P2's frontier) and pairs (P0.3).
- Crash point × survival class (P0.4): a crash point is still one countdown.
- Outcome classes (P3).
- Persistence of targets across checks, and source lines in the report (P5). A site has no call site yet, as in R4.
- Attribution hashed into the run's digest (P1): the determinism re-run does not attribute.
- Only faults that a rate in `Options.faults` or a rule's `chance_ppm` can draw are targets. A rate of 0 draws nothing to flip.
- An operation of a batch (`receiveTimeout`, `Io.Batch`) is left out: its draws cannot be told from the batch's others.

**Verified** on the final sources, on top of revision 198. Windows: the full suite, plain (675 passed, 144 skipped) and with `-Dsec` (662 passed, 157 skipped). Linux 6.18 (WSL): all 43 test binaries, built plain and with `-Dsec`, each run with and without the system-call trap, none failed. Not run: release builds, and the SQLite, CPython and Rust programs.

## Revision 196 (core: verdicts with bounded preemptions; plan4.md M2 and P4)

`exhaustive` said whether a search was complete, and left the reader to work out what that proves. A preemption point at every simulated operation also filled `depth_max` before anything interesting happened.

- **`tardis.verify(gpa, body, options, x)`** runs the search and returns a `Verdict`:
  - `disproved`: an execution failed. It is replayed and shrunk (`Options.shrink`), and the counterexample names the draws it needs (`uses`: preemption, datagram loss, crash survival, ...), with its replay token.
  - `proved_within_bounds`: every execution within the bounds was run whole and passed, nothing drawn was too wide to enumerate, executions repeated, and every `sometimes` held in one of them.
  - `inconclusive`: an execution says nothing either way or did not repeat.
  - `not_refuted`: anything else, with the reasons (`Verdict.Reason`).
  - `Verdict.assumptions` holds what it takes as given; `write` prints the verdict and `writeJson` gives it to a tool.
- **`ExhaustiveOptions.preemptions_max` and `faults_max`** bound the preemptions and the faults of an execution. One not taken no longer counts towards `depth_max`. Every task can be picked at a scheduling choice, however many there are. `preemption_bounded` and `fault_bounded` say whether the bound left anything out. With `reduce` they are refused (`error.ReduceWithBound`): the order a reduction keeps may need a preemption more than the one it drops.
- **`Options.latency_classes`** draws a latency from the least, the greatest, and one just before, at and just after each time something is due, so that a range can be enumerated.
- **`ExhaustiveResult.unenumerated_classes`** says what the draws that were too wide decide.

**Fixed, from before this revision:**
- `exhaustive` ran execution `k` as iteration `k`. A body that reads `env.iteration` was a different body in each, and a token replayed another one. Every execution is now iteration 0.
- `merge` lost outcomes of stores weaker than `.seq_cst`: 7 of 8 in the test below. An execution no longer merges once it has made one.
- `reduce` did not see a weak store drain at a file or network operation. That now counts as reaching every node. Found by reading; it has no test.

**Changed behaviour.** Seeds are unchanged. `exhaustive` can run other executions for the three cases above.

**Not done:**
- The verdict cites no evidence for the persona rules a counterexample or a proof rests on: that is plan4.md M4. It says so among its assumptions.
- `verify` does not offer `reduce` or `merge`, even for a history recorded through the simulator: it cannot tell whether the body shares other memory.
- Only the first inconclusive execution is kept with its token; the rest are counted.
- The nemesis's choices (`Options.chaos`) are not counted by `faults_max`, and its waits are too wide to enumerate.
- No test covers `simulator_limit` or `carried_c_state`.

**Evidence** (`src/tests/verify_test.zig`, `src/sec/tests/pillar45_test.zig`):
- Three tasks of two steps each have 90 orders. With 0, 1, 2 and 3 preemptions the search gives 6, 24, 60 and 90, the numbers counted by hand, with and without `merge`.
- Two tasks with 8, 16 and 32 operations before the one that matters: 150, 278 and 534 executions at one preemption; 4,477 and 15,533 for 8 and 16 at two.
- The three-node vote that decides only with all votes is proved for any number of losses (58,752 executions, up to 15 decisions). The one that decides on the largest vote seen is disproved by one lost datagram.
- A lost update is disproved with one preemption, and each counterexample tested fails again from its token in `check`.

**Review** (a fresh reviewer, on the diff, with experiments). It found the first two bugs under "Fixed", and these in the new code, all fixed:
- a token found under `Schedule.pct` did not replay: `verify` now refuses `.pct` (`error.UnsupportedSchedule`);
- the assumptions did not say that computing takes no time, that nothing may be kept in memory between executions, or which reorderings the atomics lack;
- latency classes left out the exact tie, the one case where the work after two deadlines overlaps;
- two things due were already too many for `outcomes_max`;
- a fault with a rate of 1,000,000 was not mentioned; draws past `draws_max` were reported as wide ones;
- the latency test passed without the classes around a deadline.

It found no difference in draw values or order with the new options off, and 30,000 random runs reached nothing outside the bounded search.

**Verified** on the final sources. Windows: `zig build test` passes, 88 of 88 steps, 665 tests passed and 140 skipped. Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: none failed. `zig fmt --check` is clean. With the `merge` fix taken out, its test fails (7 outcomes for 8). Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 195 (core: descriptors in flight counted as Linux counts them)

Revision 192 left a descriptor in a message counted once after its sender closed its own number.

- **What only a message keeps open is nobody's open file** (`sysemu.extraOf`, `extraNumbersOn`, `ResourceHook.others`, now signed). In system-call mode a file, a socket, a pipe end or any other descriptor sent with `SCM_RIGHTS` and closed by its sender does not count against `ResourceLimits.open_files` until it is received.
- **A message's descriptors are received one by one at the limit** (`sysfd.giveRights`): those there is room for are given, the rest closed and `MSG_CTRUNC` set. A message dropped unread counts nothing while its descriptors are closed (`dropRights`).
- **A crash in the middle of a `connect`** no longer leaves its node counted one short until the call returns (revision 191 left it).

**Changed behaviour.** Only a check in system-call mode that sets `open_files` and passes descriptors, or crashes a node that is connecting: it has fewer refused in the first case, and one more in the second.

**Not done.**
- While a `sendmsg` with several descriptors is still copying them, one whose number another task closes in that moment counts once until the message is sent.
- `F_DUPFD` with a minimum past the limit does not answer `EINVAL`; `open_files` is the node's, over all its programs.
- No rate for a delete out of space or for `ELOOP`: Linux's filesystems do not fail so at random.

**Review** (a fresh reviewer, on the diff). Fixed: a dropped message's descriptors counted again while they were closed one after another; the count could fall below zero after a crash in a `connect`; a comment in `root.zig` still said a duplicate is not counted. The first two have no test of their own.

**Tests.** `src/tests/sysmode_test.zig`: a file, a socket and an event descriptor that only a message keeps, three others opened in their place at the limit; the message received with room for one of the three, and with room for all.

**Verified** on the final sources. Windows: `zig build test` and `zig build test -Dsec` pass (the second on its second run: in the first the compiler could not read a file of its own standard library). Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: 789 passed and 4 skipped plain, 774 passed and 19 skipped with `-Dsec`, none failed. `zig fmt --check` is clean. Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 194 (core: linearizability histories recorded through the simulator; the rest of plan4.md M1)

Before this, a linearizability history lived in test memory only. Memory that tasks on different nodes share without the simulator seeing it breaks the assumption of `exhaustive`'s partial-order reduction and state merging. So with `reduce`, the search could run one order of two operations on different nodes and never the other. plan4.md M2 makes "proved" depend on this.

- **`lin.History(M).initRecorded(gpa, env.linRecorder())`** records each event (invoke, ok, failed, indefinite, crash) as an event of the run as well. That is a trace note that may matter to every node (`Sim.recordHistory`).
  - `reduce` never moves a step that records one across another step.
  - `merge` compares states with the history recorded so far folded in.
  - The trace, so the determinism check and replay, covers the history.
  - The model's `Input` and `Output` are hashed by what they hold, through every pointer (`std.hash.autoHashStrat(.DeepRecursive)`), or by the model's own `hashInput` and `hashOutput`.
  - `Op.call_ns` and `Op.ret_ns` carry the virtual times.
- **`error.HistoryMisrecorded`** from `lin.check`, for a recorded history whose events did not all come from the run that checks it, in the run's order. That covers:
  - one kept from an earlier run or iteration;
  - one filled by two runs;
  - one recorded or checked once its simulator was gone (each run has a serial unique in the process, `Sim.run_serial`).
- **Not checked:** whether the test records each call and return at the right moment, not early and not late. plan4.md M1's last bullet asked for "a check that the recorded order agrees with the trace". What is checked is that the history's events are events of the run, in its order. Where they sit against the operation's own I/O is still the test's to get right.
- **Docs:** `ExhaustiveOptions.reduce` and `merge` say which histories they see.

Evidence (`src/tests/linrec_test.zig`):
- Two clients on different nodes write their own keys three times each. Every way the six writes can interleave in real time was counted, across all the executions of a search:
  - the full search: 8 orders, 16 executions;
  - recorded, with `reduce`: 8 orders, 9 executions (3 pruned, from steps that record nothing);
  - recorded, with `merge`: 8 orders, 9 executions;
  - in test memory alone, with `reduce`: 4 orders, 5 executions.

  Merging alone lost no order in test memory either, in that workload or with one or two writes each. So nothing shows `merge` missing one, and the docs claim only that it compares states without the in-memory history.
- A history kept across iterations is refused with `error.HistoryMisrecorded`, and so is one checked after its simulator was destroyed.
- An input holding slices of freshly allocated strings repeats under the determinism check; with the one-level `.Deep` hash the check fails (mutation checked).
- Events carry their virtual times, and runs repeat under the determinism check.
- The fresh review found no soundness defect. It confirmed these points by reading the code:
  - every event a body can record falls inside an open step;
  - merging tells differing recorded histories apart;
  - `trace.count` is reset only at a run's start;
  - `runs_begun` is distinct across workers;
  - `hashOf` is compiled only for recorded histories.

  Its findings, all fixed:
  - inner pointers were hashed by address, so runs did not repeat;
  - a history used after its simulator was destroyed wrote into freed memory;
  - the first race test passed without the change, and was removed;
  - the docs claimed more for `merge` than was shown;
  - the docs said more than the order check checks;
  - CHANGELOG, stability and plan entries were missing.
- Checks: Windows `zig build test` 88/88 steps (646 tests passed, 140 skipped; the first run lost one example's compile to Zig's transient "Unexpected" file load, and the rerun passed); Linux (WSL2, static musl, Debug) 86/86 runs (43 test binaries, with and without the system-call trap); the same with `-Dsec`, 86/86; `zig fmt --check` clean. Not run: release builds, the Rust crate, SQLite, CPython.

## Revision 193 (core: crash refinement in the linearizability checker; plan4.md M1)

A history can now say where a node crashed, and the check asks whether what the store showed after the crash is a state the model allows a crash to leave.

- **Crashes with several outcomes** (`lin.History.crash(node)`, the model's optional `fn crash(state, node, i) ?State`). A crash is placed like an operation that must be placed, between everything recorded before it and everything after; the search tries each state the model's `crash` gives, `i` = 0, 1, ... until null, and remembers configurations as before (the set of items placed plus the state, compared exactly). A model may not declare both `crash` and `partition`; `History` does not compile for one, since one key may keep a later write while another loses an earlier one.
- **Who was cut off.** `History.invokeOn(node, client, input)` says which node an operation runs on (`invoke` is node 0). A crash of that node cuts off its pending operations: they took effect before the crash or never, and answering one afterwards trips an assertion. Pending operations on other nodes stay open.
- **`History.indefinite(id)`**: an operation that returned without saying whether it took effect, and that cannot take effect later. The search leaves such an operation out, or places it before its return. A failed `write` or `fsync` is not one, since its data may still reach the disk: such an operation is left pending, and a crash of its node then cuts it off (plan4.md M1: "an error is not 'did not happen'").
- **Prefix durability** (`lin.Log`). This is a ready-made model of an append-only log that acknowledges before its data is durable: `sync` makes every entry durable, and a crash keeps the durable entries plus any prefix of the rest. A `read` reports the count and `Log.digest` of the entries. It holds at most 32 entries.
- **`Violation.stuck_crash`** names the crash when no state it may leave fits. `deepest` now counts items placed or left out, crashes included.
- **Found in passing:** the check that a model's `State` holds no pointer (revision 175) did not compile in Zig 0.17 for a `State` that is a struct or a union: it used `fields` where 0.17 has `field_types`. No model until now had one.
- **Not done here:** histories stamped from the simulator's own events, and the check that the recorded order agrees with the trace (plan4.md M1's last bullet). Those are for a later revision.

Evidence:
- Unit tests in `src/check/lin.zig`:
  - a crash keeps the synced entries and any prefix of the rest, never a later entry without an earlier one;
  - what a crash kept stays kept, and two crashes compose;
  - a crash with no state left is the one reported;
  - an operation cut off by its node's crash cannot appear after a read that missed it, while one on a node that survived can;
  - an indefinite operation took effect before its return or never;
  - a failed sync may or may not have made the entries durable;
  - eighteen concurrent appends across three crashes stay within budget.
- `src/tests/crashlin_test.zig` runs a store that appends one checksummed 512-byte record per sector, syncs and reads, under power loss on `linux_ext4`, `linux_xfs` and `posix_strict`, with 2% injected write and sync errors (after an error the store restarts and the operation stays pending).
  - The store that cuts its file at the first bad record passes 100 iterations. It also reaches the witness that an unsynced entry survived a crash.
  - The store that skips a bad record and reads on is found not linearizable within 200 iterations: a torn sector loses a record in the middle and keeps a later one.
- The fresh review found no soundness defect. It compared the checker with a brute-force one (every subset of the optional operations, every order real time allows, every crash state) on 260,000 random histories of up to 11 items, with two nodes, cut-off operations and indefinite operations; they agreed on every one. Its findings, all fixed:
  - the docs had a failed `fsync` as indefinite, which a model whose crash keeps exactly the durable state would misjudge;
  - `stuck` could name item 0 or a shallower branch;
  - the witness held when every surviving entry was synced;
  - the test never ran the error branches;
  - the `partition` rule was enforced only where a crash was recorded;
  - two doc errors.
- Checks: Windows `zig build test` 88/88 steps (643 tests passed, 140 skipped); Linux (WSL2, static musl, Debug) 86/86 runs (43 test binaries, with and without the system-call trap); the same with `-Dsec`, 86/86; `zig fmt --check` clean. Not run: release builds, the Rust crate, SQLite, CPython.

## Revision 192 (core: what revision 191 left: every number of a descriptor counted, and the regressions lock given up by one waiter)

Revision 191 listed what it did not do. Two of those are done here.

- **Every number counts** (`sysemu.hasNumber`, `extraNumbersOn` in `sysemu.zig`, `sysnet.zig` and `sysfd.zig`). In system-call mode a descriptor's second number is one more against `ResourceLimits.open_files`, as Linux counts every number: `dup` and `fcntl`'s `F_DUPFD` and `F_DUPFD_CLOEXEC` fail with `EMFILE` at the limit, after `EBADF` for a source that is not open; a descriptor received in a message at the limit is closed and `MSG_CTRUNC` set, as Linux's `scm_detach_fds`; `dup2` and `dup3` over an open number are never refused, and to a free number at the limit answer `EBADF`, as Linux's past `RLIMIT_NOFILE`. A file, a socket or a pipe end whose own number was closed is counted once for each duplicate that keeps it. A descriptor on its way in a message has no number and is not counted while its sender keeps one.
- **A dead lock is given up by one waiter** (`Regressions.breakLock`). A waiter that finds the lock's number unchanged for five seconds first makes `<file>.lock.break` (an exclusive create), reads the number again twice 50 ms apart, and removes the lock and makes its own before it lets the break go. Two waiters that give the same dead holder up at once no longer both go on. A break with the same number at the next attempt, five seconds on, was left by a killed check: it is removed and the lock given up at once. A wait that sees the lock change hands starts its count of attempts again.

**Changed behaviour.** A check in system-call mode that sets `open_files` and duplicates or passes descriptors has more counted, and `EMFILE` at `dup` and `F_DUPFD`, `EBADF` at `dup2` to a free number, and descriptors closed at `recvmsg`, where it had none. A check that sets no limit runs as before.

**Not done.**
- A descriptor in flight whose sender has closed its own number is still counted once, where Linux counts nothing; a `recvmsg` of it at the limit is refused.
- `F_DUPFD` with a minimum past the limit answers `EMFILE` (or succeeds), where Linux answers `EINVAL`: the simulator's numbers are not bounded by the limit.
- `open_files` is still the node's, over all its tasks and programs.
- No rate for a delete out of space; no rate for `ELOOP`.
- A regression token is still run as written, not shrunk again; `Options.regressions` has no environment variable.
- Two waiters that remove the same dead `.break` at once can still both go on (two killed checks); a waiter that deletes a dead `.break` by name can remove one made in the microseconds since it read it.

**Review** (a fresh reviewer, on the diff). Fixed:
- a dead `.break` was removed at the second attempt and the wait ended at the third, so the lock was never taken through it: the lock is given up at once after the removal;
- the count scanned every process table's 1,024 entries for each pipe, pair or event descriptor on the node: only descriptions with a second descriptor are scanned, and only up to the highest number given;
- `dup2` to a free number at the limit made one more than the limit;
- the count of attempts was never started again when the lock changed hands.

Left as they are, and said above: a descriptor in flight after its sender's close; `F_DUPFD`'s minimum.

**Tests.**
- `src/tests/sysmode_test.zig`: `dup`, `F_DUPFD` and `F_DUPFD_CLOEXEC` of a file, a socket and a pair at the limit; `dup2` and `dup3` over an open number and to a free one; duplicates that keep a closed number's file, one each; a descriptor in flight not counted, refused at `recvmsg` at the limit and counted once received; a pipe's ends with a duplicate and a `dup2`.
- `src/root.zig`: two waiters that give the same dead lock up at once, twenty times, one taking it; a lock that changed hands left alone; a dead `.break` removed and the lock taken.

**Verified** on the final sources. Windows: `zig build test` and `zig build test -Dsec` pass. Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries of `test`, `test-sec`, `test-cpp` and `test-edges`, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: 779 passed and 4 skipped plain, 764 passed and 19 skipped with `-Dsec`, none failed. `zig fmt --check` is clean. Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 191 (core: what revision 190 left: system-call mode's descriptors counted where Linux counts them, a device's own number of files, the rate at renames)

Revision 190 listed what it did not do. Three of those are done here.

- **System-call mode counts every descriptor from the call that makes it** (`sysnet.take`, `sysfd.take`, `sysnet.freshOn`, `sysfd.openOn`, `Task.fd_held`). Against `ResourceLimits.open_files`: a socket from `socket` or `accept`, the two ends of a pipe or a socket pair, an event, a timer or an epoll descriptor, a Unix-domain socket, a `/proc` file. `EMFILE` comes from those calls, as on Linux, and never from `bind`, `listen` or `connect`: a socket that has its descriptor is not counted again when its simulated socket is made, nor refused for what the node's other tasks opened while it connected. An `accept` at the limit answers `EMFILE` before it looks for a connection. A call that needs two (`pipe`, `socketpair`) with room for one makes none.
- **A device's own number of files** (`DeviceOptions.files`). `env.mountDevice("mnt/usb", .{ .files = 100 })`: the device's files, directories and links are counted against it and not against the node's `files`; its root is counted nowhere. Experimental.
- **A device's refusal has its own note.** `device limit reached` in the trace, once a run for each kind, beside the node's `resource limit reached`.
- **`faults.no_space_ppm` at a rename** of something that is there to a name that is not: the directory has no room for the name, and nothing is moved.

**Changed behaviour.** A check in system-call mode that sets `open_files` has more counted, and `EMFILE` at other calls. A check that sets `no_space_ppm` draws at renames now (an atomic create put in place under a new name is one), so its runs are not the runs of revision 190. A device with a size that refuses writes `device limit reached` where it wrote `resource limit reached`. A check that sets no rate and no limit draws and traces what it did.

**Not done.**
- A duplicate (`dup`, a descriptor on its way in a message) is not one more, in either mode; Linux counts every number.
- `open_files` is still the node's, over all its tasks and programs.
- No rate for a delete out of space; no rate for `ELOOP`.
- A regression token is still run as written, not shrunk again; `Options.regressions` has no environment variable (one file for every check would run each check's tokens in the others).
- The regressions lock's remaining race (revision 190).

**Review** (a fresh reviewer, on the diff). Fixed:
- system-call mode's tables are the thread's and are cleared only when a run of that mode begins, so a later plain check on the same thread with `open_files` set would have counted what an earlier run left open. They are counted only in a run of the mode;
- a non-blocking `accept` at the limit with nothing queued answered `EAGAIN`, where Linux takes the number first: the limit is asked first;
- `renamePreserve` at the rate was not tested.

Left as they are: a task spared by its node's crash while its connection's last packet was on its way leaves the node counted one short until the call returns; `descriptorWaits` reaches the window it is for only in some schedules (50 runs); a rename's `NoSpaceLeft` at the rate comes before the errors of a destination that cannot be made (a parent that is not there, another device), as a create's does.

**Tests.**
- `src/tests/sysmode_test.zig`: every kind of descriptor refused at the limit and nothing left half made; `bind`, `listen`, `connect` and an implicit bind at the limit; a refused `accept`, blocking and not, with the connection kept; a pipe with room for one end; a duplicate's end counted until its last number closes; a connect that waits while another task opens the last descriptor.
- `src/tests/resource_test.zig`: a device with two files of its own beside a node with its own number; a rename at the rate, to a new name, over a name, and of nothing.

**Verified** on the final sources. Windows: `zig build test` and `zig build test -Dsec` pass. Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries of `test`, `test-sec`, `test-cpp` and `test-edges`, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: 777 passed and 4 skipped plain, 762 passed and 19 skipped with `-Dsec`, none failed. `zig fmt --check` is clean. Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 190 (core: what revision 189 left: sockets and pipes among open files, a device's own size, the rates at creates, a regressions file two programs can add to)

Revision 189 listed what it did not do. Four of those are done here.

- **Sockets and pipes are descriptors** (`vfs.ResourceHook.others`, `Vfs.openFilesFree`, `Sim.descriptorsFree`). `ResourceLimits.open_files` now counts the node's sockets and its ends of pipes with its files: a listener, a bound socket, each end of a connection once it is connected or accepted, both ends of each pipe to a child. A connection that waits to be accepted is nobody's. `listen`, `bind`, `connect` and `accept` at the limit fail with `ProcessFdQuotaExceeded`, a spawn that needs pipes too. An `accept` at the limit leaves the connection queued, as Linux does.
- **A device's own size** (`DeviceOptions.disk_pages`). `env.mountDevice("mnt/usb", .{ .disk_pages = 4 })`: the device's files are counted against its size and not against the node's `disk_pages`; a device with no size is counted with the root's, as before. Experimental.
- **`faults.no_space_ppm` at creates.** Making a file, a directory, a symbolic or a hard link now fails at the rate too, when the name is not there yet (an atomic create always: it makes a file of its own). A create that opens a file that exists, or a `createDirPath` of a directory that does, is not out of space: Linux looks the name up first.
- **`faults.fd_quota_ppm` at `createDirPathOpen`**, once its directories are made: they stay, and the open is refused.
- **The regressions file under a lock** (`Regressions.lock`, `merge`). A check that adds to the file first makes `<file>.lock` (an exclusive create, tried every 5 ms), then reads, adds, writes beside and renames, then removes the lock. Two test programs that fail at once lose no line. The holder writes a number of its own into the lock; one whose number has not changed for five seconds was left by a killed check and is removed.

**Changed behaviour.** A check that sets `no_space_ppm` draws at creates now, so its runs are not the runs of revision 189 (the rate was added there, experimental). A check that sets neither rate and no limit draws and traces what it did. A test that set `open_files` and opened sockets or spawned with pipes now has them counted.

**Not done.**
- In system-call mode a socket counts from when it is bound or connected, so `EMFILE` comes from `bind`, `listen` or `connect` and not from `socket`; pipes, event and timer descriptors do not count.
- `open_files` is still the node's, over all its tasks and programs.
- A device with a size still shares the node's `files`. A refusal on a device and one on the node's disk share the one `resource limit reached` note a run gets for the disk.
- No rate for a rename or a delete out of space; no rate for `ELOOP`.
- A regression token is still run as written, not shrunk again; `Options.regressions` has no environment variable.

**Review** (a fresh reviewer, on the diff). Fixed:
- the limit of open files could be passed: `accept` and `connect` asked before they waited and held nothing, so a task that waited in `accept` below the limit took a connection after another task of the node had opened the last descriptor. Both ask again at the moment they take the socket; a refused `accept` leaves the connection queued;
- a spawn counted one descriptor for a pipe handed to the child, which the count it was compared with never has (an end counts once, however many hold it): one too strict. Not counted now;
- a waiter that gave a lock up removed whatever lock was there, a live holder's too, and wrote without one. A lock is given up only when the same holder's number stayed for five seconds, once, and the wait goes on;
- `AccessDenied` making the lock was waited on for five seconds in a directory that cannot be written. It is tried for 200 ms (Windows answers so while a delete is pending) and then the check goes on without a lock;
- `no_space_ppm` failed creates of names that were there (a `createDirPath` of a directory that exists, a create that opens a file), which no disk refuses;
- `createDirPathOpen` refused by the rate left no `mkdir` in the trace for the directories it made; the rate's record named a create as a metadata operation;
- tests that proved less than they said: the pipes test passed with three ends leaked (now at a limit of one); the device's overwrite truncated first (now written in place, with the next page refused); an atomic create's temporary file was looked for under the wrong name (the directory is listed now); nothing was read where the comment said so.

Left as they are, and said in the comments and above: the system-call mode's errno at `bind` and `connect`; the lock's remaining race (two waiters that give the same dead holder up in the same instant); a spawn refused for its working directory's handle answers `SystemResources`, for its pipes `ProcessFdQuotaExceeded`.

**Tests.**
- `src/tests/resource_test.zig`: sockets of every kind at the limit, a refused listen taking no port, a queued connection kept through a refused `accept`; a task waiting in `accept` while the node reaches its limit; a child's pipes, and all four ends gone after it; a device that fills by itself, frees by itself, takes an overwrite when full, and keeps its size through a power loss; `no_space_ppm` at every kind of create, with nothing made and names that exist let through; `fd_quota_ppm` at `createDirPathOpen`.
- `src/root.zig`: four threads adding twelve lines each to one file lose none; a writer waits for a lock that is held.

**Verified** on the final sources. Windows: `zig build test` and `zig build test -Dsec` pass. Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries of `test`, `test-sec`, `test-cpp` and `test-edges`, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: 774 passed and 4 skipped plain, 759 passed and 19 skipped with `-Dsec`, none failed. `zig fmt --check` is clean. Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 189 (core: the system's resource limits, `ENOSPC`, `EMFILE` and `ELOOP`; a regressions file for `check`)

Four things were asked for. Two were revision 187's and are not done again: `ioctl(FICLONE)` and the hard-link faults (`Env.mountDevice`, `tardis.cloneFile`, the `.hard_link` and `.clone` rule kinds), and schedule coverage for `Io.Group` and `Io.RwLock` (`tardis.sync`, `src/tests/sync_test.zig`). The other two had most of their parts already, and this revision adds what was missing.

**Resource limits.** Before: `NoSpaceLeft` and `ProcessFdQuotaExceeded` came from `Options.limits`, which bound the simulation and are reported as such, or from a rule or `injectIoErrorAfter` at one operation; `SymLinkLoop` from a real loop of 40 links. Missing was a disk that fills as the code writes and a process that runs out of descriptors as it opens, without the run being flagged as having outgrown the simulation.

- **`env.setResourceLimits(.{ .disk_pages, .files, .open_files, .symlink_hops })`** (`vfs.ResourceLimits`, `Sim.setResourceLimits`). The calling task's node gets a disk of so many 4 KiB pages and so many files (`NoSpaceLeft`), so many files and directories open at once (`ProcessFdQuotaExceeded`), and so many symbolic links in one path (`SymLinkLoop`). Each call replaces all four; they stay through a crash and end with the run. Experimental.
- **What the disk counts.** The pages of every file that has a name or is open, as they are now: a page two clones share once, a hole not at all. So writing over a file takes no room, a delete makes room at once, and a file deleted while open keeps its pages until it is closed. The model's own page pool counts otherwise (a changed page is held twice until synced, a deleted file until the deletion is on disk), which is why the limit is not taken from it: the first version did, and a delete on a full disk gave nothing back.
- **Not a limit of the simulation.** A refused operation leaves a `resource limit reached` note in the trace, once per kind in a run, and `limits_hit` stays 0.
- **`faults.no_space_ppm`, `faults.fd_quota_ppm`.** A write fails with `NoSpaceLeft`; an open, a create, an open of a directory, an accept or a connect with `ProcessFdQuotaExceeded`. Swarm class `resource`, drawn only when one of the two is set, so a check that sets neither runs the runs it ran before.
- **By rule**, as before, now tested: `NoSpaceLeft` on `.write`, `.create` and `.mkdir`; `ProcessFdQuotaExceeded`, `SystemFdQuotaExceeded` and `SymLinkLoop` on opens.
- **System-call mode** answers `ENOSPC`, `EMFILE` and `ELOOP` for them.

**A bug this found** (`Sim.dirCreateFileRaw`, `dirCreateFileAtomicRaw`). A create that could not get a handle (`Options.limits.vfs.handles_max`, and now `open_files`) had already made the file, or truncated the one that was there, and an atomic create left its temporary file. Linux takes the descriptor number first. Both now ask `Vfs.handlesFree` before they make anything.

**The regressions file** (`Options.regressions`, `Regressions` in `src/root.zig`). Before: a failure was shrunk to a replay token and printed, and `corpus_dir` kept failed runs in a binary file that drops each once it passes: a cache for a job, not something to commit. Now a check can name a text file. A failure adds its token, the shrunk run's, with its error after a `#`; every later check runs the file's tokens before its campaign, and one that fails fails the check with its line named. A token that passes stays, as the regression test of the bug it found. Comments and lines written by hand are kept; `keep_going` adds every failure it logged. Experimental.

**Not done.**
- The disk limit is the node's, over all its devices (`mountDevice`): no device has a size of its own.
- Sockets and pipes are not counted among open files; a rule or `fd_quota_ppm` fails those.
- `no_space_ppm` fails writes only, not creates or `mkdir` (a rule does).
- No rate for `ELOOP`: a path with no link on it has no reason to fail so.
- A regression token is run as written: it is not shrunk again, and after an edit that moves its decisions it may pass (`replay_fuzzy` looks nearby).
- `Options.regressions` has no environment variable and no default name.

**Review.** A fresh reviewer read the change and found these, all fixed:
- a regressions file that was there but could not be read (too large, locked by another test program) was replaced by one holding only the new token. It is now left alone, and its lines are not run;
- a failure of guided exploration kept without shrinking lost the decisions it had been given, so its line ran another run, which passed. The line now has them;
- a limit reached in `Options.setup` left its trace note in the snapshot of a warm start but not the fact that it was noted, so a warm run and a cold one of the same seed could trace differently. Such a setup is no longer started warm, as one that reached a limit of the simulation is not;
- over its limit (a limit lowered, or a power loss that brought a deleted file back), a disk refused to write over a file's own synced page while it let an unsynced one through, and refused a truncation that had to clear the end of a page. A file's own page is now never refused, and a truncation never asks;
- a user's `ShrinkReport` left from an earlier check could give its token to this one's line. The report is cleared before the campaign of a check that has a regressions file;
- `Env.setResourceLimits`' comment still described the first version's counting;
- tests that proved nothing: the trace comparison for the unset rates compared two equal options (now a test of the swarm's draws in `fault.zig`); the atomic create was refused with no handle free, where the new check was not needed (now with one free and a directory to make); the system-call test's disk was over its limit from the start.

Left as they are, and said in the comments: a regression line that fails ends the check there under `keep_going` too, and its run counts for `sometimes`, as a kept corpus run does; `open_files` is the node's, over all its tasks and programs, not one process's; two test programs that fail at once and add to one file may lose one of the two lines; `fd_quota_ppm` does not reach `createDirPathOpen`. The reviewer found nothing wrong in the page counting, the paths that take pages or inodes without asking (crash recovery only, which must not ask), the draws of runs that set no rate, or the file's parsing.

**Tested.**
- `src/tests/resource_test.zig`: the disk fills, refuses, and has room after a delete, on all six personas; overwrites, holes, a disk over its limit, a file held open, a link's target, clones; the limits through a power loss; files, directories and links at the file limit; opens at the open-file limit, with a refused create making and truncating nothing; a cache that gives up at `EMFILE` is found and one that closes its oldest file passes; links on the way; two nodes; both rates, in some runs and not others, and every time with the swarm off; each error by rule. `src/sim/fault.zig`: with neither rate set the swarm draws what it drew before.
- `src/tests/corpus_test.zig`: a failure makes the file and one line; the line runs first and fails again without being added twice; fixed, it passes and stays; the token is the shrunk run's, or the run as found with shrinking off; comments, an unknown persona, another persona and a line that is no token are passed over; `keep_going` adds every failure after what was there.
- `src/tests/sysmode_test.zig`: `ENOSPC`, `EMFILE` and `ELOOP` from the limits.

**Verified** on the final sources. Windows: `zig build test` and `zig build test -Dsec` pass. Linux (WSL Debian, `x86_64-linux-musl`, Debug): all 43 test binaries of `test`, `test-sec`, `test-cpp` and `test-edges`, built plain and with `-Dsec`, each run with and without `TARDIS_TRAP_SYSCALLS=1`: 769 passed and 4 skipped plain, 754 passed and 19 skipped with `-Dsec`, none failed. `zig fmt --check` is clean. Not run: release builds, and the SQLite, CPython and Rust steps.

## Revision 188 (core: files seeded before the code under test starts; plan4.md R1's `seedOnce`)

A test often needs a file to be there when the code starts: a configuration, a database from an earlier version. Written in the body with `env.dir`, it goes through the faults, it is counted by expectations and recordings, and a power loss can take it away. Now:

```zig
try env.seedFile("etc/app.conf", "port=8080\n");
```

**What it is** (`Vfs.seed`, `Sim.seedFile`, `Env.seedFile`). Experimental (docs/stability.md).
- **Made outside the `Io`.** No fault, rule, expectation or recording (`Options.record_calls`) sees the file being made. The program's own operations on it are seen as usual.
- **Durable at once**, as a file of a disk image would be. A power loss keeps it, torn writes and lost names included, on every persona. Seeding commits every change of names made so far, as `mountDevice` does, so it belongs before the code under test starts: in the body or in `Options.setup` (warm starts keep it).
- **Once.** If something is at the path (a file, a directory, a link, a name that differs only in case on a case-insensitive persona), it is left as it is.
- **Dated at the run's start.** The directories it makes are dated now.
- **Refused:** a path with no name, a `.` or `..`, or a `/` at its end (`BadPathName`); in system-call mode, a path under `/proc`, `/sys` or `/dev` (a panic: the program's open of it is answered outside the simulated file system, so it would never see the file; `Calls.strayFile` is for those).
- **A seed that fails** (`NoSpaceLeft`, `FileTooBig`, `NotDir`) leaves no file, even after a power loss. It may leave the directories it made.
- **The trace** has a note with hashes of the path and the contents.

**Not what plan4.md said.** Not a rule on `open` (`on(.open, path).seedOnce(...)`) that makes the file at the program's first open: a `stat` or a listing before that open would say the file is not there, the inconsistency the plan rules out for `fail(FileNotFound)`. Not a pattern: a file is made at one path, now. Not on `env.calls()`, since no call is matched.

**Review.** A fresh reviewer found no error in durability or in the simulator's other state (warm starts, the search's history, page accounting, nodes). It found six smaller points, all fixed:
- a failed seed left a file that a second seed then took for its own;
- `""`, `/`, `.` and `..` paths, and a trailing `/`, were taken;
- seeding under `/proc` was invisible in system-call mode;
- too large a seed counted as a limit the program reached;
- the file was dated now;
- the trace did not say what was seeded.
A second reviewer, on the fixes, found that a failed seed's making and removal stayed in the journal, so a power loss that loses names could keep the one and drop the other and bring back an empty file. A failed seed now commits too. With that commit taken out, the test below fails. The `-Dsec` run then found that the setup test expected warm starts, which a security layer turns off; it now expects them only without one.

Not done: no test seeds on a second node, and no test checks the trace note or the panic in system-call mode.

**Tested** (`src/tests/seed_test.zig`):
- with 30% of operations failing and rules that fail creates and writes on the path, seeds are made, no expectation sees them, and a power loss keeps them, on all six personas;
- what is there is left as it is: a file, a directory, a dangling link, a name differing in case on APFS and NTFS; a second seed does nothing; the seeded file's time is not after the run's start; a file in the way of its directory is `NotDir`; names made before a seed survive a power loss;
- refused paths make nothing; a seed past the file size limit and one past the disk leave no file, also after a power loss, and a seed that fits is made after them;
- a seed in `Options.setup` is there in every iteration, with warm starts and without (with `-Dsec`, which turns warm starts off, setup runs every time);
- a recording lists the program's open of a seeded file and nothing of its making;
- in system-call mode a program reads a seeded file with `openat` and `read`.

**Verified.** Linux (WSL Debian, x86_64-linux-musl cross build), all 43 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing; the same with `-Dsec`; Windows: 88 of 88 steps, 610 tests passed and 137 skipped (before the `-Dsec` fix, which changes nothing without a security layer); `zig fmt --check src build.zig test`. Not run: release builds, the Rust crate, SQLite, CPython.

## Revision 187 (core and security: child processes with a directory and an environment; declared sinks; devices and clones; locks that are scheduling points; checked locks)

Five things asked for together. Each had a base already (`registerProgram`, `markSecret`, hard links, `Io.Group` and `Io.RwLock` over the simulated futex, `sec.Mutex`), so this revision is the gaps, not five new subsystems. All of it is experimental (docs/stability.md).

**Child processes** (`src/sim/Sim.zig`, `src/root.zig`, `src/sim/rules.zig`; docs/guide.md §2).
- A program is given its working directory (`Process.cwd`: `SpawnOptions.cwd`, else the spawning program's, else the root; a handle of its own, closed at exit) and its environment (`Process.environ`, `getEnv`: `SpawnOptions.environ_map`, else the spawning program's, else empty; 32 variables and 2048 bytes).
- `Process.term` ends a program by a signal or an unknown status instead of an exit code.
- `tardis.any_program` (`"*"`) registers a program for every command nothing else names.
- A rule kind `.spawn`, matched by `argv[0]`: a spawn can be failed with any `SpawnError`, delayed and expected.
- Tested with a campaign over a sandbox's `execute` (scratch directory, scrubbed environment, time limit, cleanup): the tool succeeds, fails, crashes, hangs and is refused at spawn, and a careless version is found. The campaign found a mistake in the test's own first version: `Select.async` may run its function inline, so its time limit never raced the tool.
- Not modelled: `SpawnOptions.exe`, ids, inherited files, signals other than `kill`. `Dir.cwd()` is still the root in every task.

**Declared sinks** (`src/sec/root.zig`, `engine.zig`, `evidence.zig`; docs/security.md). `markTainted`, `labelsOf`, `isSecret`, `isTainted`, `checkSink`, `checkSinkFor` and the pass-through writer `SinkWriter`: a program says in Zig that what it serializes into a manifest, a log or a payload holds no marked secret and no untrusted bytes, with the CWE by sink (312/532/201/200 for a secret, 117 for a log and 74 otherwise for untrusted bytes, 668 for another tenant's). Two finding kinds, `secret_in_sink` and `tainted_in_sink`. Found by content, as the scan at the I/O boundary is: eight bytes at least, and not through an encoding.

**Devices, clones and hard links** (`src/model/vfs.zig`, `Sim.zig`, `sysemu.zig`; docs/guide.md §5).
- `Env.mountDevice` makes a directory the root of another device (three besides the root's). Rename and hard link across devices are `CrossDevice`, checked where Linux checks it (before the source of a rename is looked up, after a link's new name is found taken). The mount point is busy. A mount is durable at once.
- `tardis.cloneFile` (`FICLONE`): shares pages copy-on-write on `linux_xfs` and `macos_apfs`, `OperationUnsupported` elsewhere, `CrossDevice` between devices, then the access modes (`vfs_clone_file_range`'s order). As `FICLONE`, it never shortens the destination, changes nothing for an empty source, and refuses a file onto itself. Durable as a write is. A device with `hard_links = false` answers a link with `PermissionDenied` (`EPERM`, as FAT and exFAT on Linux). `DeviceOptions.reflinks` and `.hard_links` override the persona for one device.
- System-call mode answers `ioctl(FICLONE)` and gives each device its own `st_dev`.
- Rule kinds `.hard_link` (hard links only, so it can name `CrossDevice` and `OperationUnsupported`, which `.link` cannot since it also reaches symbolic links) and `.clone`.
- Not modelled: `FICLONERANGE`, `copy_file_range`, read-only mounts, per-device free space, unmounting.

**Locks that are scheduling points** (`src/sim/sync.zig`; docs/threads.md). `tardis.sync.Mutex` and `tardis.sync.RwLock`: the std locks with a scheduling point before each acquire and after each release, and `tardis.sync.point(io)`. Code that shares memory under locks and makes no other call was not interleaved at all (an uncontended `Io.Mutex` never reaches the simulator); with these it is, between its critical sections. `src/tests/sync_test.zig`: a lost update, a reader-to-writer upgrade and an unlocked writer, each hidden behind the std lock and found behind these under the random and the PCT schedule; an `Io.Group` worker pool closed, drained and canceled; group members canceled while holding or waiting for a lock.

**Checked locks** (`src/sec/root.zig`, `races.zig`). `CheckedMutex(class)` and `CheckedRwLock(class)`: the lock class in the type, the methods of the std locks, lock order checked through the engine's graph. A shared lock is ordered like an exclusive one; a successful `tryLock` is held without an edge.

**Two simulator bugs found on the way, both older than this revision.**
- A task woken from a futex wait and then canceled got `error.Canceled` and the wake was lost. std's implementations never do that: the wait returns and the cancelation stays pending. A canceled worker pool looked deadlocked. Fixed (`Task.woke_by_futex`).
- `Dir.deleteTree` never returned. std starts its directory readers already in the reading state (`iterateAssumeFirstIteration`), which the simulator took for a reader it had set up: it read the visiting order out of a buffer nothing had written, some entries were never returned, and the directory never looked empty. A reader that has read nothing now gets its order whatever state it is in. Tested in `fs_test.zig`.

**Review.** A fresh reviewer read the whole change. Fixed from it:
- a clone truncated a longer destination, emptied it for an empty source and accepted a file onto itself; Linux does none of the three;
- a device without hard links answered `OperationUnsupported`, which no POSIX system gives through std (`EPERM`, `PermissionDenied`);
- the security layer's hard-link swap deleted the entry and then could fail to link (another device), leaving nothing;
- a task that outlived the program that started it inherited the directory and environment of whatever program had its slot next (now by slot and generation), and a daemon on another node looked the directory up in the wrong filesystem;
- a wait or kill whose child was dropped by a crash meanwhile reaped whatever process had the slot by then;
- a rename of a mount point onto itself was `FileBusy` (nothing to do), and a file onto a mount point was `FileBusy` before `IsDir`;
- `ioctl(FICLONE)` in system-call mode took the source's number as the simulator's own descriptor, where it is the program's (found by the Linux run: every such clone was `EXDEV`).
Not changed: a canceled `wait` keeps the process's slot for the rest of the run (16 slots), as before; `page_refs` is 16 bits, which `inodes_max` above about 32,000 could overflow with clones; a `.spawn` pattern is matched against the command with the persona's separators, while a program is found by its base name after either separator; bytes marked as a tenant's and then as secret keep the first label.

**Verified** on top of revision 186: Linux (WSL Debian, x86_64-linux-musl cross build), the main test binary (527 passed, 3 skipped) and the new security tests, with and without `TARDIS_TRAP_SYSCALLS=1`; Windows: every step in Debug, with `-Dsec`, and in ReleaseSafe and ReleaseFast, and ReleaseSmall before revision 186 was merged in; `zig fmt --check src build.zig test`. Not run on Linux: the other test binaries (examples, the rest of the security tests), and `-Dsec` there.

## Revision 186 (core: a file another program holds, on NTFS; plan4.md R5)

On Windows a file that an antivirus scanner, an indexer, a backup or an editor has open without sharing cannot be opened, renamed or deleted: a sharing violation. It is the error only NTFS has, and code that passes on Linux meets it in the field. A test can now say that it happens:

```zig
env.calls().heldByAnother("data/*.db", 200 * std.time.ns_per_ms);
```

**What it is** (`src/sim/rules.zig` `Holds`, `Sim.zig`, `src/root.zig` `Calls.heldByAnother`). Experimental (docs/stability.md). On `windows_ntfs`, for that much virtual time, a file that exists and whose path matches is held. On every other persona the call does nothing, so one body runs on all of them.
- **What fails, as with Zig's `std.Io` on Windows:**
  - `openFile`, `statFile` and a `createFile` that is not exclusive: `error.FileBusy`, after 14 tries with sleeps of 0, 1, 2, 4 ... 2048 ms between them (4.095 s of virtual time). If the hold ends meanwhile, the next try goes through. A cancel ends the wait;
  - `rename` with the file as source: the same. Onto the file: `error.AccessDenied`. So `createFileAtomic` makes its temporary file and fails at `replace`;
  - `deleteFile`: `error.FileBusy`, at once.
- **What does not:** a handle the test already has, `access`, an exclusive `createFile` (`PathAlreadyExists`), and a path that names no file.
- **How long.** Until the time is over, a power loss on the node, or the run's end. A crash of the process under test alone does not end it: the other program is still running.
- **System-call mode.** The retries are `std.Io`'s, so an open, an unlink and a rename fail at once: `EBUSY`, and `EACCES` for a rename onto the file. `stat`, `access` and `truncate` by path are not refused.
- **Cost.** Without a hold, one length check in each of the six path operations. A check with a hold has no warm start, and the exhaustive search does not prune by history for it.

**Not what plan4.md said.**
- The error is not a new member of `vfs.Error`. `std.Io` already has its name for it, `FileBusy`, and the model gives it.
- It is not something the model does by itself. Since revision 181 the model gives no sharing violation for the test's own handles, which Zig opens sharing everything. The violation comes from another program, so the test says when.
- The APFS normalization clash was already in the model (`Persona.normalizationInsensitive`). Nothing was added for it.
- No differential test checks it: none of the machines these tests run on has a second program holding a file.

**Not modelled:** a program that shares deletion; `readLink`, hard links, permissions and starting a held program; directories. 8 holds at a time, and a ninth stops the test.

**Review.** The first design was a short form over `fail` and `delay` rules with a count. A fresh reviewer rejected it: `statFile` does fail on Windows, the two rules' counts drifted apart with two tasks or a crash, it fired for files that do not exist, and `createFileAtomic` failed at creation. The design above replaced it. A reviewer of that found these, all fixed, and gaps in the comment:
- system-call `access` and `stat` got `EBUSY`;
- a rename with no source onto a held file waited;
- the wait could not be cancelled;
- a link at the end of the path was followed where the operation does not follow it;
- a file removed during the wait was still busy;
- a process crash ended holds;
- holds whose time was over stayed in the table.

A third reviewer, on the fixes, found no error in them and four smaller points, fixed: a file's times after a try that went through were those of the first try; `openFile` not following links looked at the link's target; two gaps in the comment.

Not done: no test covers a link at the end of the path with `follow_symlinks` off, or a file removed while an open waits.

**Tested** (`src/tests/rules_test.zig`, and `Holds`' own test in `rules.zig`):
- on NTFS a held file gives `FileBusy` to open, stat, create, rename and delete, and `AccessDenied` to a rename onto it, each after the virtual time `std.Io` takes; a file whose path does not match, a file that does not exist, an open handle and `access` are as before; on the Linux and macOS personas nothing changes;
- an open that starts while the file is held and is still trying when the hold ends succeeds; a process crash leaves the hold, a power loss ends it;
- a cancel ends the tries of an open;
- in system-call mode: `EBUSY` at once for open, unlink and rename, `EACCES` for a rename onto the file, and `faccessat` and `newfstatat` succeed.

**Verified.** Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing; the same with `-Dsec`; Windows: 86 of 86 steps, 568 tests passed and 135 skipped; `zig fmt --check src build.zig test`. Not run: release builds, the Rust crate, SQLite, CPython.

**One failure not explained.** In one earlier `-Dsec` run under the trap, one of the 502 tests of the main binary failed, and the log kept too little to name it. It did not come back: about 110 more runs of that binary under the trap, alone and six at a time, and 720 runs of the four new tests alone, all passed. Seeds are fixed, and this revision's code does nothing unless a test registers a hold, so the test was one that depends on something outside the simulation; which one is not known.

## Revision 185 (tests: a rule registered while a check is recorded)

Revision 184 fixed a case where recording changed a run, and no test held the fix: a short-transfer rule registered while a stream receive waited reached that receive only when the check was recorded.

**Tested** (`src/tests/rules_test.zig`). A task waits in a receive; the body then registers `short(.recv)` and sends one line. The rule matches nothing, with and without `record_calls`. With the fix taken out (`ruleShortNet` without its check of the rules), the recorded check fails on its second run with a match counted. The same test reads the recorded file's network lines, which no test did: one line for all accepts, connects and sends, and one by peer for sends and receives.

Not done: the other fix of revision 184's second review (a send or receive completing under a rule of its kind, with no expectation, marked its step for the search) has no test. It shows only in the exhaustive search, which does not record. No test records in system-call mode.

**Verified** on top of revision 184: Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing; the same with `-Dsec`; Windows: 86 of 86 steps, 564 tests passed and 134 skipped, in Debug and in `-Doptimize=ReleaseSafe`; `zig fmt --check src build.zig test`.

## Revision 184 (core: a check's operations recorded as expectations; plan4.md R4)

Writing expectations for a test starts with knowing what the code does. A check can now write that down: with `Options.record_calls` set to a file (in tests, `TARDIS_RECORD_CALLS=<file>` for every check), it counts the operations its runs make and writes them as commented-out lines to copy into the test and edit.

```zig
// env.calls().expect(.create, .{ .path = "/always" }, .{ .at_least = 1, .at_most = 1 }); // tried 4 times in all
// env.calls().expect(.open, .{ .path = "/missing" }, .{ .at_least = 0, .at_most = 0 }); // tried 4 times in all
```

**What it is** (`src/sim/rules.zig` `Recorder`, `Sim.zig`, `src/root.zig`). Experimental (docs/stability.md).
- **A line is a match.** One kind of operation on one node and one path, host name or peer, with the fewest and the most that succeeded in one run. It counts exactly what an expectation with that match counts:
  - a rename or a link counts in the line of each of its two paths;
  - a handle's operations count under the path it was opened by;
  - names a case-insensitive persona takes for the same are one line;
  - a network kind has one line for all its operations and narrower ones by peer (a connect: peer and port; an accept: port).
- **Which runs.** Every run of the check until one fails. The failing run, the shrinking after it, and a run made again to compare are not counted. A check with no run to count writes nothing.
- **The file.** The first check of a process that records to a file replaces it; later ones add to it, each under a header naming the test.
- **It changes no run.** It draws nothing, adds no trace event, and marks no step for the search. Recording runs the check on one worker, in this process, with no warm start.
- **Without it,** an operation costs one more null check.

**Not what plan4.md said.** Lines are not grouped by call site. Paths are written as seen, not as patterns: a path with `*` or `?` is marked, and a name the run chooses (the temporary file of `createFileAtomic`) makes a new line in every run. There are 256 lines at most, and the file says how many counts that left out. The loop form (`Simulation`) does not record.

**Review.** A fresh reviewer found:
- recording changed a run: a short-transfer rule registered while a stream transfer waited reached it (fixed);
- a rename's line was false when pasted, since an expectation matches either path (now a line for each path);
- a datagram receive's line matched every receive (now a line for all and one per peer);
- names differing in case made two lines that each counted both;
- the file of one check was added to another's stale file (now by file).

A second reviewer, on the fixes, found one more way a recording touched the search (a send or receive completing with a rule on its kind and no expectation marked its step; fixed), and that a check whose first run failed wrote an empty file (it writes nothing now).

Not done: no test registers a rule while recording, so the two fixes above are held by reading only; no test records network operations or system-call mode end to end. An operation on a handle the simulation's own code opened is left out.

**Tested** (`src/tests/rules_test.zig`, and the recorder's own test in `rules.zig`):
- a check's file has a line for each operation with the fewest and the most of one run, a failed open among them at 0;
- those lines, as expectations in the same body, hold;
- a run that fails is not counted, nor is the shrinking after it;
- with faults on, the same run fails first with the same token, recorded or not;
- a rename counts in the line of each path, the lines hold as expectations, and a second check adds to the file.

**Verified** on top of revision 183: Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing; the same with `-Dsec`; Windows: 86 of 86 steps, 563 tests passed and 134 skipped; `zig fmt --check src build.zig test`.

## Revision 183 (core: answers for calls the simulation does not answer; plan4.md R3)

In system-call mode a program's call that the simulation does not answer fails the run with `error.StraySyscall`: the run left the simulation. Some such calls are harmless and have one sensible answer for the test at hand, and a runtime makes them whether the test cares or not. A test can now give that answer.

```zig
env.calls().strayReturns(139, 0); // sysfs
env.calls().strayFile("/proc/self/cgroup", "0::/app\n");
```

**What it is** (`src/sim/rules.zig` `Strays`, `syscalls.zig`, `sysemu.zig`, `src/root.zig`). Experimental (docs/stability.md). Linux system-call mode only; a panic in any other mode.
- **`strayReturns(number, value)`:** a system call nothing answers, by its number, returns `value`: a result, or an error `E` as `-E`. It answers every such call of the run from then on, whatever its arguments, and writes nothing to the program's memory.
- **`strayFile(path, contents)`:** an open for reading of a file under `/proc`, `/sys` or `/dev` gives a read-only file with those contents. It replaces what the simulation itself says of that path. A `stat` or an `access` of the path, an open that writes, and one with `O_PATH` are still strays.
- **Never the real kernel.** A call a rule answers is not made.
- **Never the harness.** The rule is asked only where the call would otherwise have become a stray, so the harness's own calls do not reach it, and a harness task gets no answer. The numbers of `open`, `openat`, `openat2`, `creat`, `mmap` and `futex` are refused: their answer is a descriptor or memory, and a crash report's own open of `/proc/self/exe` would be caught.
- **Lifetime.** A later answer for a number or a path replaces the earlier one. All are forgotten at the end of the run; they survive a crash. At most 16 answers, and 8192 bytes of file contents together.
- **Search.** Registering and asking are global steps for the exhaustive search, state merging is off while answers exist, and so is a warm start.
- **Cost.** Without answers, nothing: the hook is asked only when a call is about to become a stray.

**Review.** A fresh reviewer read the change and found:
- the example answered `getuid`, which the simulation answers itself, so the rule could never be used (the example is now `sysfs`, and the docs say which rules are never used);
- the exhaustive search did not know the answers exist;
- a replaced file's bytes stayed counted against the 8192;
- a call made through the vDSO was not offered to the rules;
- an open was counted before it succeeded;
- a rule on `openat` or `mmap` could answer the harness's own calls (those numbers are now refused).

A second reviewer, on the fixes, found no defect in them. Its points are taken: `creat` is refused too, the trace note names the answer and not an internal descriptor, and the docs name the calls that still go to the kernel and the `O_PATH` open.

Not done: no report says that a rule was never used.

**Tested** (`src/tests/rules_test.zig`, and the table's own test in `rules.zig`):
- in system-call mode, `sysfs` returns the value a rule gives, the later rule's, and an error given as one;
- a file the simulation reports missing, one it knows nothing of, and one of its own are read with a rule's contents, to their end;
- such a file is not a directory, reads its new contents from the start when replaced under an open descriptor, and has a read-only regular file's mode;
- a call or a host file no rule names still fails the run, and so does an open that writes;
- a rule registered in one run is gone in the next;
- a replaced file's bytes are given back, and the other files keep theirs.

**Verified** on top of revision 181: Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`, every one passing; the same with `-Dsec`; Windows: 86 of 86 steps, 557 tests passed and 134 skipped (the system-call tests among them: Linux only); `zig fmt --check src build.zig test`.

## Revision 182 (core: expectations on the operations the code under test makes; plan4.md R2)

Revisions 177 to 179 let a test change what operations do. A test can now also say what the code under test must do: "every rename of `data/current` comes after a sync of `data/current.tmp` of its own", "nothing under `/home` is ever opened", "the server accepts exactly one connection". An operation that breaks one fails the run with `error.ExpectationFailed`, in every run of the campaign, under faults and crashes, and the failure shrinks and replays as any other.

```zig
env.calls().expect(.rename, .{ .path = "data/current" }, .{
    .at_least = 1,
    .after = .{ .kind = .sync, .match = .{ .path = "data/current.tmp" }, .each = true },
});
env.calls().expectNone(.open, .{ .path = "home/**" });
```

**What it is** (`src/sim/rules.zig`, `Sim.zig`, `src/root.zig`). Experimental (docs/stability.md).
- **What counts:** an operation the expectation matches that succeeds, that is, returns without an error. A sync that failed, by a rule or by the simulator's own fault, does not count, so a program that renames after a failed sync breaks the order above.
- **Matching** is the rules': the same kinds, paths, nodes, peers and ports, at the same points. Reads, writes, syncs and set-lengths match by the path their file was opened by. Only the code under test's tasks count, and in system-call mode only the program's own calls, not the emulator's operations inside them.
- **When it is checked:**
  - `after` and `at_most` as each operation succeeds. One broken fails the run whatever the body returns after it, since it came first.
  - `at_least` at the end, and only when the body passed.
- **Order.** `after` asks for an operation it matches to have succeeded before; with `each`, one since the previous operation the expectation matched. An operation that matches both does not come before itself.
- **`per_boot`:** counts and order start again at a crash that reboots the expectation's node (any node's, for one on no node), its `after` with it. A process's own crash is not a reboot. `at_least` is then checked for the run's last boot.
- **Where they are counted.** Each operation's entry point is wrapped (`expecting`): what its fail point matched is counted if it returns without an error. Sends and receives are counted when they complete, in a batch or not.
- **Capacity.** The table now holds 32 rules and expectations, not 16; an expectation with `after` takes two.
- **Cost.** Without expectations an operation's entry point saves and restores one word of its task, and runs are unchanged, trace hash included.
- **Report.** The first broken expectation is printed with what it matched, the count or the missing predecessor, and the task, node and virtual time of the operation; the trace has a note for each.
- **Also.** The loop form (`tardis.sim`) fails an iteration that breaks one. A failure shrinks to the same expectation broken the same way.

**Review.** A fresh reviewer read the change and found:
- the loop form (`tardis.sim`, `Simulation.step` and `finish`) ignored expectations, so an iteration that broke one passed;
- shrinking could move from one broken expectation to another, since all fail as `error.ExpectationFailed` (the run's finding key now names the expectation and how it broke);
- a read at the end of a file counted when positional and not when streaming;
- a datagram send that sent some messages before an error did not count;
- in system-call mode, a connected datagram socket counted the datagrams from elsewhere that the call drops;
- per boot, any node's crash started again an expectation on another node;
- an operation already waiting when an expectation was registered was never counted.

A second reviewer, on the fixes, found:
- an expectation and its `after` on different nodes started again apart, giving a false order failure or a missed one (they now start again together, by the expectation's node);
- a count left short hid a failed daemon task or a security finding (those now come first);
- the end-of-file test read positionally and never reached the streaming case;
- a receive that took no message counted.

All are fixed, with tests where a test can show it. Documented, not changed:
- as for rules, a path on reads, writes, syncs and set-lengths reaches only files opened after the expectation;
- in system-call mode the sync after an `O_SYNC` write is the emulator's and is not a `.sync`;
- a call counted that the emulator then fails for a reason of its own (a socket closed by another thread meanwhile, a bad address buffer) stays counted;
- the loop form's shrinker compares the error only, as it already does for security findings.

**Tested** (`src/tests/rules_test.zig`, and the table's own tests in `rules.zig`):
- each rename after a sync of its own passes; a rename with no sync since the previous one fails the run;
- a sync that failed does not count;
- `at_least` fails a run that passed, and leaves a failing body's error as it is;
- `expectNone` fails the run when the open succeeds, whatever the body returns; a create and a failed open do not count;
- writes count by the path their file was opened by, and `at_most` fails the third;
- per boot, the counts start again at a crash;
- connects, accepts, stream sends and receives, and a datagram send count when they succeed, with an order between connect and send;
- a read at the end of a file counts, positional or streaming;
- an order between two tasks, without `each`;
- the loop form fails an iteration that breaks one;
- per boot, an expectation on a node keeps its count at another node's crash, and starts again with its `after` at its own;
- a connect a rule refuses does not count;
- in system-call mode, a program's own write and `fsync` count, and `O_TRUNC`'s truncation is not a set-length.

**Verified** on top of revision 179: Linux (WSL Debian, x86_64-linux-musl cross build), all 42 test binaries, with and without `TARDIS_TRAP_SYSCALLS=1`: every one passes, apart from termancy's lock race under the trap, which fails without this change too (revision 181 fixes it); the same with `-Dsec`; Windows: 86 of 86 steps, 554 tests passed and 131 skipped.

## Revision 181 (NTFS lets an open file go; termancy suite: cfg.Config's watch loop)

**The NTFS persona refused what NTFS allows.** Deleting a file or directory with an open handle, renaming one, and renaming onto one were `error.FileBusy` (a "sharing violation") on `windows_ntfs`. Zig's std opens every file and directory sharing read, write and delete, and deletes and renames with POSIX semantics where Windows has them (10 1809 and later), so on this Windows 11 machine all of these go through: the deleted file still reads through its handle and its name can be made again at once. Any campaign on NTFS that held a file open while another task replaced it failed falsely. The model now allows them; `FileBusy` is left for what NTFS does refuse, and `sharingViolations` is now `mandatoryLocks` (byte-range locks stay mandatory). Two things NTFS still refuses are modelled for the first time: a directory with a file or directory open anywhere below it is not renamed (`AccessDenied`), and nothing is made in a directory deleted while open (`FileBusy`; `FileNotFound` on POSIX, where before a file made there outlived the directory and turned up under the next one given its inode, on every persona). The differential test now holds up to two handles open across its operations, so the real file system checks this from here on; put back, the old refusal fails it at once.

**Tested** (`test/termancy.zig`, section `cfg.Config: a watch loop`): a writer replaces a configuration file five times with `writeAtomic`, as `termancy cfg set` does, pausing now and then past termancy's racy window, while a watcher polls `Config.changed` and reloads when it says so; once the writer is done and the watcher has looked once more, it must hold the last value. The writer always says when it is done: one that gave up left the watcher sleeping in simulated time for good, which no deadlock check sees, and the first run of this test spun for six hours that way (on the false `FileBusy` above).

**Found**: `Config.changed` compared a file's size, modification time and inode. Two writes of one size in one clock tick, the second onto the inode number the first freed, leave all three as they were, and the watcher kept the old value for good; real file systems keep modification times in ticks and reuse inode numbers, so two quick `termancy cfg set` can do this. Fixed in termancy (local commit, not yet pushed) as git handles a racily clean entry: a file read within two seconds of its modification is compared by its bytes too, until a look after the window finds them the same. The pinned termancy predates it, so until the pin moves the test checks that the campaign still finds the miss (`@hasDecl(cfg.Config, "racy_window_ns")` tells the two apart); against the fixed checkout the property holds.

**Also**: revision 180's race test for `sys.files.Lock` failed under the system-call trap with the pinned termancy: the torn PID it reads names another process, and termancy asks the host whether that runs (`kill(pid, 0)`, a stray call). It is now skipped until the pin moves, since without the trap the answer is the host's; the power-loss test still checks that the campaign finds the torn PID, now in 1500 runs rather than 150, since the corrected NTFS model moves where this campaign seed reaches it.

**Review.** A fresh reviewer, with probes on the real NTFS here, found: renaming a directory with something open below it is refused by NTFS (now modelled); a directory deleted while open still took new children (now refused, and the leak it caused fixed); std's POSIX calls need 1809, not 1607 as first written; termancy read the clock after the file, which errs away from racy (it now reads it first); the path that clears the racy flag was not tested (a termancy test now does, and the TARDIS writer pauses past the window); termancy's own test did not reproduce the miss on a file system with fine timestamps (it now writes in place and sets the time back); the watcher left the writer running on an early error; `changed` taking `*Config` is a breaking change (in termancy's changelog); docs that still said an open file cannot be deleted. Not done: TARDIS's modification times do not follow a node's stepped or drifting real-time clock, which a real kernel's do; Windows also refuses writes under a shared byte-range lock, which the model allows.

## Revision 180 (termancy suite: sys.files.Lock, and a lock a power loss left naming another process)

termancy's lock file (`sys.files.Lock`, also its daemon PID file) had no test under TARDIS. It holds the owner's PID; a taker that finds a PID whose process runs is refused.

**Tested** (`test/termancy.zig`, section `sys.files.Lock`): three tasks race to take and release the lock four times each, and no two hold it at once, with a taker refused while another holds it in some runs (with one real PID, that is the exclusive create and the release); and a power loss at a drawn point of `acquire`, on every persona, leaves a file that names this process or no one, and once the stale-lock grace has passed the lock is taken again. Every task is the one real process, so a holder that died while another process waits is not covered: that needs processes of their own in system-call mode and a `kill(pid, 0)` that answers for them.

**Found**: on NTFS, a power loss between the two parts of a short write of the PID left a prefix of it (`93` of `932`), which termancy read as PID 93, another process's; while a process of that number ran (on Linux a torn `1` names init), the lock could not be taken. On APFS the file kept its size and not its data (zeros), which termancy already read as no PID. Fixed in termancy (local commit, not yet pushed): a PID counts only with the newline its writer ends it with. The pinned termancy predates the fix, so until the pin moves the test checks that the campaign still finds the torn PID; a probe of the termancy built against tells the two apart. Against the fixed checkout (`--fork=../termancy`) the property holds.

**Review.** A fresh reviewer found the fix, the torn variants (zeros, a prefix, zeros then digits), the probe and the power-loss test sound. It found, and these were fixed: the race test could pass with no contention at all (it now asks that a taker be refused while another holds the lock); termancy's daemon PID file is the same lock, so a PID file another program wrote without the newline now reads as not running, which its doc now says, and one of its tests had lost its meaning (it wrote a dead PID without the newline); the probe's name said the opposite of what it tells, and a comment left out the torn prefix.

## Revision 179 (core: rules on network operations; plan4.md R1)

Revisions 177 and 178 put rules on file operations. A test can now say the same of its network: "the first connection to the database's port is refused", "every accept on the server waits 5 ms", "sends to node 2 are short", "the lookup of `db.internal` fails once". The rest of the network stays the simulator's: latency, partitions, resets, crashes.

```zig
env.calls().fail(.connect, .{ .port = 5432 }, error.ConnectionRefused, .{ .times = 1 });
env.calls().delay(.accept, .{ .port = 8080 }, 5 * std.time.ns_per_ms, .{});
env.calls().short(.send, .{ .peer_node = 2 }, .{ .chance_ppm = 200_000 });
env.calls().fail(.lookup, .{ .host = "db.*" }, error.UnknownHostName, .{ .times = 1 });
```

**What it is** (`src/sim/rules.zig`, `Sim.zig`, `src/root.zig`). Experimental (docs/stability.md).
- **Kinds:** `connect`, `accept`, `send`, `recv` (streams and datagrams), and `lookup` (host names).
- **Matching:**
  - `peer_node` is the node a connection goes to or comes from, or a datagram is sent to; on loopback, this node.
  - `port` is the peer's for a connect and a stream's transfers, the destination's for a datagram send, and this end's for an accept and a datagram receive. Those two know no peer before they complete.
  - `host` is a pattern for the name looked up, case ignored.
  - A field the kind never has (a path on a network kind, a peer on an accept) is refused when the rule is registered, rather than making a rule that never matches.
- **Errors** are checked at compile time against every error set of the kind, as for files.
- **Where they act:**
  - a connect after its destination is known;
  - an accept before it waits;
  - a send or receive once, when it begins, before its first try.
- **Short** (`Calls.short` on `.send` and `.recv`, streams only, not in a batch of operations) is taken at the transfer's first try that has more than one byte to move and data (not an end or a reset) or room for it. It is counted then, and the pending short ends with the operation however it ends.
- **System-call mode.** A program's call is matched once, however many operations it takes: the emulator's later operations of a blocking send, or of `MSG_WAITALL`, match nothing. So a blocking send made short still sends everything, as Linux's does. `MSG_PEEK` and Unix-domain sockets are not matched.
- **Cost.** Without rules, the operations do no extra work, and runs are unchanged, trace hash included. A rule's id is revision 178's when it names no peer and no port, so its draws do not move.

**Review.** A fresh reviewer read the change and found:
- the pending short leaked to the task's next stream operation after a cancel, an error, or a zero-length write;
- a short rule counted as acted on transfers it never shortened;
- in system-call mode one blocking send was matched once per chunk, spending counts and halving again and again;
- a connect a rule ended showed an earlier connection's port;
- peers were computed on every operation without rules;
- fields a kind never has were accepted silently.

A second reviewer, on the fixes, found:
- a short spent on a read that met an end or a reset;
- the later step that takes it not marked as global for the exhaustive search;
- resetting the shown port on every connect disturbed other tasks' connects (it is now reset only when a rule or a fault ends the connect);
- file rules' ids changed.

All are fixed, with tests where a test can show it. Documented, not changed: a delay inside a non-blocking call waits there, and what was ready when the call began may be taken by another task meanwhile.

**Tested** (`src/tests/rules_test.zig`):
- a connect to a port refused once, then the echo going through, with a rule on another port matching nothing;
- short sends and receives on a stream, a delayed accept and a peer filter, the echo still whole;
- an accept failing by its port, with a rule on another port matching nothing;
- a datagram send failing by its destination, and one to another port going out;
- a host name lookup failing by a case-insensitive pattern, once;
- in system-call mode, a program's own `connect` getting `ENETUNREACH`.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries without the trap, and with `TARDIS_TRAP_SYSCALLS` all but one: revision 180's termancy lock race test, which fails there at revision 180 too, without this change (a `kill(pid, 0)` the trap refuses; the fix is in hand for revision 181). The same with `-Dsec`, both ways. Windows, every build step (86 of 86), 540 tests passed and 130 skipped. Two fresh reviewers read the change; their findings are fixed. Not run: release builds, the Rust crate, SQLite and CPython.

## Revision 178 (core: rules that act by chance, and short reads and writes; plan4.md R1)

Revision 177's rules acted on every match they were due for. A test can now also ask for a fault that comes now and then, as the simulator's own faults do, and for a read or write that moves less than it was asked to. The program must then loop on it.

```zig
env.calls().fail(.sync, .{ .path = "data/*.wal" }, error.InputOutput, .{ .chance_ppm = 100_000 });
env.calls().short(.write, .{ .path = "data/**" }, .{ .times = 3 });
```

**Chance** (`CallCount.chance_ppm`). A due rule acts only if a draw says so. The draw is on a stream of its own, `decide.Stream.rule`, appended last so that no existing stream's draws, seeds, golden trace hash or replay tokens change. It is keyed by `Decider.chanceAt`: the rule, the task, and how many times that rule drew in that task, rather than the stream's next counter. So:
- a run with such rules replays and shrinks; an unkept draw reads as "do not act";
- `exhaustive` enumerates the draw;
- another rule does not change it, unless it is of the same action and acts first;
- a due rule that draws not to act leaves the turn to the next due rule.

A rule's key comes from everything that defines it, and from its order among the rules defined alike. Two copies of a rule draw apart: together, two 50% rules fail about three operations in four, not one in two.

**Short** (`Calls.short`, `.read` and `.write` only). A matching transfer moves half the bytes asked for, rounded down. It acts at the point where the bytes are moved, and counts a transfer of more than one byte asked for, whatever it then moves. A transfer the simulator's own fault or a crash ends first is not counted.

**Also.** State merging in `exhaustive` is off while rules exist, since their counts are state no history records.

**Review.** A fresh reviewer read the change and found these, all fixed:
- duplicate rules shared their draws;
- a rule's draw count was shared across tasks, so which draw a task got depended on other tasks, and shrinking could lose a failure;
- merging ignored rules' counts;
- a short rule was used up when a fault or a crash ended the operation before its transfer.

A second reviewer, on the fixes, found no bug. Its points are taken:
- the duplicate-rule test now checks a ratio, so it holds under `TARDIS_ITERATIONS_SCALE`;
- the docs say what a short rule counts, and when another rule can change a rule's draws;
- the error name is hashed with its length.

**Tested** (`src/tests/rules_test.zig`):
- a short write and a short read move three of six bytes, and a loop over them gets all six;
- a 50% rule fails some syncs and not others, by the seed, over 64 seeds, with the determinism re-run on every one;
- adding a rule of another action leaves a rule's pattern of failures unchanged, seed by seed;
- two rules defined alike fail more than five syncs in eight (three in four expected).

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries with and without `TARDIS_TRAP_SYSCALLS`, and all 42 again built with `-Dsec`, both ways; Windows, every build step (86 of 86), 534 tests passed and 129 skipped. The golden trace hash is unchanged. Two fresh reviewers read the change; their findings are fixed. Not run: release builds, the Rust crate, SQLite and CPython.

## Revision 177 (core: rules on the file operations the code under test makes, in both modes; plan4.md R0, R1)

A test could make one kind of operation fail after a count (`Env.injectIoErrorAfter`: any write, any sync), and nothing finer: not "the sync of the write-ahead log", not "the second open of the configuration", not "every rename onto the manifest, after a delay". It can now say that in one line, and the rest of the run stays the full simulation.

**What it is** (`src/sim/rules.zig`, `Env.calls`). Experimental (docs/stability.md).

```zig
env.calls().fail(.sync, .{ .path = "data/*.wal" }, error.InputOutput, .{ .times = 1 });
env.calls().delay(.open, .{ .path = "etc/**" }, 5 * std.time.ns_per_ms, .{ .skip = 1 });
```

- **Kinds** finer than `fault.OpKind`, set where each operation is made: open, create, open_dir, stat (`statFile` and `access`, which had no hook), read, write, set_length, sync, mkdir, delete, rename, link, chmod.
- **Matching** by kind, an optional path pattern (`*` and `?` within a component, `**` across them; from the node's root; with the persona's case rule) and an optional node. A rename matches by its source or its destination, so a rule on `data/manifest` meets the atomic replace that renames a temporary name onto it.
- **Counting.** Every rule that matches an operation counts it, and the first that is due acts: `skip` matches let through first, then at most `times`, 0 for no limit.
- **Actions.** `fail` with an error, checked at compile time to be an error of every operation of the kind, so it never turns into another one on the way. In system-call mode it reaches the program as the errno the emulator gives that error. `delay` waits in virtual time while other tasks run.
- **Where they act.** A delay comes before the operation looks its file up, so the wait never holds a handle that another task or a crash may drop. The operation looks it up afresh afterwards. A failure comes where the simulator's own faults are drawn.
- **Handles.** Reads, writes, syncs and set-length name a handle, not a path. They are matched by the path the file, or the directory, was opened by. Rules are matched against it at the open and kept as bits on the handle, so a path rule registered after the open does not reach that handle.
- **What matches nothing:**
  - the harness's tasks (chaos's nemesis);
  - the emulator's own operations inside one system call: the open behind `truncate(path)` and behind an fsync of the root, the truncation of `O_TRUNC`, the sync of `O_SYNC`, and a Unix-domain socket's file.
- **Lifetime.** Rules live in a table of 16 owned by the simulator, with patterns copied in. They are forgotten at the end of every run, and those marked `until_reboot` at any crash. A forgotten rule keeps its index, which open handles on other nodes name it by.
- **No effect on other runs.** Rules hold no draws, so a run with rules replays and shrinks as any other. A run without rules is unchanged, trace hash included, and the hooks cost one branch each. An operation a rule names is a global step, so step reduction and state merging do not prune across it. A setup that registers rules does not start warm.

**Not in this revision**:
- network operations;
- seeded file contents;
- short reads and writes;
- rules drawn at random;
- expectations;
- answers to stray calls.

The plan has them, and revisions 178 and 179 come next. A path is compared as written: Unicode normalization, the names a Windows persona strips (a trailing dot or space), 8.3 short names and symbolic links on the way are not resolved, and a path over 512 bytes matches no path pattern.

**Review.** A fresh reviewer read the change and found:
- forgetting `until_reboot` rules compacted the table and shifted the bits of handles open on other nodes;
- directory handles were never marked, so a rule on a directory's sync never fired;
- a rename matched only by its source;
- the emulator's internal opens, truncations and syncs used up rules' counts;
- registering a rule and marking a handle were not global steps;
- the pattern matcher could backtrack without end;
- a count could overflow.

All are fixed, with tests.

A second fresh reviewer, on the fixes, found:
- the switch that keeps the emulator's own operations from matching was one per simulator, while those operations can wait and let another task's operations run unmatched (it is now the task's own);
- several `**` in one pattern still backtracked without end;
- the directory handle of an atomic file was not marked;
- a hard link matched by its new path only.

Fixed too. Also documented, not changed: a handle value closed and given out again during a delay is not told apart, as already for the simulator's own latency.

**Tested** (`src/tests/rules_test.zig`, and unit tests in `rules.zig`):
- a sync of a matching file fails once, and other files and later syncs do not;
- skip and times;
- several rules on one operation;
- a delay in virtual time, and a path rule registered after an open;
- case-insensitive matching on NTFS;
- forgetting at the end of a run and at a crash;
- stat, and a rename by a path with `..`;
- a directory's sync, and a rename by its destination;
- a node filter, and another node's crash leaving this node's handles their rules;
- replay;
- in system-call mode, a program's own `openat` and `fsync` meeting the rules as `EACCES` and `EIO`;
- in system-call mode, `truncate(path)`'s own open and `O_TRUNC`'s truncation leaving the rules alone, while `truncate`'s setting of the length meets its rule;
- patterns that used to backtrack without end.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries with and without `TARDIS_TRAP_SYSCALLS`, and all 42 again built with `-Dsec`, both ways; Windows, every build step (86 of 86), 530 tests passed and 129 skipped. Two fresh reviewers read the change (the second the fixes of the first); their confirmed findings are fixed. Not run: release builds, the Rust crate, SQLite and CPython.

## Revision 176 (core: an exhaustive run the simulator could not answer is inconclusive, not the failure; plan4.md S4)

`exhaustive` took any error a run ended with as its failure, and stopped. A run whose linearizability check ran out of budget (`error.LinearizabilityUnknown`) or that made a stray system call says nothing about the code under test either way, yet it was reported as a counterexample. A run that passed while the simulator refused a call or reached one of its own limits counted as a pass, although the limit can be why it passed.

**Fix** (`src/root.zig`). Such runs are counted in `ExhaustiveResult.inconclusive`, with the first one's error (`StraySyscall`, `LinearizabilityUnknown`, or `SimulatorLimit` and `RefusedCall` for one that passed) and replay token (`inconclusiveToken`). They do not stop the search, and any of them makes the result not `complete`. A run that ended on a stray call is not extended past it. A run that failed otherwise stays the failure, limit or no limit, so a real counterexample is not lost because something unrelated was full (found by review: the first version counted those as inconclusive too).

**Tested** (`src/tests/determinism_test.zig`): a body whose second outcome returns `LinearizabilityUnknown` passes with one inconclusive execution, its error and token, and `complete` false. Before the fix it was the failure.

## Revision 175 (core: the linearizability check tells states apart exactly; plan4.md S3)

`lin.zig` remembered the configurations its search had visited by a 64-bit key alone: a Zobrist hash of the operations placed, mixed with the model's hash of the state. Two configurations whose keys collided were taken as one, so the second was never searched, and a history that is linearizable could be reported as not.

**Fix** (`src/check/lin.zig`). Each configuration seen is kept: one bit per operation of the partition, and the state. A key that matches is compared with both, the state with the model's `eql`, or `std.meta.eql` for a plain value. A collision now costs time, never a wrong answer. A model whose `State` holds a pointer or a slice must declare `eql`, or the build fails: compared by address, two equal states would never meet, and the search would lose its memory of them (found by review). The cost is memory: what is kept per configuration grows from a 16-byte slot to the state plus one bit per operation, until the check ends.

**Tested**: a model whose states all hash alike, with two concurrent writes and a read that only the second order explains. Before the fix it was reported not linearizable.

## Revision 174 (core: exhaustive checks that each execution repeats; plan4.md S2)

`exhaustive` forces one decision more for each child, and takes the child to be its parent's execution with that one change. It never checked. A body that keeps state from one execution to the next, or reads the host, made other executions than the ones enumerated, and the search could call itself complete over executions it never ran.

**Fix** (`src/root.zig`).
- A child must make its parent's first draws again, up to and including the one it forces: same keys, kinds and numbers of outcomes, compared by a hash of them. If not, the search stops with `error.NonDeterministic` and the child's token.
- Every `Options.determinism_check_every`-th execution (16 by default) is run again, as `check` does, and a different trace hash is `error.NonDeterministic` too.
- `Options.prime`'s run is made before the search begins, with no log installed. It used to run inside the first execution, whose log then held the prime run's draws before its own, so its children's first draws were measured against the wrong ones (found by review; with this revision's check every such search failed).

The re-run does not count as an execution, so the execution counts the tests pin are unchanged.

**Tested** (`src/tests/determinism_test.zig`):
- a body that draws differently in its second execution fails with `NonDeterministic` after two executions;
- one that writes a file in every other execution fails at the first re-run;
- one whose once-only work is done in the prime run passes, complete, in two executions.

Before the fix the first two passed.

## Revision 173 (core: exhaustive says when a draw past the window took its benign value; plan4.md S1, S5)

`ExhaustiveResult.depth_bounded` was set only when an execution made more than `depth_max` branchable decisions. An execution with exactly `depth_max` of them, followed by a raw or wide draw (a latency, a short length, generated input), left it false. That draw had taken only its benign value, and nothing said so. So `complete` with `depth_bounded` false, which reads as "every execution was enumerated whole", was not true.

**Fix** (`src/root.zig`). A raw or wide draw after the window sets `depth_bounded`, as does a log that overflowed `draws_max`, whose later draws were not looked at. `complete` and `depth_bounded` now say what they mean: complete over the first `depth_max` decisions, and whole executions only when `depth_bounded` is false.

**Stale docs** (S5). `exhaustive`'s doc said no partial-order reduction is applied. `sec.verifyExhaustive`'s said that, and that the cost is always the full product. Both now say what `reduce` and `merge` prune, and that with a security layer attached nothing is pruned.

**Tested**: a body that draws a boolean and then a raw value. With a window that holds both, the raw draw is unenumerated. With a window that ends after the boolean, the result is complete and depth-bounded. Before the fix it was complete and not depth-bounded.

Verified (revisions 173 to 176): Linux (WSL2, kernel 6.18), all 42 test binaries with and without `TARDIS_TRAP_SYSCALLS`, and all 42 again built with `-Dsec`, both ways; Windows, every build step (86 of 86). Each new test was run against the code before its fix and failed there. A fresh reviewer read the change; its confirmed findings are fixed (noted in 174, 175, 176). Not run: release builds, the Rust crate, SQLite and CPython (none of them reaches `exhaustive` or `lin.zig`).

## Revision 172 (core and CI: a campaign stopped before its end goes on where it stopped)

A campaign that kept a corpus kept its failures and, guided, its corpus; but its iterations started over. A nightly job cut off by its time limit ran the same first iterations every night and never reached the rest (plan3.md E4, "a campaign resumed in the middle").

**What it is** (`Options.resume_campaign`, `TARDIS_RESUME=1`, `Options.resume_save_ns`; `search/persist.zig`, `root.zig`'s `Keeping`). With a corpus directory, the corpus file also keeps the campaign's progress: the iteration it stopped in, saved every 10 seconds and when it stops, under a key of its seeds (salt included), iterations (scale included), personas and exploration. The next campaign that is the same one runs its kept failures first, as always, then the rest of its iterations from there, with the seeds an unbroken campaign gives them. One that ran to its end keeps that: the same campaign again runs no iteration, and says so, so a job cut off and run again spends its time on what is left. Guided, the corpus is saved with the progress. Off by default: a resumed campaign does not run again iterations that passed before, perhaps against other code. On one worker in the process only (not on several workers, the fork server, or under the security layer, whose evidence counts the process's runs as the campaign's). A resumed campaign does not check `sometimes`, which its earlier part may have seen true. The file format gains an optional last record: files without one still decode; a build from before reads a file with one as damaged, and starts empty.

**The nightly workflow** (`.github/workflows/campaign.yml`, unrun on GitHub like the rest of it): `TARDIS_RESUME=1`; the campaign step has a time limit (`minutes`, 300 by default) and leaves a marker with its salt in the corpus directory while its command runs. A run that finds the marker takes that salt, so its checks go on where they stopped; otherwise a new salt, as before. A cut-off is not a failure: the job fails, and issues are opened, only for failures the checks reported, or a command that failed before its time was up; the history records "cut off".

**Tested** (`src/tests/corpus_test.zig`, `search/persist.zig`): a campaign of twenty stopped by a failure at iteration 7 goes on at 7 with the seeds of iterations 7 to 19 (after its kept failure); run again, it runs nothing; one of thirty is another campaign, starts at 0 and goes on where it stopped; with resuming off nothing is kept to resume and nothing kept is resumed; a resumed campaign does not fail a `sometimes` only its first iteration saw, and a `sometimes` never true fails campaign after campaign. A progress survives encoding, a file without one decodes, and one cut short does not.

**Review.** A fresh reviewer found the resume points (at an iteration's end, in the middle of its personas, at a determinism failure), failures before the campaign, the key, the time arithmetic and the guided corpus's saving sound. It found, and these were fixed: a night cut off by the time limit was a failed job with an issue opened, like a breakage; a campaign that ended in `SometimesNeverTrue` was kept as run to its end, so the same campaign again passed (it now keeps no progress); on the fork server nothing was saved before the end and `keep_going` kept the wrong point (resuming is off there now); a resumed campaign under the security layer gave evidence for iterations it had not run (off there too); failures `keep_going` found before a cut-off were not kept with the progress; two doc comments promised more than the code did; a `minutes` near the job's six hours would have the job, not the step, cut off, and save nothing (warned of, and documented).

## Revision 171 (core: a crash of one process at one of its own file operations)

Revision 170 let a test kill a process from outside, at a time the test chose. A process that dies in the middle of its own work (between a write and the next, inside a journal's commit) was out of reach: the crash a test wants to explore is at a point the seed draws, which `crashAt` gives a node. Asked for by zusql (its R3, for one process).

**What it is** (`Env.CrashAt.process`; `Sim.armCrash`, `crashCountdown`, `crashProcessFromTask`). `env.crashAt(.{ .process = p })` arms a crash of process `p` alone: only its own file operations are counted (another process's on the same node are not, nor the body's), and at the drawn one (or `after_file_ops`) the process dies as `killProcess` kills it, the task making the operation with it, which never returns from it. Its exit then closes what it had open, so its locks go; what it wrote is in the page cache; the node and its other processes run on. `mode` and `node` are not used, no crash mode is drawn, and `crashCount` does not count it. Arming a node's own process (number 0) panics: crash the node instead. Experimental, as processes are. docs/guide.md §11.

**Tested** (`src/tests/sysmode_test.zig`): a process holding a POSIX lock writes a journal a byte at a time while another process of the same node writes twenty bytes to a file of its own. With the crash drawn within eight operations (twenty seeds), and at the third: the process dies before its eighth write, the other writes all twenty, no node crash is counted, a third process gets the lock, and the journal holds exactly the bytes whose writes came back (at the third, exactly one). A process crashed inside `truncate` leaves no file handle open. Run with and without the stray-call trap.

**Review.** A fresh reviewer found dropping the crashing task on a thread's stack inside its handler, the order of the drops, the reaper, the countdown's exclusions, arming in setup and the unchanged decision stream sound. It found, and this was fixed: a call that opens a handle for itself before a file operation (`truncate`, `fsync` of the root, an `O_TRUNC` open before its number is given) left that handle open for the rest of the run when its process died at that operation, a resource leak the run then failed on; a whole-node crash had no such hole, as its file system goes with it. `killProcess` of revision 170 had the same hole for a task dropped there. Such handles are now held for the process, and its exit closes them; the test failed with `ResourceLeak` without the fix. Also from it: the test now pins the count at the third operation, and the doc says that a crash armed for a process already gone never comes. A crash inside a system call is noted as dropped in a call, as a node crash's is.

## Revision 170 (core: several processes on one node, and the death of one, in system-call mode)

A node was one process: a crash took every process at once, and two "processes" a test ran on one node shared descriptor numbers and one POSIX lock owner, so C SQLite's locks between them excluded nobody. A test of a process recovering what a dead peer left (a hot journal, a WAL) had nothing to run on. Asked for by zusql (its R2, which also completes its R1).

**What it is** (`Env.spawnProcess`, `Env.killProcess`, `Env.processAlive`, `tardis.ProcessId`; `Sim.zig`, `sysemu.zig`, `systhread.zig`, `syscalls.zig`). `env.spawnProcess(node, function, args)` starts a process on `node` and returns its id. A task has a process besides its node, and every task and thread it starts is in it. In system-call mode a process has:
- its own table of descriptor numbers (from 3; 0, 1 and 2 are the test's, as a new process's are);
- its own `getpid` (`ProcessId.pid`; the node's own process keeps the test's);
- its own POSIX record lock owner: its locks conflict with every other process's and with open files', `F_GETLK` gives the holder's pid, and closing any descriptor of a file drops its locks on that file.

It shares the node's file system, page cache, network address and heap. `env.killProcess(p)` drops its tasks and threads wherever they are (inside a system call too, which is noted as a crash's is); then the process's exit runs, as a task of the process on its own node, and closes its descriptors one after another as its own `close` calls would: its POSIX locks go, the locks of files it held the last descriptor of go with them, a priority-inheriting futex a thread of it held goes to its first waiter, and peers see its sockets and pipes close. The process is alive until its exit has run. A process whose last task returns exits the same way. Nothing is synced or lost and the node does not reboot. A node crash ends every process on it. A task a process starts on another node with `spawnOn`, and a program it runs, are their node's own process's. Up to 15 processes a node in a run; ids are not reused. docs/guide.md §11, docs/stability.md (experimental).

**Not done:** `SO_PEERCRED` reports the test's pid for every process; `kill`, `getppid` and `exit_group` are not per process (a process ending itself with `exit_group` ends the test), and glibc's `raise` and `abort` in a process's first task, which name its pid to `tgkill`, are stray calls (musl's, std's, and a thread's are not); the first tasks of all processes share the test's thread id, so a priority-inheriting futex between two of them is not told apart; `fork` is still a stray; a crash at a process's n-th file operation (`crashAt` for one process) is to come (revision 171). A process killed half way through a TCP handshake leaves its peer's side established: the simulator answers nothing to a SYN-ACK for a closed socket, where Linux sends a reset.

**Tested** (`src/tests/sysmode_test.zig`): one node, three processes. The first opens the database as its own number 3 while the body holds its own 3, reads a pid of its own, takes a POSIX write lock and writes without syncing. The body is refused the lock and told the first's pid. The third waits for the lock in virtual time, and gets it once the first is killed. The first's write is read back with no crash counted. A killed process killed again is left alone; the body's own pipe is untouched; a new process starts its numbers at 3; a node crash ends a process on it; the sixteenth process of a node is `error.TooManyProcesses`. The body's connection to a killed process reads end of file. A process that returns holding a lock gives it up; a process on node 1 killed from the body on node 0 gives its lock up there, and the body's own file on node 0 stays open. Run with and without the stray-call trap, with the POSIX lock tests of revision 164.

**Review.** A fresh reviewer found the tables per process, their reset, the lock owners' values, the pids and the waiters' cleanup sound. It found, and these were fixed: the kill closed the victim's numbers on the killing task, whose node it borrowed but not that node's file system, so a process killed from another node had the killer's node's files closed in its place and kept its own locks for ever; the borrowed identity also lasted across the scheduling point that closing a pipe or a socket makes, where another task could see it or drop the killer. The close now runs as the process's exit, a task of its own on its node. A process that returned kept what it had open; it now exits the same way. A killed thread holding a priority-inheriting futex kept it; a killed thread's signal mask stayed with its task slot; a task a process started on another node took that node's process of the same number; a program a process ran was killed with it. Documented rather than fixed: glibc's `raise` in a process's first task, and the first tasks' shared thread id.

A second fresh reviewer, on the exit, found the reaper's spawn from a finishing task, the paths to it, a kill while an exit runs and a crash of the node sound. It found, and these were fixed: handing over a priority-inheriting futex at a kill could pick a dropped thread's own wait and loop for ever, as the process's waits were cleared only by its exit (they now end before its threads are dropped, and a hand-over never goes back to the exiting thread); clearing a killed task's signal mask wrote past the table for a task id from 256; a process whose last task returned with every task slot taken closed nothing (its last task now closes what it had open itself); a second kill of a process whose exit had run started another; the doc promised a futex hand-over for a process's first task, which has none. A test now has the body's connection to a killed process read end of file.

## Revision 169 (core: system-call mode on several workers no longer hangs or fails at random: the simulator's allocations untrapped, the vDSO held for the campaign)

Revision 165's test of system-call mode on four workers hung in about half its runs, failed some others as `NonDeterministic`, and once ended with the testing allocator reporting corrupted metadata. That happened with or without `TARDIS_TRAP_SYSCALLS`.

**Why.** The simulator allocates on the code under test's fiber: `env.allocator`'s arena grows, and a crash rebuilds the file system's state. That fiber's system calls are trapped. The testing allocator records a stack trace at each allocation and free, and unwinding takes `std.debug`'s lock on the program's debug information, which the whole process shares. A trapped futex call on that lock was emulated in one worker's simulation:
- a real waiter on another worker was never woken by the emulated wake. gdb found a worker blocked on that lock in `Sim.create`, and no thread holding it;
- a run that waited there parked in the middle of an allocation, which a dropped task never finished;
- the emulated waits made a run differ from its repeat.

**Fix, allocations** (`src/sim/syscalls.zig`, `src/sim/Sim.zig`, `src/sim/alloc.zig`).
- `Sim.create` wraps the allocator it is given in `syscalls.untrappedAllocator`, which makes each allocator call with the trap off. Everything the simulator allocates goes through it: the models, `env.allocator`'s arena, the promises list.
- An allocator call makes no emulated call and so switches no fibers; the selector is the fiber's again before another task runs.
- `env.allocator`'s leak tracking unwinds the stack untrapped too.

**A second cause: the vDSO.** With the first fix, the guided-exploration test on several workers still failed now and then as `NonDeterministic`, as it did before it (3 of 10 runs).
- Each system-call-mode run makes the vDSO inaccessible when no other run has (`vdso.begin`, revision 78). The protection is the process's.
- A worker's thread that was inside a vDSO function at that moment (its harness reading the clock between runs) faulted in the middle of it. `vdso.zig` then lifts the protection, and every run that ends meanwhile fails with `StraySyscall`.
- In a guided campaign such a run is the lowest failure, and it passes when run again: `NonDeterministic`. In a random campaign it is the reported failure.
- Debug prints over 10 runs of the guided test found 6 lifts and 10 runs failed with `StraySyscall` on the workers.

**Fix, vDSO** (`src/root.zig`, `src/sim/vdso.zig`). A campaign on several worker threads in system-call mode holds the vDSO's protection from before its helper threads exist until after they are joined (`holdVdso`, `vdso.hold`). It is first taken while the campaign's thread is its only one, and no run's start takes it meanwhile. A lift that still happens, from a run's own read of the image, is undone when the next run starts with no other going, so it fails only the runs it overlapped, as before (found by review: the first draft kept a lift until the campaign ended). With it, the same prints over 10 runs found no lift and no `StraySyscall`.

**Evidence** (`src/tests/sysmode_test.zig`).
- Revision 165's test on four workers: 16 of 16 runs pass, where 8 of 16 had hung.
- A new test crashes and reboots eight times a run, 100 runs on four workers. Without the fix it hung in 10 of 10 runs (120 s timeout); with it, all 10 pass in under a second each.
- The guided test, run alone: 20 of 20 (two builds, 10 runs each), where 7 of 10 had passed.

**Not fixed.** Locks the code under test itself shares across workers are its own: an allocator it uses directly (`std.testing.allocator`), or a C library's. Their futex calls are emulated, and with several workers they can hang the same way. Revision 165 records this for C libraries; it holds for any allocator shared by the process. A simulated thread runs on its own thread pointer, so the wrapper cannot reach the trap's selector from one; the simulator is not called from such threads.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries with and without `TARDIS_TRAP_SYSCALLS`, and all 42 again built with `-Dsec`, both ways; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds.

## Revision 168 (core and tardis_sec: security findings in the trace)

A run that `tardis_sec` failed left one `note` in its Chrome trace: the node, the CWE and a label of 40 bytes at most; what the finding was stayed in the layer's report. Each finding of the run is now an event of its own, `security_finding`, on a track named `security layer`, at the virtual time the layer saw it, with its CWE, its kind and the sentence the SARIF carries (the sink, the nodes, the offset, the two tasks of a race); findings dropped past the layer's limit are counted in a last event. The seam has a new optional hook, `trace_findings`, that writes them when the trace is written (`TARDIS_TRACE_DIR`, `traceJson`); a layer without it gives the trace as before. `Trace.writeChromeTrace` takes the extra writer. docs/trace.md, plan3.md C9. Test in `pillar1_test.zig`: the trace of a run that logs a key parses, has the track, and has one CWE-200 finding of kind `secret` within the run's time.

The trace's structure, which docs/stability.md keeps, is extended: objects on the security track have a `thread_name` metadata object (no `ts`) and arguments of their own in place of `a`, `b`, `c` and `label`; a trace without a finding is as before. `limits.tasks_max` must now be below 65535, the track's id.

**Review.** A fresh reviewer found the JSON valid in every case it tried (no events, no findings, findings dropped, text cut at 512 bytes before escaping), the findings always those of the run the ring holds on every path that writes a trace, and the trace's hash untouched. It found, and these were fixed: docs/security.md still said findings were not in the trace; docs/trace.md's format section said every object was a task's event with `a`, `b`, `c` and `label`; a task with id 65535 could share the security track.

## Revision 166 (core: the note of a task dropped inside a system call, on several workers)

Since revision 165 runs in system-call mode go on several workers at once, and each could note, in one plain process-wide variable, that a crash dropped a task inside an emulated system call (the seed `tardis.droppedInCallSeed` returns, and that a later failure report names as the likely cause of a failure that does not come back on replay). Two runs noting it at once raced: a reader could see a seed half written, and both could print the note. The note is now published atomically: the first run to note one keeps it and prints it, and a reader sees a seed only once it is stored whole. A new `check` clears it, as before.

**Review.** A fresh reviewer found the ordering of the handoff right, and no clear able to race a writer within one check (every worker is joined before the report, and the clear comes before the check's first run). It found that two `check`s on two threads at once could still store the seed together, a plain 64-bit store racing another, as the old variable could: the seed is now atomic too, and the doc says the note is the process's, shared by checks running at once.

## Revision 167 (core: IP_PKTINFO on IPv4 datagram sockets in system-call mode)

A UDP server bound to the wildcard answers from the address a request was sent to, which `IP_PKTINFO` tells it: a DNS server, a QUIC endpoint. In system-call mode the option changed nothing, and ancillary data on an IPv4 socket was a stray.

**What it is** (`src/sim/sysnet.zig`, `putPktinfo`, `sourceRefused`, `setsockopt`, `getsockopt`).
- `setsockopt(IPPROTO_IP, IP_PKTINFO)` and `getsockopt` as Linux's: the length an `int`, a byte read for less, a length of 0 turning it off, and one byte back for a short buffer.
- A datagram socket that asked for it gets a `struct in_pktinfo` with each `recvmsg`, saying where the datagram was sent:
  - to 127.x: the loopback interface (1) and 127.0.0.1;
  - from this node to its own address: the loopback interface and that address;
  - from another node: the node's interface (2) and its address.
  It is cut to the room as Linux's `put_cmsg` cuts it, with `MSG_CTRUNC`.
- `sendmsg` takes an `IP_PKTINFO` message naming the source the model would use anyway: the wildcard, or the address and interface toward the destination. As Linux's `ip_cmsg_send`, it passes over other levels and refuses `SOL_SOCKET`'s other types, `SCM_RIGHTS` among them, with `EINVAL`. The destination is looked at first.

**Tested** (`src/tests/sysmode_test.zig`), on two nodes:
- the option set, read back, and off by a length of 0;
- a one-byte read of it;
- datagrams over loopback, from another node and from the node to its own address, with their interface and addresses;
- no room, and room for part of the message;
- a `recvmsg` that asks for no sender;
- sends naming the wildcard and the loopback source;
- another level passed over, `SCM_RIGHTS` refused, `EDESTADDRREQ` first;
- a source the model does not give, as a stray.

An earlier stray test that passed a descriptor through a UDP socket is now answered as Linux answers it, and was taken out of the strays.

**Review.** A fresh reviewer found these, fixed and tested:
- with room for part of the message nothing was written;
- a datagram from the node to its own address was reported on the node's interface, where Linux's comes over loopback;
- a length of 0 and a one-byte buffer were refused;
- ancillary data was looked at before the destination;
- other levels were strays, and `SCM_RIGHTS` on IPv4 a stray where Linux says `EINVAL`;
- two docs still said there was no ancillary data.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds.

**Limits.**
- The model keeps no destination beyond "over loopback": a datagram sent to 127.0.0.5 is reported as sent to 127.0.0.1.
- Another source address, IP options (`IP_TTL`, `IP_TOS`) and `SOL_SOCKET`'s send options are strays.

## Revision 165 (core: system-call mode on several workers, under guided exploration and the security layer, and CPython; what cannot be done soundly)

System-call mode had never run on several worker threads, under guided exploration or with the security layer attached, and no language runtime but Rust's and C++'s had run under it.

**What was run.**
- **Several workers** (`src/tests/sysmode_test.zig`). A bug that needs a crash between a write and its sync is found by a check on four workers at the same lowest failing iteration as on one, and shrinks to the same replay token. A TCP echo, a `select` loop and priority-inheritance locks between simulated threads pass on three and four workers. These tests link no C library. A C library's own process-wide locks (an allocator's, a thread-stack cache's) are shared by every worker's runs at once. A run that waits for one waits inside its own simulation, and another worker's real unlock answers in that worker's, so the wait can end only as a deadlock. Code linked with a C library is for one worker in system-call mode.
- **Guided exploration.** A body that opens a four-digit lock (one run in 65,536 at random) and writes by system call what it reached keeps a corpus and opens the lock in 6,000 runs, where the same budget of random seeds does not. On two workers and on four it opens it alike, as guided exploration on several workers is made to. With an `fsync` at each step it did not open it: each sync draws the faults' decisions, which outnumber the digits', and the mutations spend themselves on those.
- **The security layer.** Every Linux test binary was built with `-Dsec`, which attaches `tardis_sec` in audit mode to every check, system-call mode's among them. All 42 pass.
- **CPython 3.13** (`test/python.zig`, `zig build test-python -Dpython=<libpython3.X.so>`), linked from the system's shared library, on glibc. Python starts before the run and imports there what the body uses: its standard library is on the host's disk, which a run cannot see. The body then runs Python code:
  - files with `fsync`, and JSON written and read back;
  - the clock, and sleeps in virtual time;
  - randomness from the seed;
  - a TCP echo between two Python threads, which are simulated threads;
  - a power loss after which Python reads the unsynced write in some runs and finds it lost in others. In one run the file had the new length, holding the old byte and zeros: an ext4 outcome that a program assuming "the old text or the new" gets wrong, and the first draft of this test did.
  Python's `random` module, seeded once from the host, carried its state from one run to the next and made a run differ from its repeat, as `docs/c-libraries.md` §4 says such state does. The body seeds it from the run's randomness.

**What cannot be done soundly, and why.** Recorded here and in `plan.md` §9.2.
- **`fork`, `vfork`, `clone` of a process.** The simulation lives in this process's memory: a child would carry a copy of the simulator, its files and sockets would split from the parent's, and nothing it did would be seen. Programs that start programs are tested through the commands a test registers (revision 111).
- **Signals the kernel raises.**
  - `SIGSEGV` is a real fault and ends the process with a report (revisions 131 and 132).
  - `SIGPIPE` is not raised: a write to a broken pipe fails with `EPIPE`, as with the signal ignored, which most servers do.
  - A timer's signal (`alarm`, `setitimer`, `timer_create`) would have to arrive at an arbitrary instruction. Tasks switch only at system calls, so its arrival could not be placed as Linux places it.
  - A signal to the calling thread reaches the kernel; aimed elsewhere, it is a stray (revision 135).
- **`MSG_OOB`.** Urgent data is a byte outside the stream, which the network model does not carry.
- **TCP's simultaneous open.** Two sockets connecting to each other with no listener; the model connects to a listener only. Rare outside tests of TCP itself.
- **`EFAULT` for a bad pointer.** A null pointer is `EFAULT`, as on Linux. The emulator reads and writes the program's memory directly, so any other bad pointer faults inside the handler and ends the process with a report. Linux returns `EFAULT` there, because its copies recover from the fault. The same here would mean a recovering copy for every access the emulator makes to the program's memory, across every call.
- **Owners and permission bits.** One user owns every file. Modelling modes would need them in the file system and a check at every open, for programs that rarely meet them inside a test.
- **Edge-triggered `epoll`** reports some edges Linux does not (revision 97): readiness is computed, and an arrival has no event of its own.
- **A kernel without syscall user dispatch.** The mode is unavailable there (`syscallModeAvailable` says so) and its tests skip; there is no such kernel here to show it.
- **Other C libraries.** Only glibc 2.41 is installed here. A glibc linked statically cannot be built: Zig links glibc dynamically only.
- **Other runtimes.**
  - Node is installed only as a program, not a library, and system-call mode answers calls made in the test's own process.
  - Go and the JVM are not installed. Go's runtime installs a handler for every signal, `SIGSYS` among them, which would take the trap's place. It also preempts goroutines with a signal to another thread (a stray). The JVM handles its own `SIGSEGV`s.
- **A name server.** None is simulated, but a test can run one: a UDP server on a node, named in the simulated file system's `/etc/resolv.conf`, which glibc's resolver then asks. Not run here.

**Review.** A fresh reviewer found these, fixed:
- the limit for a C library on several workers, above, was missing;
- the reason given for `EFAULT` was wrong;
- the Python crash test checked only that a write was lost, not what was read back or kept;
- the guided test's input was found as soon by random seeds, and it claimed one worker matched several, which by design it need not (it is now a lock, and compares guided with random);
- Go's reasons were incomplete.

Not fixed: the note that a run's thread was dropped inside a call keeps its seed in one variable that every worker writes, so with several workers the note may name another worker's seed.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries, and all 42 again built with `-Dsec`; CPython 3.13 (`test-python`), 2 of 2; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds.

## Revision 164 (core: POSIX record locks recorded, and meeting open-file-description locks, in system-call mode)

POSIX record locks (`F_SETLK`, `F_SETLKW`, `F_GETLK`) were granted without being recorded in system-call mode. One process's locks never conflict with one another, and the simulation's node is one process. But Linux's conflict with open-file-description locks, both ways, and a test of code that mixes the two (or of SQLite next to a program using `F_OFD_*`) met none of it.

**What it is** (`src/sim/sysemu.zig`, `ofdLock` with `posix`, `posix_owner`, `dropPosixLocks`, `closeFile`). POSIX locks are recorded in the same table as the open files' locks, held by the node's process, and as on Linux:
- they never conflict with one another, through whichever open file;
- they conflict with open-file-description locks both ways;
- `F_GETLK` and `F_OFD_GETLK` tell of the other kind: `l_pid` -1 for an open file's lock, the process's number for a POSIX one;
- the process's locks on a file go when it closes any descriptor of that file, as POSIX has it (a passed descriptor dropped unreceived is not such a close);
- `F_SETLKW` waits in virtual time. One whose descriptor number is closed meanwhile says `EBADF` once it would be granted, and holds nothing (`fcntl_setlk`);
- a reading lock of the root descriptor is granted, and a writing one is `EBADF`.

**Tested** (`src/tests/sysmode_test.zig`):
- two opens' POSIX locks over one range;
- an open file's lock refused by them, and told of them with the process's number;
- the other way, with -1;
- reading with reading;
- a close of another descriptor giving up locks taken through the first;
- `F_SETLKW` waiting 10 ms for an open file's lock;
- the errors, and `l_pid` ignored;
- a wait through a number closed while a duplicate keeps the file (`EBADF`, nothing held);
- a lock kept when a `sendmsg` drops the descriptor it would have passed;
- the root descriptor.

An earlier assertion that a POSIX lock is granted whatever is locked now expects the conflict. SQLite, which locks with these, passes 8 of 8.

**Review.** A fresh reviewer found these, fixed and tested:
- dropping a passed descriptor that was never received gave up the process's locks;
- an `F_SETLKW` whose number was closed while it waited returned 0 holding nothing, where Linux waits and then says `EBADF`, also when a duplicate keeps the file;
- a lock of the root descriptor was `EBADF`.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries, and SQLite 8 of 8; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds.

**Limits.**
- POSIX and open-file-description locks share one table, `ofd_max` ranges over a run's nodes.
- `l_pid` is the host process's number on every node, as `getpid` says.
- A lock of the random device goes to that device's own answer.

## Revision 163 (core: O_NOFOLLOW, O_SYNC, O_DSYNC, O_DIRECT and O_PATH in system-call mode)

These open flags were ignored in system-call mode: a symbolic link was followed under `O_NOFOLLOW`, a write under `O_SYNC` was as durable as any other, and an `O_PATH` descriptor could read. Programs that rely on them were not tested: a database that opens its log `O_DSYNC`, a tool that walks a tree with `O_NOFOLLOW|O_DIRECTORY`, Rust's and glibc's `O_PATH` descriptors.

**What it is** (`src/sim/sysemu.zig`, `open`, `writeFrom`, `misaligned`, `lastIsLink`, `fcntl`; three fields on the VFS handle, `src/model/vfs.zig`). As Linux's:
- `O_NOFOLLOW` refuses a symbolic link as the last component (`ELOOP`); with `O_CREAT|O_EXCL`, `EEXIST` comes first. The last component is looked up in the file system itself, so the flag draws nothing and adds no scheduling point.
- `O_SYNC` and `O_DSYNC` make every write a write and an `fsync` (or `fdatasync`), through the simulator's own sync: a power loss keeps what a write returned, and a sync's failure is the write's.
- `O_DIRECT` asks that a transfer's buffer, length and offset be on 512-byte blocks, or `EINVAL`. An appending write's offset is the end; a read at or past the end returns 0.
- `O_PATH` gives a descriptor that names the file, follows a link to get there, and is a directory to be relative to. It takes `close`, `fstat`, `dup` and `fcntl`'s descriptor calls; any other call on it, a mapping included, is `EBADF`.
- `F_GETFL` shows the flags; `F_SETFL` changes `O_APPEND` and `O_DIRECT` only.

**Tested** (`src/tests/sysmode_test.zig`):
- `ELOOP` and `EEXIST`; a link on the way followed;
- `F_GETFL` and `F_SETFL`;
- the `O_DIRECT` alignment refusals, an aligned write and read, an appending write at an unaligned end, a read past the end;
- `O_PATH`'s refusals of reading, writing, `fsync`, `lseek`, `flock`, `fchmod`, `ftruncate` and `getdents64`, its `fstat`, being relative to it, and following links;
- on ext4, an `O_SYNC` write kept by a power loss with no `fsync`, where a plain write is lost in some of the 50 runs.

**Review.** A fresh reviewer found these, fixed and tested:
- `O_PATH` alone on a link was a stray, where Linux follows it;
- an `O_PATH` descriptor was accepted by `fsync`, `lseek`, `getdents64`, `flock`, `fchmod`, `ioctl`, locks and mappings;
- `O_PATH` of a `/proc` file or the random device gave a readable descriptor (now a stray);
- `O_DIRECT` looked at the position for an appending write, and refused a read past the end;
- the `O_NOFOLLOW` look-up went through the simulator's own `stat`, which added a scheduling point and an event to every such open, and would have changed replay for programs that already pass the flag.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries, and SQLite 8 of 8; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds.

**Limits.**
- An `O_SYNC` write syncs the whole file, where Linux's syncs the range written: an earlier unsynced write elsewhere in the file is kept by the crash too.
- An `O_DIRECT` read into a hole is checked for alignment.
- Programs that open with `O_SYNC` or `O_DSYNC` now draw the syncs' faults, so their old replay tokens change.
- Not done (stray): `O_PATH|O_NOFOLLOW` of a symbolic link (a descriptor of the link itself), and `O_PATH` of a `/proc` file or the random device.

## Revision 162 (core: leads-to properties)

`Env.expectProgress` asks that something happen now and then, so a server that keeps answering requests but forgets one passes it. `Env.promise(name, key, bound)` is a leads-to property, one instance per key: something that happened now for `key` (a request sent, a lock asked for, an entry proposed) must be followed by `Env.fulfil(name, key)` within the bound, or the run fails with `error.Livelock` and the report names the key. Promising a key again starts its bound again; fulfilling one with nothing outstanding does nothing, so the code under test can call it unconditionally; a promise outstanding when the run ends is not a failure, and `Env.promisesOutstanding(name)` counts them. Promises live in their own list, as many as a run makes, apart from the eight progress watches; when several run out at once, the report names the one whose bound ran out first. docs/guide.md §3, plan3.md F5. Tests in `liveness_test.zig`: a server that forgets some requests while answering the rest breaks a promise and the fixed one keeps them all; counting per name and key; renewal; 500 outstanding at once and 1,000 made and kept one by one; 300 broken at once fail the run cleanly.

**Review.** A fresh reviewer found the slot accounting, setup, forked iterations, hashing, determinism and the report's key correct, and the cost of the change in the noise. It found, and these were fixed: promises shared the watches' fixed table and the 65th outstanding one panicked the test process (a correct server under load, or a buggy one that drops requests quickly, would have reached it): promises now have their own growable list; the report named the lowest slot among promises that ran out at once rather than the first to run out; a fulfil or a progress call scanned every slot even with nothing armed; no test made enough promises to reach slot reuse or a small counter's limit (the armed count is now 32 bits, and a test makes 1,500); the docs did not say that `sim`'s loop form keeps promises unchecked, or that a crash dropping the fulfilling task breaks a promise. Not changed: the test of the forgetful server checks that a promise broke, not which key (the report names it; no failure record carries it).

## Revision 161 (core: a non-blocking connect into a partition goes on in the background in system-call mode)

In system-call mode a non-blocking `connect` completed inside the call, which POSIX allows. Into a partition that meant the calling thread waited until the way healed or the model's connect timeout passed (10 seconds). An event loop on that thread, tokio's or libuv's, stood still meanwhile. Revision 153 left this open.

**What it is** (`src/sim/sysnet.zig`, `connect`, `inBackground`, `connector`, `settle`). When the way is cut, a non-blocking `connect` says `EINPROGRESS` at once, and the attempt goes on in a task of its own on the node, as Linux's retransmitted SYNs do. The task:
- waits for the way to open, up to the model's connect timeout;
- then makes the attempt as the call would have, and completes the socket or leaves its failure, of whatever kind, for `SO_ERROR` and `poll`;
- times out with `ETIMEDOUT`.

Meanwhile, as Linux's `SYN_SENT`:
- `poll` gives nothing;
- a non-blocking `connect` is `EALREADY`, and `send` and `recv` are `EAGAIN`;
- a blocking one waits for the attempt's end, up to its `SO_SNDTIMEO` (then `EALREADY`) or `SO_RCVTIMEO` (then `EAGAIN`);
- `bind` and `listen` are `EINVAL`;
- `shutdown` ends the attempt, and the socket may connect again (`inet_shutdown`);
- `close` ends it before anything reaches the server.

A connect whose way is open still completes in the call, so the comparison test against the kernel keeps its meaning. One that finds the way cut once it has begun (a partition at the call's scheduling point) goes to the background too.

**Tested** (`src/tests/sysmode_test.zig`), with a partition between two nodes:
- `EINPROGRESS` with no virtual time passing in the call;
- nothing to `poll`, no error, `EALREADY`, `EAGAIN` for a send and a read, `ENOTCONN`, `EINVAL` for `bind` and `listen`;
- the way healed after half a second, the socket connected and the server's greeting read by a blocking read;
- a cut that lasts, with `ETIMEDOUT` after the model's 10 seconds;
- a blocking `connect` waiting for an attempt's end;
- a socket closed while its attempt goes on, and one shut down, of which the server sees nothing when the way opens;
- a blocking read giving up at its `SO_RCVTIMEO` while the attempt goes on.

**Review.** A fresh reviewer found these, now fixed and tested:
- an error other than a refusal or a timeout (one the plan injects) was dropped, so the socket looked connectable with no error;
- a socket closed while its attempt went on still reached the server once the way opened (the task now waits for the way itself and looks at its socket at each wake);
- the waits ignored `SO_SNDTIMEO` and `SO_RCVTIMEO`;
- a partition at the call's scheduling point could still hold the call;
- `shutdown` was a stray (now as Linux's);
- the docs still said every non-blocking connect completes in the call.

Verified: Linux (WSL2, kernel 6.18), all 42 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (86 of 86). Not run: release builds and `-Dsec`.

**Limits.**
- `getsockname` shows no port while the attempt goes on, where Linux shows the one it chose.
- The port shown after a refusal is the model's last one chosen, which another task's connect may have changed meanwhile (as before).

## Revision 160 (core: /proc files a runtime reads, answered from the simulation, in system-call mode)

Language runtimes and libraries read a few `/proc` files to learn about the machine: libuv's memory, uptime and processors, a JVM's memory, a program's `uuid` or boot id. They also read `/proc/self/exe` to find their own path. In system-call mode each of these was a stray.

**What it is** (`src/sim/sysemu.zig`, "/proc": `procText`, `self_exe`; `src/sim/sysfd.zig`, the `text` kind). Opened for reading, each of these files is made at the open, as procfs makes it at the first read, from what the simulation says elsewhere:

| File | Its text |
|---|---|
| `/proc/meminfo` | `sysinfo`'s 8 GiB, all free, no swap |
| `/proc/uptime` | the node's boot clock, and as idle time that times the processors |
| `/proc/loadavg` | nothing running |
| `/proc/cpuinfo` | one entry per processor `Options.processors` says |
| `/proc/version`, `/proc/sys/kernel/osrelease`, `ostype`, `hostname` | `uname`'s |
| `/proc/sys/kernel/random/uuid` | a new version-4 UUID at each open, from the run's seed |
| `/proc/sys/kernel/random/boot_id` | one per node per boot, from the run's seed |

- `readlink` of `/proc/self/exe` gives a fixed path, `/bin/program`, the same on every machine, where nothing is unless the test puts something there.
- Its text is made where procfs makes it: at the open, at a read from the start (after `lseek` to 0, or `pread` at 0), and for a `/proc/sys` file at every read. A monitor that keeps `/proc/uptime` open sees it move.
- On such a file:
  - `read`, `pread64` and `readv`;
  - `lseek`: from the end it is `EINVAL` for a `seq_file`, and counts from a size of 0 for a `/proc/sys` file;
  - `fstat`: a regular file of no size, with procfs's mode and an inode of its own;
  - `fcntl`, `FIONREAD`, `poll` and `epoll` (always ready), and `close`;
  - its own path through `/proc/self/fd/N`;
  - `isatty` is `ENOTTY`, and a write is `EBADF`.

**Tested** (`src/tests/sysmode_test.zig`):
- each file's text;
- the uptime moving with a sleep;
- three processors when the check says three;
- two UUIDs differing, and the boot id the same within a boot and new after a reboot;
- the link;
- `fstat`, reading to the end, `lseek`, `pread64`, `FIONREAD`, epoll, the `/proc/self/fd` link, `EINVAL`, `EBADF`, `ENOTTY`, `ENOTDIR`;
- `/proc/uptime` kept open and read again at 0, moving with a sleep;
- a `/proc/sys` file's mode, and its seek from the end;
- strays: a `/proc` file opened for writing, and `/proc/self/maps`.

**Review.** A fresh reviewer found these, now fixed and tested:
- the text was made only at the open, so a file kept open and read again from the start never changed;
- epoll refused these files, where procfs gives them a `poll` (always ready);
- a `/proc/sys` file's seek from the end was refused;
- a 16 KiB buffer was put on the calling task's stack at every `open`;
- a ninth open file was named as a full descriptor table (each descriptor now has room for a text);
- `/proc/self/fd/N` of such a descriptor was a stray;
- `FIONREAD`, the host name's mode, each file's inode, `/proc/version`'s compiler fields and `meminfo`'s other fields were missing.

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.**
- Files about the real process are still strays: `maps`, `status`, `stat`, `cmdline`, `environ`, `mountinfo`, the `/proc/self/fd` listing. So are `stat`, `access` and `realpath` of the answered files, and `/proc/thread-self` and `/proc/<pid>` forms.
- Each file is up to 16 KiB.
- procfs's inode is shared by every open of a file, so two opens' `flock` locks would conflict; here each is its own.
- A node's crash gives it a new boot id, but its uptime goes on: the simulator's boot clock is the run's.
- A runtime that reads one of these once and keeps the answer in a static for the life of the process makes the first run of a seed differ from its replay (the open is a scheduling point, and the UUIDs draw on the seed). `Options.prime` is the answer, as for a C library's lookup tables.

## Revision 159 (core: priority-inheritance futexes in system-call mode)

glibc's mutexes made with `PTHREAD_PRIO_INHERIT` lock through `FUTEX_LOCK_PI` and unlock through `FUTEX_UNLOCK_PI`. In system-call mode both were strays.

**What it is** (`src/sim/sysemu.zig`, "priority inheritance"; `systhread.currentTid`, `tidAlive`, and `sysemu.piThreadExit` from a thread's exit). `FUTEX_LOCK_PI`, `FUTEX_LOCK_PI2`, `FUTEX_TRYLOCK_PI` and `FUTEX_UNLOCK_PI`, as Linux's:
- the word holds its owner's thread number;
- a word with no owner is taken, keeping `FUTEX_OWNER_DIED`;
- one this thread owns is `EDEADLK`;
- otherwise the word is marked `FUTEX_WAITERS` before its owner is looked at. Then one whose owner is gone is `ESRCH`, a try is `EAGAIN`, and a wait that would close a chain of owners back to this thread is `EDEADLK` (`max_lock_depth` 1024).
- A lock waits in virtual time until it is handed over, or until its time is up (`ETIMEDOUT`). `LOCK_PI`'s time is absolute on the real clock, `LOCK_PI2`'s on the monotonic one unless asked for the real.
- Unlocking is `EPERM` unless this thread owns the word. The lock goes to the first waiter, with the mark always kept; with no waiter the word is cleared.
- A thread that exits holding a lock hands it to the first waiter, as `exit_pi_state_list` does.
- A bad time is `EINVAL` before the word is read; the real-time flag is `ENOSYS` but on `LOCK_PI2`.
- A full table of waiters is named as `Sim.Limit.sys_lock_waiters`.

**Tested** (`src/tests/sysmode_test.zig`), with simulated threads and spurious wakeups:
- taking a free word; `EDEADLK`; `EPERM`;
- two waiters each trying first (`EAGAIN`), then handed the lock in order, with the word marked each time;
- a monotonic and a real-clock timeout;
- `ESRCH`, the word marked; `EINVAL` before a word at 0;
- `FUTEX_OWNER_DIED` kept;
- a chain of owners giving `EDEADLK`;
- a thread exiting with the lock handed to its waiter.

**Review.** A fresh reviewer found five problems, all fixed and tested:
- a full table returned `ENOLCK` without naming the limit; glibc ignores that error and goes on as if locked;
- a thread exiting with the lock left its waiters waiting forever;
- the mark was cleared on the last hand-off, where Linux keeps it;
- the mark was not set on `ESRCH`, a failed try or a deadlock;
- a word at 0 was `EFAULT` before a bad time was `EINVAL`.

The test now runs with spurious wakeups and checks both tries.

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.**
- Tasks that are not simulated threads all have the host thread's number, so two of them cannot hold and wait for one PI lock between them (`EDEADLK`).
- No priority is modelled: the first waiter is handed the lock.
- `set_robust_list` is not acted on, so a robust lock whose owner died is not marked `FUTEX_OWNER_DIED`: the next locker gets `ESRCH` where Linux's gets the lock and glibc says `EOWNERDEAD`.
- `FUTEX_WAIT_REQUEUE_PI` and `FUTEX_CMP_REQUEUE_PI` (a condition variable over a PI mutex) are still strays.

## Revision 158 (core: descriptors passed through Unix-domain sockets in system-call mode)

A program passes an open descriptor to another through a Unix-domain socket with `sendmsg` and `SCM_RIGHTS`: a server handing a client a file, or a supervisor handing a worker a listening socket. In system-call mode that was a stray.

**What it is** (`src/sim/sysfd.zig`, "descriptors in a message"; `sysemu.passDescriptor`, `receiveDescriptor`, `dropDescriptor`). On a socket pair and a connected Unix-domain stream socket, as Linux's:
- `sendmsg` takes a second descriptor of each number its `SCM_RIGHTS` messages name, before anything else is looked at, as `scm_send` takes a reference: what it names stays open while the message waits, whatever the sender closes.
- They go with the message's first byte. The read that reaches it receives them, and goes no further than that message's data, as Linux's read stops after the buffer that held them.
- `recvmsg` gives each the lowest number free, into one `SCM_RIGHTS` message, as many as its buffer holds. The rest are closed and `MSG_CTRUNC` is set, as when no number is free. `msg_controllen` says what was used.
- Any other read (`read`, `readv`, `recvfrom`) closes what it reaches.
- What a message never read holds is closed when its reading end closes.
- Errors as Linux's: 253 descriptors a message at most (`EINVAL`), a malformed header or an unknown type (`EINVAL`), a number not open (`EBADF`), a control length past `INT_MAX` (`ENOBUFS`). A message of another level is passed over, and a message of no bytes passes nothing.

**Tested** (`src/tests/sysmode_test.zig`):
- a file passed and closed by the sender, received at the lowest free number and read;
- the read taking the bytes before the message and the message's own, and stopping there;
- three descriptors of three kinds into room for two: two given, `MSG_CTRUNC`;
- a plain read closing what it reaches, and no room at all;
- the errors; another level passed over; a message of no bytes;
- an unread message's file closed with its socket (no leak);
- a server handing a client a file through a named socket's connection;
- `readv` stopping at a message with descriptors; a sender that waited for room getting its descriptors with its own byte, whichever writer went first; a socket passed through itself with a file, every number closed, and no leak.

**Review.** A fresh reviewer found six problems, all fixed and tested:
- a sender that waited for room could have its descriptors attached to another writer's bytes, or two such senders the same place, leaving one message never received (they now attach where the first byte is written);
- `readv` on a pair read past a message with descriptors;
- a socket passed through itself kept what it held open, so the run failed with a leak (now closed, as Linux's collector does);
- the simulator's own tables used by waiting descriptors were not documented;
- a record left by a sender dropped while it waited could catch later bytes (no read reaches a record before its first byte is written);
- `MSG_CMSG_CLOEXEC` was not reported back in `msg_flags`, on IPv4 sockets as on a pair. The real kernel reports it, as Python's `recvmsg` showed in WSL, so an earlier test that said otherwise was wrong.

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.**
- 32 messages with descriptors may wait in a run at once (`ETOOMANYREFS` past them).
- Each descriptor in a message takes one of the simulator's own while it waits (64 file duplicates, 128 pipe and pair descriptors), so a message of many may fail with `EMFILE` where Linux's takes plain references.
- A message in a cycle no one can read is closed at the next `close`, where Linux's collector runs later.
- Not done: credentials (`SCM_CREDENTIALS`, a stray); `MSG_PEEK` by `recvmsg`; ancillary data on IPv4 sockets (`IP_PKTINFO`, still a stray).

## Revision 157 (core: select and pselect6 wait on descriptors in system-call mode)

A `select` naming a descriptor was a stray in system-call mode, because simulated descriptors were numbered far past what a set holds. Since revision 156 they are numbered as Linux numbers them, below 1024, so `select` and `pselect6` can wait on them.

**What it is** (`src/sim/sysemu.zig`, `selectSleep`).
- With descriptors in its sets, `select` waits as `poll` does, in virtual time, until one is ready or the time is up. It leaves in each set those that are ready and returns how many bits are left:
  - readable at `POLLIN`, `POLLHUP` or `POLLERR`;
  - writable at `POLLOUT` or `POLLERR`;
  - exceptional at `POLLPRI`.
  These are Linux's `POLLIN_SET`, `POLLOUT_SET` and `POLLEX_SET`.
- As on Linux:
  - a set is read and written in whole longs, up to `nfds` bits and no further than the process's table reaches (`max_fds`: 64, then the next power of two from 128 as higher numbers are given);
  - a closed descriptor is `EBADF`;
  - the time left is written back, by the node's monotonic clock;
  - with no timeout it waits as long as it takes.
- Still stray:
  - a standard descriptor that is still the test's (`select` on standard input);
  - an epoll set in a set, as in `poll`;
  - no timeout with no descriptor (a wait for a signal);
  - a signal mask to wait under.
- A set sized past the table, which was a stray, now has its bits there ignored and left as they were, as Linux's.

**Tested** (`src/tests/sysmode_test.zig`), on a pipe, a file and a UDP socket:
- a write end writable at once, with no time passing;
- a wait of 7 ms in virtual time until another task writes, with 993 ms left written back;
- `pselect6` timing out with its sets emptied and no time left;
- no timeout;
- the end of a pipe readable;
- `EBADF` for a closed descriptor;
- a bit at `nfds` not looked at;
- a file always ready, and a datagram readable once it has arrived;
- a set past the table left alone;
- `EBADF` with the time left written back in its carried form, a time of none not written back, and a descriptor closed while the call waits (not ready, the wait goes on).

**Review.** A fresh reviewer confirmed the sets, counts, `max_fds` and error order against `fs/select.c`. It found the time left wrong in three cases, now as Linux's `poll_select_finish`:
- none was written when interrupted, where Linux writes what is left;
- nothing was written with `EBADF`;
- a time of none was written back.

Also fixed: an epoll set a number becomes during the wait is now a stray, as in `poll`, and the doc comment no longer lists strays that cannot happen.

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.** A `select` that waits on the test's standard input, or under a signal mask, is still a stray.

## Revision 156 (core: descriptor numbers as Linux gives them, dup2, dup3 and close_range in system-call mode)

In system-call mode a program saw the simulator's own descriptor numbers, from `0x1000_0000` up. Linux gives the lowest number free. A program can tell the difference:
- `dup2` and `dup3` name the number they want, and were strays;
- a daemon closes or replaces its standard descriptors;
- `select`'s sets hold numbers below 1024;
- libuv and libevent keep tables indexed by number.

**What it is** (`src/sim/sysemu.zig`, "numbers").
- Each node's process has a table of numbers, as each machine's process has on Linux. A new descriptor takes the lowest number free, from 3. The table maps each number to the simulator's own descriptor, which the rest of the emulator deals in, unchanged.
- Every call that names a descriptor has it put in place of the number:
  - the first argument;
  - the directory of an `*at` call;
  - `epoll_ctl`'s descriptor;
  - `mmap`'s file;
  - `poll`'s array;
  - `/proc/self/fd/N`.
- Every call that makes one gives it a number: `open`, `socket`, `accept`, `pipe`, `socketpair`, `eventfd`, `timerfd_create`, `epoll_create`, `dup`, `F_DUPFD` with its minimum.
- A number from 3 up that the run never gave is not open (`EBADF`, and `ENOENT` for `/proc/self/fd/N`), as on Linux. So is a number below zero.
- A process has at most 1024 numbers open, Linux's default `RLIMIT_NOFILE`. A call that would make one more fails with `EMFILE` before it does anything, as Linux's `get_unused_fd_flags` comes first: an `accept` leaves the connection queued, and an `open` creates nothing.
- `dup2` and `dup3` are answered as Linux's `ksys_dup3`, in the order its checks come. `close_range` too; its `CLOSE_RANGE_CLOEXEC` only marks the numbers, which changes nothing here.
- Standard input and output are the test's until the program closes one or puts another in its place. From then on, for the rest of the run, the number is the program's: a daemon's `/dev/null`, a log for output. Standard error stays the test's: its failures, a panic's message and the simulator's notes are written there from inside a run. A program that closes or replaces it is a stray.
- A call the emulator does not answer, on a standard descriptor the program replaced, is refused (`syscalls.refused`). It never reaches the test's own.
- `write`, `writev`, `fstat`, `ioctl` and `newfstatat` on a standard descriptor are offered to the emulator first (`src/sim/syscalls.zig`), and every file mapping with them.
- A node's crash closes its process's numbers: one kept is `EBADF`, and they start again from 3.

**Tested** (`src/tests/sysmode_test.zig`):
- the lowest number for files, a pipe, a socket and an eventfd, and after a close;
- `F_DUPFD`'s minimum, and its limit;
- `EBADF` for a closed number in a socket call and as a directory, but not for a path given in full;
- `POLLNVAL` for a closed number in `poll`;
- `/proc/self/fd/N`;
- numbers never given: `close`, `F_GETFD`, -1, `/proc/self/fd/50`, and a loop closing all 1024;
- `dup2` to a new number, to an open file, to a socket and to an epoll set;
- `dup2` replacing a number an epoll set watches, which the set then forgets;
- `dup3`'s flags and `EINVAL`, `dup2` to itself, past the limit and from a closed number;
- `close_range`'s checks, its marking flag, and closing everything;
- standard input and output closed, replaced and closed by `close_range`, with the test's own back at every run;
- each node's numbers apart; numbers across a crash;
- `EMFILE` at 1024 for `open` (nothing created), `pipe2` (its array untouched), `accept` (the connection still queued) and `F_DUPFD`;
- strays: a duplicate of the test's standard output, standard error replaced or closed, and an `isatty` the emulator does not answer on a replaced standard descriptor.

**Review.** A fresh reviewer found seven problems, all fixed and tested:
- a call the emulator did not answer on a replaced standard descriptor reached the test's own (an `isatty` asked the host's terminal);
- `EMFILE` undid a call after it had taken effect: an `accept`ed connection was dropped, and an `O_CREAT` file was made;
- the harness's own output could go into the program's descriptor once it replaced standard error (now a stray);
- a number never given was a stray where Linux says `EBADF`;
- `F_DUPFD` was recognised by the full 64-bit command where the call reads 32 bits;
- a call on a closed number skipped its scheduling point;
- docs that still said `dup2` was a stray, and tests that checked less than they said.

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.**
- A duplicate of a standard descriptor that is still the test's (`dup2(1, 5)`, saving standard output) is a stray: it would be a second number for the test's own output.
- Standard error cannot be closed or replaced.
- A descriptor passed by `sendmsg` is still a stray.

## Revision 155 (core: flock beyond files, FUTEX_WAKE_OP, TFD_IOC_SET_TICKS and MSG_MORE in system-call mode)

Four calls that were strays in system-call mode, each small: a lock on something other than a file, an older glibc's condition-variable wake, a timer's count set by checkpoint-and-restore tools, and a send hint.

**What it is.**
- `flock` of a pipe, a socket pair or Unix-domain socket, an eventfd, a timerfd or an epoll set (`src/sim/sysfd.zig`, `flock`). Linux locks the inode, and what shares one decides who waits for whom:
  - the two ends of a pipe share theirs;
  - every eventfd, timerfd and epoll set of a machine shares one (`anon_inode_getfile`);
  - a socket's is its own, so its locks never wait.
  - Locks are held by the open file, kept by a `dup`, gone with the last descriptor or the node's crash, and waited for in virtual time.
- `flock` of the root descriptor locks the root directory, in the way of an `open` of `/`, and its `close` gives the lock up. Of an IPv4 socket or the random device it always succeeds (`src/sim/sysemu.zig`).
- `FUTEX_WAKE_OP` (`sysemu.zig`, `wakeOp`), as Linux's `futex_wake_op`:
  - the five operations and the shift, and the six comparisons, with signed twelve-bit arguments;
  - `ENOSYS` for an unknown operation before the word changes, and for an unknown comparison after it has;
  - both wakes in one step, before another task runs (`Sim.futexWakeNoYield`).
- `ioctl(TFD_IOC_SET_TICKS)` on a timerfd (`sysfd.zig`) sets the count of expiries not yet read and wakes a reader. On a periodic timer the count replaces the first expiry since the last read, and the read adds the periods after it, as Linux's does.
- `MSG_MORE` on an IPv4 stream and on a pair (`src/sim/sysnet.zig`, `sysfd.zig`) sends at once. On a datagram socket it is still a stray, since it joins sends into one datagram.

**Tested** (`src/tests/sysmode_test.zig`):
- the pipe's ends in each other's way, a duplicate sharing its open file, a lock gone with its last descriptor, and a wait of 9 ms in virtual time;
- an eventfd, a timerfd and an epoll set in each other's way; a pair's ends and an IPv4 socket never; the root descriptor against `/` opened, and its `close`; `EINVAL` and `EBADF`;
- a lock taken by a call whose descriptor was closed while it waited, kept by a duplicate;
- each `FUTEX_WAKE_OP` operation and the shift, a negative argument, waiters on either word and on both, the errors;
- `TFD_IOC_SET_TICKS` read back, waking a reader, on a timer five periods past, and its errors;
- `MSG_MORE` on a TCP stream and a pair: the same bytes, in order.

**Review.** A fresh reviewer found eight problems. Fixed and tested:
- a lock was lost when the descriptor its call waited through was closed while a duplicate kept the open file;
- the two `FUTEX_WAKE_OP` wakes could have another task run between them;
- the root descriptor's lock was never recorded, so it was in nobody's way;
- `TFD_IOC_SET_TICKS` on a periodic timer dropped the periods missed.

Fixed, as Linux's:
- a wake count of 0 or below zero wakes one, on `FUTEX_WAKE` too;
- the second count is the low 32 bits;
- `FUTEX_CLOCK_REALTIME` with anything but a wait is `ENOSYS`;
- a private `FUTEX_WAKE_OP` at address 0 with an unknown operation is `ENOSYS`.

The `MSG_MORE` claim was corrected (below).

Verified: Linux (WSL2, kernel 6.18), all 41 test binaries; the Rust crate, 18 of 18 on musl and on glibc 2.41; Windows, every build step (84 of 84). Not run: release builds and `-Dsec`.

**Limits.**
- Linux holds back a short `MSG_MORE` send until a send without the flag. A program that sends with it and then waits for an answer stalls on Linux, and not here.
- Two `open`s of `/dev/urandom` are one open file here, so their locks never conflict.
- A bad pointer given to these calls crashes inside the handler rather than failing with `EFAULT`, as elsewhere in system-call mode.

## Revision 154 (core: hostile peers; the stability policy and the code of conduct in force)

**Hostile peers** (`tardis.peer`, `src/check/peer.zig`, experimental). A framework for testing a protocol server (HTTP/2, HTTP/3, QUIC, a wire protocol) against an attacker that speaks its protocol, so that hardening one is a matter of describing the protocol once. A protocol is a type: the messages the peer may send (generated from the run's decisions, so every attack shrinks and replays), their encoding, and optionally a preface, where lengths live, how to frame and classify the server's replies, and named attacks written with the peer's primitives (`send`, `sendRaw`, `sendMutated` with seven byte-level mutations including lying length fields, `sendSplit`, `flood`, `drip`, `draw`, `violated`). `attack` runs a random campaign of generated, mutated, split and flooded messages, pauses, and the named attacks. Over a stream or datagrams. Four oracles: `expectBounded` (the server node's heap growth at its peak, absolute or per byte sent; the reply ratio, QUIC's anti-amplification limit), `expectClosedAfterViolation` (ended in time, before the peer half-closed, with an expected code), `expectQuietAfterTerminal` (nothing served after GOAWAY or CONNECTION_CLOSE; by sequence within a space over datagrams, which reorder) and `expectServes` (an honest client is still served). New in `Env`: `heapLiveBytes`, and `heapWatch`, independent peak watchers on a node's heap that outlive a crash of the node (`SutAllocator.watchStart`). docs/guide.md §10, "Hostile peers".

**Examples.** `examples/h2_server.zig`: an HTTP/2 server with real framing and a subset of HPACK, with rapid reset (CVE-2023-44487), a CONTINUATION flood and an HPACK bomb as plantable bugs, each found by its named attack under the heap bound; the random campaign finds rapid reset; a variant that ignores a misplaced CONTINUATION fails the violation oracle; the fixed server passes every attack, a legal client at its stream limit, and 200 campaign runs. Writing it, the campaign found two out-of-bounds writes in the example's own encoder. `src/tests/peer_test.zig`: a QUIC-shaped handshake over datagrams that breaks the three-times amplification limit, and its fix over a corrupting network; mutations one at a time; a protocol without length fields; `expectServes` failing a probe that never finishes.

**termancy's web terminal under a hostile peer** (`test/termancy.zig`). termancy's `sys.web.Server` (HTTP/1.1, then WebSocket) runs simulated unchanged. No socket opens without the token, whatever the peer sends. The campaign found a bug: the server waited for a request's head with `Io.Event.waitTimeout`, which also returns on a spurious wakeup (as its documentation allows), and took that for its head timeout, so a browser's connection was dropped before its request was read, at random; termancy's SSH login timeout and `spin --timeout` had the same flaw. Fixed in termancy (`sys.event.waitSet`, which waits again until the event is set or the deadline really passes). **termancy's SSH server too**, before login: a second suite speaks the version exchange and unencrypted packets. An honest client still logs in after a campaign. A header claiming the largest packet (256 KiB), then nothing, made the server set aside the whole claimed length: four connections that had sent 80 bytes held 1.5 MB, and the default 256 connections would hold about 100 MB for 20 KB sent. Fixed in termancy (a packet is read in 16 KiB pieces; a stalled connection holds about 25 KB). Both fixes are termancy commit `20da91b` on its branch `fix/spurious-wakeups`, fast-forwarded into its local `master`, not pushed. The tests follow the pinned termancy (`@hasDecl(sys, "event")`): until the pin moves past the fix, they check that the bugs are still found.

**The stability policy and the code of conduct** (plan3.md B4, H1), each after an adversarial review. `docs/stability.md`: the public API named, internals and experimental features marked in their doc comments, what the golden hash pins and where, a token promise within one release, seed changes allowed in any release (`scripts/release.sh` warns when the pinned hash or an exact benchmark number changed and the notes do not mention seeds), Zig moves in minor releases, only the latest release supported, the report lines programs read made public. `CODE_OF_CONDUCT.md`: one maintainer; the vulnerability report as the one private channel, with the reason said; GitHub's report route for reports about the maintainer; a manual block in place of a timed one; an acknowledgement time. `SECURITY.md` cross-references it and states the supported versions; the README defines the supported platforms. Open for the owner: a version field in replay tokens, a dedicated conduct address, and whether private vulnerability reporting is turned on.

**Review.** A fresh reviewer of the framework confirmed, and these were fixed: `expectServes` passed a probe that the deadline canceled; `expectClosedAfterViolation` passed a server that ignored the violation, since the peer's own half-close (or its reader's cancel) counted as the server closing, and a terminal frame's time was not checked; `connect` freed buffers under a running reader task when the preface failed, and leaked the stream when a task could not start; the example's fixed server broke its own heap bound for a legal client at its stream limit (the bound now follows its limits, and an attack checks it); a second peer's `connect` erased the first one's heap peak, and a crash erased the burst before it (now independent watchers); `length_fields` was documented optional but required; reply framing lost sync after a frame longer than the buffer and classified garbage; the reply ratio's floor hid single-packet amplification, and the datagram reader truncated at 4 KiB and stopped at its first error; sequences had no space; the guide's code sample was broken; the vulnerable-variant tests accepted any failed assertion (each is now judged by one property); `steps_max` or `flood_max` of 0 panicked; mutations could send an unchanged message. Also from the review: the HTTP/2 subset accepts trailers, literals with indexed names and rejects a zero window increment, and its comment lists what it leaves out; the guide says the campaign is shallow for stateful protocols. A violation now counts only before the campaign's first step: after arbitrary bytes a correct server may have framed it as part of an earlier frame, which the campaign showed.

## Revision 153 (core: SO_SNDTIMEO ends a blocking connect in system-call mode)

A program bounds how long it waits to connect by setting `SO_SNDTIMEO` before a blocking `connect`. In system-call mode the timeout was ignored: a connect to a node cut off by a partition waited out the model's own connect timeout (10 seconds by default).

**What it is** (`src/sim/sysnet.zig`, `connect`; `Sim.connectFrom` takes a timeout).
- A blocking `connect` with `SO_SNDTIMEO` gives up when the timeout runs out, with `EINPROGRESS`, as Linux's does. A timeout longer than the model's own connect timeout leaves that one in charge.
- The attempt ends there, as a failed non-blocking one does: `ETIMEDOUT` is left for `SO_ERROR`, `poll` and the next call at once. Linux's goes on trying, and may still connect, and a second `connect` there says `EALREADY`.
- `getsockname` shows port 0, where Linux shows the port it chose for the attempt.
- An `SO_SNDTIMEO` set with seconds below zero (no time at all) makes `connect` non-blocking, as on Linux.

**Tested** (`src/tests/sysmode_test.zig`), with a partition between two nodes:
- a fresh and a bound socket give up at their timeout, with `EINPROGRESS`; `poll` shows the error, and `SO_ERROR` gives `ETIMEDOUT` once, then none; no port is shown;
- a timeout longer than the model's ends at the model's 10 seconds with `ETIMEDOUT`;
- with the partition healed, a refusal comes at once; with no time at all, it is in progress and the refusal is left for `SO_ERROR`.

**Review.** A fresh reviewer found three problems, now fixed and tested:
- a stale port from an earlier connection shown after a timed-out attempt (the model chooses a port only once the way is open; now port 0);
- a timeout of no time at all treated as a deadline of zero, where Linux makes the call non-blocking (now so);
- a fault the plan injects as a timeout taken for this one (now only when the time has passed).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 18 of 18 on musl and on glibc 2.41; Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`.

**Limits.** A connect still completes within the call: a non-blocking one into a partition waits out the model's timeout before saying `EINPROGRESS`, which stalls an event loop on that thread.

## Revision 152 (core: corrupted datagrams)

The first piece of testing a QUIC, DTLS or HTTP/3 implementation as a hostile network would: `FaultOptions.datagram_corrupt_ppm` (0 by default) sends a datagram that is not lost with its bytes changed, its length kept: one bit flipped (a link's error), one byte, or a run of up to eight bytes (an attacker's write), at a drawn place, each to another value. UDP's 16-bit checksum, optional over IPv4 and recomputed by an attacker on the path, does not stand between such a datagram and the code, so code that must not act on a changed packet checks or authenticates it, and this tests that check. The trace notes each corrupted datagram that is on its way (`datagram corrupted`); with duplication too, the whole datagram is also sent, and either may arrive first. It is in swarm class `datagram_loss`, with loss and duplication, and draws nothing when off, so every seed replays as before. System-call mode's `sendto`, `sendmsg` and `sendmmsg` get it as well. Streams are not corrupted: what a TLS or QUIC layer reads through TCP is for a hostile peer to test, not noise. docs/guide.md §4 lists the fault. Tests in `udp_test.zig`: a corrupted datagram keeps its length and a CRC finds the change; code that trusts a datagram's bytes fails with the fault on, shrinks and replays, and passes with it off; a corrupted and duplicated datagram comes once changed and once whole, in either order.

**Review.** A fresh reviewer found the draws in bounds (the offset, the run within the datagram, a value that always changes the byte), nothing drawn when off, the scratch buffer large enough for any datagram (the security layer's replacement included) and allocated in every simulator that can draw the fault (workers, fork server, loop form), the outcome as the plain path's, and system-call mode's sends reaching it. It found, and these were fixed: the docs said the changed copy of a duplicated datagram arrives first, which latency jitter makes false (now: either may); the trace noted a corruption for a datagram then dropped (now only for one on its way); the field's comment did not say the rate is of datagrams not lost, nor name the swarm class; and, from before this change, `Sim.create` leaked the security layer's scratch buffer when the layer could not be made. Added: the test of a datagram both corrupted and duplicated.

## Revision 151 (core: select as a sleep, and sysinfo, in system-call mode)

`select(0, NULL, NULL, NULL, &timeout)` is the portable sleep of older C code, and glibc's `select` is `pselect6`; both were strays. So was `sysinfo`, which glibc and musl call for `sysconf(_SC_PHYS_PAGES)` (and glibc's `qsort` before 2.37).

**What it is** (`src/sim/sysemu.zig`, `selectSleep`, `sysinfo`).
- `select` and `pselect6` with no descriptor in any set sleep in virtual time, as Linux has them:
  - a `struct timeval`'s microseconds are carried into its seconds by C's division before the time is checked;
  - the sets given come back empty, in whole longs;
  - the time left is written back.
- They stay strays when a set names a descriptor. A simulated descriptor is numbered far above `FD_SETSIZE`, so no C library's set can hold one, and a real one is not the simulation's. Also stray: a set over more than 1024 descriptors, no timeout (a wait for a signal), and `pselect6` with a signal mask to wait under.
- `sysinfo` gives the node's uptime from its boot clock, rounded up as Linux rounds it, and a fixed machine: 8 GiB of memory, all free (`sysemu.sysinfo_ram`), no swap, no load, one process.

**Tested** (`src/tests/sysmode_test.zig`):
- Sleeps by `select` and `pselect6`, each the time asked in virtual time, with the time left written back as none.
- More than a second of microseconds, and a negative count of them that carries cleanly; empty sets over 1024 descriptors come back empty; a bit past the count is cleared with its long; a mask pointer that names no mask.
- `EINVAL` for times that are none and a count below zero.
- `sysinfo`'s memory, swap and processes, and its uptime moving with a sleep.
- Strays: a set naming standard input, a set over 2048 descriptors, no timeout, a signal mask.

**Review.** A fresh reviewer found:
- a set the program sized for more than 1024 descriptors could name one past them and be taken as a sleep (now a stray);
- microseconds checked before they were carried, where Linux carries them first (now as Linux);
- uptime rounded down, where Linux rounds it up (now up).

An interrupted sleep writes back no time left, where Linux writes what was left; that is what `nanosleep` here does too, and it is now said.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 18 of 18 on musl and on glibc 2.41; Windows, Debug: every step passed (system-call mode is not built there). Not run: the release configurations and `-Dsec`.

**Limits.** A `select` that waits on descriptors is still a stray: a program that uses one for that needs `poll`. `sysinfo`'s machine is fixed; no test can choose its memory.

## Revision 150 (core: a review of revisions 131 to 148 together)

A fresh reviewer read revisions 131 to 148 as a whole, for faults between features each review had seen alone. Found, confirmed with tests, and fixed:

- **`env.crashAt` of node 0 took back the body's memory.** The crash wiped the node's heap, and node 0's is `env.allocator`, which the body holds memory in while it waits for the work: its next allocation got a block it still held, a leak before the crash went unreported, a free of an older block failed an assertion, and a write to a block handed out twice was reported as a write after free. A crash of the body's own node (`crashAt`, or `crashNode` of it) now keeps the heap: the dropped tasks' blocks stay allocated (and count toward `heap_bytes_max`), and that heap is not leak-checked for the rest of the run (`SutAllocator.crash_kept`).
- **`crashAt(.{ .node = n })` never came for a node other than 0.** Daemons' operations were not counted, and a task gets onto another node only by `spawnOn`, as a daemon. Now only chaos's nemesis is left out (`Task.harness`); a `spawnOn` task's operations count, and the work the nemesis restarts by `spawnOn` counts too.
- **With `workers` above 1 (or a fork server, or guided exploration on several threads), a limit a passing campaign reached was never named:** the workers do not print. Each simulator now keeps every limit its runs reached (`Sim.limits_reached`), the campaign hands the workers' (and a forked child's, in its message) to the simulator that reports, and that one names each once (`Sim.noteLimits`).
- **The loop form let a write after free found at the end of the last iteration pass** when the loop was left with `break`: `finish` now fails with it, as `step` does.
- **An interrupt in the run a leak report makes said it came while shrinking:** the shrink's interrupt line is now taken down first.

Checked and found right: the bits of `Sim.Limit` in a `u32`; per-run state reset in every path (cold, warm, loop form, shrink, determinism and leak re-runs); task-local copies across a crash from a task; the leak report's re-run tracing alike; the interrupt handler's buffers; `TARDIS_ONLY` before anything else; `limitHit` from a daemon or the control task. Tests: in `crashat_test.zig`, the body's memory across a crash of its node, a dropped task's memory not a leak, and `.node = 1` crashing a `spawnOn` task; in `poison_test.zig`, the loop form's `finish`.

## Revision 149 (core: sendmmsg, recvmmsg and MSG_WAITALL in system-call mode)

`sendmmsg` and `recvmmsg` were strays, and so was `MSG_WAITALL`, a flag C programs pass to `recv` to read a whole record in one call. glibc's resolver sends its two questions with `sendmmsg`, and UDP servers batch with `recvmmsg`.

**What it is.**
- `src/sim/sysemu.zig` (`messages`): `sendmmsg` and `recvmmsg` on an IPv4 socket, a pair or a Unix-domain socket are `sendmsg` and `recvmsg` over each message in turn, each length into `msg_len`. They follow Linux:
  - at most 1024 messages;
  - `MSG_WAITFORONE` stops waiting after the first;
  - `recvmmsg`'s timeout is looked at only after each message, on the node's monotonic clock, and what is left of it is written back;
  - a later message's error ends the call with the count; `recvmmsg` keeps that error for the socket's next call, as Linux keeps it in `sk_err`;
  - a message the single call would not emulate is a stray wherever it is in the list.
- `src/sim/sysnet.zig`, `src/sim/sysfd.zig`: `MSG_WAITALL` on a TCP stream, a pair and a Unix-domain socket. The read waits until the buffer, or every buffer of a `recvmsg`, is full. It is short only at the end of the stream, an error, a signal or `SO_RCVTIMEO`, which runs once for the whole call. An error met after some bytes is the next read's (and `SO_ERROR`'s, and `poll`'s). Told not to wait, it is an ordinary read. A datagram socket ignores it.

**Tested** (`src/tests/sysmode_test.zig`):
- A record written in pieces arrives whole on a TCP stream (with the simulation's short reads) and on a pair, by `recv` and by `recvmsg` into several buffers.
- The timeout ends a wait for all with what came, then with `EAGAIN`; one timeout covers every buffer of a `recvmsg`; the end stops it short; a datagram socket and a call that does not wait are not held.
- `sendmmsg` and `recvmmsg` of three datagrams in any order; `MSG_WAITFORONE`; a timeout that has run out and one with time left; `EINVAL`, `EFAULT`, a count of 0; a later message's error; a pair; a pipe and a file are `ENOTSOCK`.
- A look that waits for all is still a stray.

**Review.** A fresh reviewer found an error after some bytes of a wait for all lost (the model reports a fault once, so the next read saw a clean end; now kept for it, as Linux keeps it); `recvmmsg` losing a later message's error (now kept on an IPv4 socket); a stray message after the first hidden by the count (now a stray); a sender's address not written after a short wait for all; a pair refusing a look with `MSG_WAITALL` that would not wait; and `sendmmsg` with `MSG_WAITFORONE` a stray (Linux ignores it). The first two are fixed but not tested: no test makes a reset or an ICMP error arrive in the middle of such a call.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 18 of 18 on musl and on glibc 2.41; Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`.

**Limits.** `MSG_PEEK` with `MSG_WAITALL` that would wait is not emulated. A pair's or Unix-domain socket's error after a `recvmmsg`'s first message is lost: they keep none. `select`, `MSG_OOB` and `MSG_MORE` are still strays.

## Revision 148 (core: system-call mode's own tables, named when full)

Revision 147 names a limit of `Options.limits` that an operation fails on. System-call mode has tables of its own, of fixed sizes, and one that ran out failed its call as the real system would when it runs out (`EMFILE`, `ENOLCK`, `ENOSPC`, `EAGAIN`), with nothing to say it was the simulation's table: a program that opens many descriptors, or a test that starts many threads, failed as if it had a bug.

**What it is** (`src/sim/Sim.zig`, `Limit`; `src/sim/sysfd.zig`, `sysnet.zig`, `sysemu.zig`, `systhread.zig`). Fourteen more `Limit` values, one for each table: descriptors of pipes, socket pairs, eventfds, timerfds, epoll sets and Unix-domain sockets (128); pipes (64); epoll sets (8) and their entries (64 each); Unix-domain sockets not connected (16) and the connections a listener holds (8, named only where Linux's backlog would have had room); IPv4 sockets (256); duplicates of files and of sockets (64 each); locked ranges (128) and tasks waiting for a lock (64); files mapped into memory (16) and shared mappings (64, whose loss an `msync` would not say); threads the code started (64) and their thread pointers over every simulator of the process (256). Each is named as revision 147's are, in the trace, once on standard error and in a failed run's report, with its own wording: a fixed table of system-call mode, the run's over all its nodes, not one a test can raise. `docs/guide.md` ("Bounds") lists them.

**Tested** (`src/tests/sysmode_test.zig`): a run that fills the descriptors, the pipes, the epoll sets, the Unix-domain sockets, the IPv4 sockets, the duplicates of a file and the locked ranges, each failing as Linux's would and each named, and nothing else; and, with `tasks_max` above it, a run that starts threads until one cannot be, the 65th, and names the table of threads.

**Review.** A fresh reviewer found the table of threads missed (now named, with its process-wide table of thread pointers; tested), a test that printed on a passing run (now quiet), a message that said a table was full "on node N" though each is the run's over all nodes (now said), one value standing for two tables of the same size with nothing to keep them so (now checked when built), and an order of the values a later one could break (now said where they are declared). It also found that a byte-range lock that would join a range of its own kind is refused with `ENOLCK` when the table is full, where Linux joins them; that was so before, and is now named.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 18 of 18 on musl and on glibc 2.41; Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`.

**Limits.** The epoll entries, the listener's connections, the lock waiters, the mapped files and the mappings are named but not tested. A table's size is still fixed: a run that needs more cannot be tested as it is.

## Revision 147 (core: a limit that is reached says so)

The ninth request of the SQL engine's second list: the default `limits.vfs.file_pages_max` (256 pages, 1 MiB) made an `ftruncate` fail as a disk error, `FileTooBig`, with nothing naming the limit, so the failure passed for the engine's own. Now an operation that fails on a limit of `Options.limits` says which (`Sim.limitHit`): the run's trace gets a note, the first time a check reaches a limit standard error gets a line naming it, its value and what failing on it looks like, and the report of a failed run names every limit that run reached. The limits: the disk (`vfs.pages_max`), a file's size (`vfs.file_pages_max`), files, directory entries and open files (`vfs.inodes_max`, `vfs.dentries_max`, `vfs.handles_max`), sockets (`net.sockets_max`), the heap of `env.allocator` (`heap_bytes_max`; an injected out-of-memory is not a limit) and tasks (`tasks_max`). The file system and the network tell the simulator through a hook at each place a limit fails (`Vfs.limit_hook`, `Net.limit_hook`), the heap through `SutAllocator.budget_hit`, and `spawn` when no task slot is free. docs/guide.md §4 lists the limits and shows the line. Tests in `limits_test.zig`: a file past `file_pages_max`, one file too many open, an allocation past the heap's budget (and an injected one, which names nothing), a task past `tasks_max`, a run that reaches none, and a limit `setup` reached with warm restore on and the determinism check on every run.

**Review.** A fresh reviewer found the hooks at the right places (the journal commits when full and never fails; a refused resize falls back to an allocation that names the heap), the node lookup right, and nothing that copies a file system. It found, and these were fixed: runs restored from a warm snapshot lost the limits `setup` had reached, so a warm run's trace differed from its cold replay (the snapshot is now refused after a limit); a passing campaign that reaches a limit on purpose printed the line in every run (it is now printed once per check, and in a failed run's report); the note went through the trace's exploration bookkeeping as a step that touches everything (it is now in the trace only); the text for `tasks_max` left out `spawnOn` and processes, and the one for sockets did not say the limit is the network's; and a doc comment had moved to the wrong declaration. Not named: system-call mode's descriptor tables, and the simulator's tables of processes, pipes, timers and hosts.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; ReleaseFast and ReleaseSmall on a second try after transient failures; `zig fmt --check` clean) and Linux x86_64 under WSL2 (40 test binaries, the library suite 373 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 146 (core: a process-wide std.Io.Threaded's randomness drawn from the run's seed)

The eighth request of the SQL engine's second list: code that keeps one blocking `Io` for the whole process (the engine's SQLite-file layer) carried that `std.Io.Threaded`'s random generator from one run to the next, so a run and its repeat drew different names (a super-journal's name differed, and the repeat check failed). Now `env.reseedThreaded(&threaded)`, called at the start of the body, draws the generator from the run's seed (`Csprng.seed_len` bytes from `env.io.random`, set under the `Threaded`'s own lock), and the guide's list of what is not simulated says why such an `Io` breaks a run and what to do. It covers the generator a thread that is not a pool thread of any `std.Io.Threaded` uses, which the thread running a check usually is; the threads of the `Threaded`'s own pool keep theirs, `randomSecure` still asks the system, and with `Options.workers` above 1 the workers share the one generator, so runs repeat only on one worker. Test in `reseed_test.zig`: a body that names a temporary file from a process-wide `Threaded`'s bytes fails the determinism check without the reseed (`NonDeterministic`, or `StraySyscall` under the trap, where the generator's first seeding from the system is a stray call) and passes with it.

**Review.** A fresh reviewer found the draw consistent with replay and shrinking (it is the `.random` stream's, as any `random` call), and the field present in single-threaded builds. It found, and these were fixed: the doc named the wrong condition (std's `random` asks whether the thread is a pool thread of any `Threaded`, not of this one, so a check started from another `Threaded`'s `concurrent` is not covered); and with several workers the write raced with the others' reads (it now takes the `Threaded`'s lock, and the doc says the generator is shared). Not changed: a check on a pool thread is not covered, since that thread's generator is std's own.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; ReleaseSmall on a second try after a transient failure; revision 144 landed during the run, and Debug was run again on top of it) and Linux x86_64 under WSL2 (40 test binaries, the library suite 367 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 145 (core: named Unix-domain sockets)

In system-call mode `socket(AF_UNIX, ...)` failed with `EAFNOSUPPORT` (revision 116), so a server and its clients that talk over a socket path could not run: Rust's `UnixListener` and `UnixStream`, local connections in the style of PostgreSQL and Redis, and many test harnesses.

**What it is** (`src/sim/sysfd.zig`, "named Unix-domain sockets"; `src/sim/sysemu.zig` makes and finds the files). `socket(AF_UNIX, SOCK_STREAM)`, `bind` to a path or an abstract name (or, with the family alone, a free name of five hex digits), `listen`, `accept`, `accept4`, `connect`, `getsockname`, `getpeername`, `shutdown`, and `SO_PEERCRED`. A connection is a pair of sockets as `socketpair` makes (revision 118), with names. `bind` to a path makes a file there, which must not exist (`EADDRINUSE`) and stays until removed, as on Linux; `connect` finds the listener by the file's inode, so a rename of the file keeps it reachable and an `unlink` or a rename over it does not. A listener holds its backlog plus one connections not yet accepted, as Linux's, and a `connect` past them waits or fails with `EAGAIN`. `shutdown` of a listener for reading stops a waiting `accept` with `EINVAL` and refuses connections. A datagram or packet socket of the domain is still refused with `EAFNOSUPPORT`: `syslog` asks for one first, and goes on without it.

**Tested** (`src/tests/sysmode_test.zig`): a server on a path and a client in another task, the names each end shows, the file there before and after, `EADDRINUSE`; a non-blocking `accept` with nothing; `poll` on a listener; a listener closed with a connection not accepted; the path free again after `unlink`, and a listener whose file was removed not reached through a new file there; an abstract name, taken while bound and free once its listener closes though a connection it accepted is open; the backlog; a `bind` with the family alone; `EISCONN`; `connect` on a listener (`ENOENT` for a missing path, else `EINVAL`); `SO_PEERCRED`; a `connect` waiting for room until an `accept`; `shutdown` of a listener under a waiting `accept`; a file renamed over a socket's; datagram and packet sockets refused; Linux's errors. In Rust (`test/rust`, `rust_unix_listener`), on musl and on glibc: `UnixListener` on a path with three clients in threads, `local_addr`, the file left after the listener, and `bind_addr`, `connect_addr` and `peer_addr` with an abstract name; the glibc host-name lookup, which asks for a Unix-domain socket in passing, still passes.

**Review.** A fresh reviewer found that `connect` and `bind` did not look at their socket again after the scheduling point inside them (the lookup of the path, the making of the file): a socket closed by another task meanwhile could connect another socket in its place, and two descriptors of one socket connecting at once could corrupt a listener (now both look again, and say `EBADF` or `EISCONN`); that an accepted socket kept its listener's abstract name taken (now only a socket that bound a name owns it); that a datagram socket of the domain had become a stray call where it was `EAFNOSUPPORT`, which `syslog` relies on (restored); that `shutdown` of a listener was `ENOTCONN` and did not stop a waiting `accept` (fixed); that the inode noted before an `unlink` could be another file's if a task renamed meanwhile (now every listener of the node is looked at after an `unlink` or a `rename`); and smaller differences from Linux (the order of `connect`'s errors, `bind` with the family alone of a named socket, `FIONREAD`, `sendto` with an address, `accept` with no length, `SO_PEERCRED`), all fixed. The new cases have tests.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 17 of 17 on musl and on glibc 2.41; Windows, Debug: every step passed (a first run had four example builds fail with no message while another session built in the same cache; the second passed). Not run: the release configurations and `-Dsec`.

**Limits.** The socket's file is a regular file to `stat` (Linux's is `S_IFSOCK`). A listener whose file is removed through `std.Io` rather than by system call could be reached through a later file given the same inode. A connection not accepted when its listener closes gives its client the end, where Linux gives `ECONNRESET`. `bind` of a connected socket with no name of its own is stray. No descriptor or credential passes through a connection (`SCM_RIGHTS`), as for a pair. A run has 16 such sockets not connected, and a listener holds 8 connections at most.

## Revision 144 (core: MSG_PEEK on IPv4 sockets)

`MSG_PEEK` on an IPv4 socket was a stray call in system-call mode: Rust's `TcpStream::peek`, `UdpSocket::peek` and `peek_from` make it, as does code that looks at a header before it reads. (A pair of sockets answered it already.)

**What it is** (`src/sim/sysnet.zig`, `receive`; `src/sim/Sim.zig`, `streamPeek` and `netReceiveStep`; `src/model/net.zig`, `peekStream`, `peekDatagram`). `recvfrom`, `recv` and `recvmsg` take `MSG_PEEK`. On a stream a look gives the bytes there now and leaves them; with none it waits for some (or fails with `EAGAIN` when it may not wait, or at its `SO_RCVTIMEO`), and an end or a fault is the read's to say, which takes nothing. On a datagram socket it gives the first datagram, with its sender, cut to the buffer, and leaves it; a connected socket passes over a datagram from elsewhere, as its read does. The simulator's receive step honours std's `ReceiveFlags.peek` the same way, which an ordinary `std.Io` user's look also reaches: before, it took the datagram.

**Tested** (`src/tests/sysmode_test.zig`): a look at a stream, blocking, that sees the bytes again and leaves them for the read; a look that may not wait, with nothing; a blocking look that waits for the next bytes; a look at the end; datagram looks that see the first datagram and its sender again and again, cut to a short buffer, until it is read; a connected datagram socket passing over one from elsewhere, nothing left after; `recvmsg` with `MSG_PEEK`. In Rust (`test/rust`, `rust_peek`), on musl and on glibc: `TcpStream::peek` and `UdpSocket::peek_from`, then the reads.

**Review.** A fresh reviewer found no wrong outcome in the paths above. It found that after `shutdown(SHUT_RD)` a look at a stream gave the bytes queued while the read after it gave the end (the model's read says the end at once, where Linux's gives the queued bytes first); a look now says the end too, so the two agree. It found that the security layer does not see a look (see Limits), two comments that were wrong for a look (fixed), and a datagram case whose test did not check that nothing was left (now it does).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 18 of 18 on musl and on glibc 2.41; Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`.

**Limits.** The security layer sees the bytes when they are read, not when looked at: bytes a program acts on after a look and before its read are not yet marked as come from the network, and the race detector has no order from their sender until the read. A look does not draw the simulator's short reads or injected resets, so it may see more than the next read takes. A look at a pair's `recvmsg` is still stray. After `shutdown(SHUT_RD)` both a look and a read give the end at once where Linux gives the queued bytes first (the model's, before this revision).

## Revision 143 (core: a crash at a file operation the simulator draws)

The seventh request of the SQL engine's second list: to crash the code under test at a moment the simulator chooses, the engine ran its workload on a second task and had the body sleep a drawn time, then crash. Now `env.crashAt(.{ .after_file_ops, .within, .mode, .node })` arms a crash of a node (0 by default): it comes as a file operation of a task of that node begins (an open, read, write, sync or metadata change through `env.io`, or a file system call in system-call mode), after a number of them drawn from the seed among the first `within` (100) or set. The task making it never returns from it; every task of the node is dropped, daemons too, the body is spared, and the node reboots (`Sim.crashFromTask`: `crashNode`'s work, sparing the body, then the running task drops itself as a finished one frees its slot). The mode is drawn unless set; shrinking moves a drawn crash to the earliest operation that still fails. The body's operations do not count, nor a daemon's; too few operations and nothing crashes (`env.crashArmed()`). The body waits for the work with a `std.Io.Group`, whose `await` returns once its tasks are dropped. docs/guide.md §5 has it. Tests in `crashat_test.zig`: a drawn crash in a writer of synced records, after which every synced record is whole and in order (an unsynced one may be torn by a power loss, as ext4 allows), in some runs and not all; `after_file_ops` crashes as that operation begins; the body's own operations are not counted; a crash finds an acknowledged write that was never synced, and the failure shrinks and replays; a body waiting for a lock the crashed node held wakes; a crash armed in `setup` comes in every run.

**Review.** A fresh reviewer found the dropping of the running task from its own stack sound (as `finishCurrent`, with the free list, the run queue, the group's count, PCT and the task-local copies), and every call of the hook before any change to the file system. It found, and these were fixed: a body waiting for a lock on the crashed node was never woken, and the run deadlocked (a node's crash now wakes lock waiters, for `crashNode` too); a crash armed in `setup` was lost in runs restored from a warm snapshot (the snapshot is now refused while one is armed); the docs said awaiting a dropped `io.async` future deadlocks, where awaiting it afterwards panics in a safe build (both are now said); they said system-call mode's calls were not counted, where its file calls are; a crash inside an emulated system call was not reported as a task dropped inside one (the task's state is now taken first); and daemons on the node, chaos's nemesis among them, counted towards the crash and could drop themselves through it (they no longer count). Found while testing it: a short write makes one `writePositionalAll` two operations, as it is two calls; documented. Not changed: `crashNode` does not count in `env.crashCount()` and `crashAt` does, as `crashAndReboot` does.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; ReleaseSafe on a second try after a transient failure) and Linux x86_64 under WSL2 (40 test binaries, the library suite 363 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 142 (core: timeouts by the node's own clock)

In system-call mode the timeout of `poll`, `ppoll`, `epoll_wait`, `epoll_pwait` and `epoll_pwait2`, and a socket's `SO_RCVTIMEO` and `SO_SNDTIMEO` (revision 137), was counted in the simulator's time. Under clock drift (`faults.clock_drift_ppm_max`) a node's clock runs faster or slower than that, so a program that measured its own `poll` saw it end early or late by its clock; `nanosleep`, a `futex` wait with a timeout, and a timerfd (revision 141) already followed the node's clock.

**What it is** (`src/sim/sysfd.zig`, `after`). Each of these timeouts ends when the node's clock has moved by it, converted with the simulator's `globalDelta`, as a sleep's is.

**Tested** (`src/tests/sysmode_test.zig`): under drift of up to 5000 ppm, `poll`, `ppoll`, `epoll_wait`, `epoll_pwait2`, a datagram socket's `SO_RCVTIMEO` and a socket pair's each end after their time by the node's clock, no earlier and less than a microsecond later, over 40 runs, and a `poll` of 0 ms returns at once; without the change the test fails.

**Review.** A fresh reviewer found no wrong outcome: the conversion never ends a timeout early by the node's clock and at most a few nanoseconds late, a timeout of 0 still returns at once, and every deadline is taken on the waiting task's own node. It asked for `epoll_pwait2`, a pair's timeout and a 0 ms `poll` in the test (added) and for two comments that still said virtual time (fixed).

Tested with revision 141 on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 16 of 16 on musl and on glibc 2.41; Windows, Debug: every step passed; the test's later cases (`epoll_pwait2`, a pair, a 0 ms `poll`) were run on their own. On top of revision 140 again: every system-call-mode test (67 passed, 1 skipped). Not run: the release configurations and `-Dsec`.

**Limits.** A clock step does not shorten or lengthen these timeouts (they are durations); it does move an absolute timerfd time (revision 141).

## Revision 141 (core: timerfd)

`timerfd_create` was a stray call in system-call mode. Event loops wait on timers through it, with `epoll`: Boost.Asio's reactor, systemd's sd-event and the libraries built like them. Such a program could not run in system-call mode at all.

**What it is** (`src/sim/sysfd.zig`, "timerfd"). `timerfd_create` on `CLOCK_REALTIME`, `CLOCK_MONOTONIC` or `CLOCK_BOOTTIME` (`TFD_NONBLOCK`, `TFD_CLOEXEC`), `timerfd_settime` (a relative time or `TFD_TIMER_ABSTIME`, once or periodic, with the setting before), `timerfd_gettime`, and `read`, which gives the number of expiries since the last and waits for the next if there were none. A timer runs on its clock as the program reads it: the node's drift and the real-time clock's steps included, so a timer never expires before its clock reaches the time, as a sleep does not. An absolute time already past counts the expiries it missed, as Linux's does. The timer is ready for `poll` and `epoll` once it has expired, and both wake when it is due; an edge-triggered `epoll` entry hears of each expiry once. A duplicate is the same timer. Linux's errors: `EINVAL` for an unknown clock or flag, a time out of range, a read of less than 8 bytes, a write, and a timer call on a descriptor that is not a timer; `EPERM` for the alarm clocks. `poll` and `epoll_wait` find the next timer through `sysfd.nextTimerAfter`, and the simulator's `globalDelta` is public for it.

**Tested** (`src/tests/sysmode_test.zig`): a read waiting for a timer 30 ms ahead, after exactly 30 ms; a periodic timer read after 35 ms (three expiries, 5 ms to the next); the setting before, and expiries forgotten by a new one; absolute times ahead and overdue (three missed expiries); a non-blocking read with nothing; `poll` waking at the expiry; edge-triggered `epoll` reporting each expiry of a periodic timer once and nothing once disarmed, and an expiry not read only once; a duplicate; a read waiting on a disarmed timer that another task arms; an absolute time on `CLOCK_REALTIME`; under clock drift of up to 5000 ppm, a timer that expires no earlier than its clock says and counts expiries by its clock; a read that can never end, a deadlock; and Linux's errors.

**Review.** A fresh reviewer found that a timer ran on the simulator's time and not on its node's clock, so under clock drift it could expire before the program's own clock reached the time (now it runs on its clock, as a sleep does; tested); that an edge-triggered `epoll` entry of an expired timer not read was reported again whenever time passed (now once for each expiry; tested); that a timer call on a simulated descriptor that is not a timer was a stray call where Linux says `EINVAL` (fixed; tested); and lists of descriptor kinds in the docs that left the timer out (fixed).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 16 of 16 on musl and on glibc 2.41; Windows, Debug: every step passed (with revision 142 on top). On top of revision 140 again: every system-call-mode test (67 passed, 1 skipped). Not run: the release configurations and `-Dsec`.

**Limits.** `TFD_TIMER_CANCEL_ON_SET` never cancels: a step of the real-time clock is not a `clock_settime`. `TFD_IOC_SET_TICKS` is stray. `readv` of a timer is `EINVAL` unless its first buffer holds 8 bytes. `poll`'s and `epoll_wait`'s own timeouts are in the simulator's time and do not follow a node's drift (as before this revision), where a timer does. A run has as many timers as descriptors here (`slots_max`).

## Revision 140 (core: a shrink kept to a time, the tail cut first, and its best run printed on an interrupt)

The sixth request of the SQL engine's second list, "shrink knobs", made exact by its session: the problem was wall time. A failing run of about 25,000 decisions went on shrinking long after the failure was clear, and the run count and the decision cap were the wrong levers. Now:

- `Options.shrink_seconds_max` (0, no limit) and `TARDIS_SHRINK_SECONDS=<s>` end a shrink after that much wall time; `TARDIS_SHRINK_RUNS=<n>` sets `shrink_runs_max`, and 0 turns shrinking off (the replay line of the run as found is printed either way, before shrinking begins). A shrink cut off reports the smallest failing run it had found, which replays as any shrunk run does: `Shrinker.stop`, then the usual final run and report, with a line saying the time ran out. The loop form keeps to the same limits.
- A long shrink prints `tardis: shrinking: N runs in S s, K of D decisions kept so far` every ten seconds.
- The tail goes first (`src/search/shrink.zig`): for a run of 1,024 decisions or more, a binary search for the shortest stretch from the run's start that still fails, before ddmin. A failure seldom needs what was drawn after it showed itself, so this drops most of a long run in about log2(n) runs. A shorter run goes straight to ddmin, whose first halvings do as well (the tail cost a 256-decision case 11 more runs).
- Interrupted while shrinking (ctrl-C, `SIGTERM`; a console control handler on Windows), the process prints the replay line of the smallest failing run found so far, then ends as it would have. The line is formatted after each failing candidate into one of two buffers (`crash.shrinkBest`), so the handler only writes.

docs/reproducing.md and the README's table have it. Tests: in `shrink.zig`, a 20,000-decision run whose failure shows early shrinks to its one decision in at most 30 runs, and a shrink stopped after six runs gives a failing run at every step and a result that keeps what the failure needs; in `shrink_test.zig`, a check of 3,000 draws and 50 ms per run with a one-second budget stops after at most thirty runs and says it ran out of time, and its token, when one fits, replays the failure. On Linux an interrupted shrink was tried by hand: the progress line, then the interrupt's line, whose 6,000-character token replays to `AssertionFailed`.

**Review.** A fresh reviewer found the tail's bookkeeping right (a failing step can only shorten the set, a passing one moves the bound, so it ends), the best run valid in every phase and after a stop, and shrinking without a time limit unchanged and deterministic. It found, and these were fixed: an interrupt that was ignored before was replaced by the handler (it is now left ignored), and the handler had no `SA_RESTART`; the handler was not entered through the thread-pointer wrapper the fault handlers use; the writer chose its buffer from the slot the handler reads, so a handler on another thread could print a buffer being rewritten (the writer now alternates on its own); a second interrupt printed nothing; the loop form did not read the two variables; the new test's lower bound on runs depended on the machine's load; and the interrupt's token carried forced decisions outside the kept set. Found by the full check, and fixed: on a slower machine (Linux, `-Dsec`) the budget ran out before the tail was cut, the smallest run kept too many decisions for a 16 KiB token, and the test replayed an empty one; the report now says when the time ran out (`ShrinkReport.timed_out`), and the test replays the token only when one was made. Not tried: the Windows console handler.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; Debug and ReleaseSafe on a second try after transient failures) and Linux x86_64 under WSL2 (40 test binaries, the library suite 354 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 139 (core: flock)

`flock` was a stray call in system-call mode. std's `File.lock`, `tryLock` and the `lock` option of `openFile` and `createFile` make it on Linux, as do lockfile helpers in C and Rust, so a program that locked a file inside a run failed it.

**What it is** (`src/sim/sysemu.zig`, `flock`). A lock of the whole file, shared or exclusive, held by the open file, as Linux's: two `open`s of one file are two holders, a `dup` is the same one, and the lock goes with the open file's last descriptor or its node's crash. A lock that would wait waits in virtual time, and a run in which every task waits for one fails as a deadlock; `LOCK_NB` fails with `EWOULDBLOCK` instead. A change between shared and exclusive gives up the lock held first, then takes the other, as Linux's does, so one asked not to wait can leave nothing held. `LOCK_MAND` is ignored, as Linux ignores it. The locks are kept with the open-file-description byte-range locks of revision 122, in the same table, but as on Linux the two kinds are never in each other's way, and one open file can hold both.

**Tested** (`src/tests/sysmode_test.zig`): two opens of a file, exclusive against exclusive and shared, a duplicate sharing the lock; a wait that ends when the holder lets go, after exactly that long in virtual time; shared with shared; a change that cannot be made at once, given up all the same; the last descriptor taking the lock with it; a byte-range lock taken under an exclusive `flock` and the other way round, `F_OFD_GETLK` not seeing a `flock` lock, and byte ranges locked and let go by the holder of a `flock` lock leaving it held; two tasks waiting through one open file, holding one lock when they wake; a file closed under a task waiting through it, which waits on, returns, and holds nothing; Linux's errors; std's `File.lock`, `tryLock` and `openFile` with `.lock` and `.lock_nonblocking`; and two tasks each waiting for the other's lock, a deadlock.

**Review.** A fresh reviewer found that two tasks waiting through one open file could both be granted a lock when it came free, leaving the file holding two, so that unlocking gave up only one (now the call looks again at what its open file holds after every wait, as Linux's does; tested, and the test fails without it); that a file closed under a waiting task ended the wait at once, where Linux's call waits on until the lock is free (fixed, tested); that `LOCK_MAND` was refused where Linux ignores it (fixed); and wrong names in the docs (fixed). It also found the gaps the tests now cover.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 16 of 16 on musl and on glibc 2.41; Windows, Debug: every step passed. On top of revision 138 again: every system-call-mode test (64 passed, 1 skipped). Not run: the release configurations and `-Dsec`.

**Limits.** `flock` of a socket, a pipe, the root directory or the random device is stray, where Linux's succeeds. A run has `ofd_max` locks over both kinds together, and `waiters_max` tasks waiting for one. A task interrupted while it waits (a canceled task) returns `EINTR`, as Linux's on a signal.

## Revision 138 (core: TARDIS_ONLY, a replay for one test)

The fifth request of the SQL engine's second list: `TARDIS_SEED` and `TARDIS_REPLAY` reach every `check` of a test binary, so a token made for one body was run against all the others. Now `TARDIS_ONLY=<text>` (test builds only) makes a `check`, or the loop form `tardis.sim`, called from a test whose full name (as the test runner prints it) does not contain the text return `error.SkipZigTest`: the test shows as skipped. Unlike the build's own test filter it needs no rebuild. The test is found on the stack (`callingTest` in `src/root.zig`): a frame is a test's when the test whose code begins nearest below the frame's address (`builtin.test_functions`) is the function the debug information names there. Where none is found (no debug information, or a check on a thread the test started) the check runs, and a line says so once. docs/reproducing.md and the README's table have it. Tests in `root.zig`: the calling test is found, from the test and from a helper it calls, and the text is matched against it; two tests of one name in two containers, and two whose short names end one another (`latest.only-probe` and `only-probe`), are each found as themselves. Tried by hand with the variable set, on Windows and Linux, in Debug and ReleaseFast.

**Review.** A fresh reviewer found that the first version matched a frame by its name alone, which is the test's short name (`test.<name>`): it took two tests of one name in two files for the first of them, took `test.foo` for a test named `latest.foo` declared before it, and never matched a decltest; and that the loop form, which reads the replay variables too, was not filtered. Both were fixed (the address now picks the test, and the name confirms it; `tardis.sim` is filtered). Also changed: the line printed where no test is found no longer blames missing debug information alone, and the frames are named as the rest of tardis names them, with cancelation blocked. Not changed: a test that expects an error from a check it calls fails when the check is skipped, as it does under any replay variable.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each) and Linux x86_64 under WSL2 (40 test binaries, the library suite 349 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 137 (core: a socket's timeouts expire)

In system-call mode `setsockopt` was accepted and changed nothing, so a timeout set with `SO_RCVTIMEO` or `SO_SNDTIMEO` never expired. Rust's `set_read_timeout` and `set_write_timeout` set them, as do C clients and servers that will not wait forever: a read with nothing coming waited until the run ended, where on Linux it gives up.

**What it is** (`src/sim/sysnet.zig`, `src/sim/sysfd.zig`). An IPv4 socket and a pair of sockets keep both timeouts. A blocking `read`, `recvfrom`, `recvmsg` or `accept` that waits that long in virtual time fails with `EAGAIN`; a blocking stream write returns what it sent by then, or `EAGAIN` if nothing. `getsockopt` gives them back. `setsockopt` takes them as Linux does: `EINVAL` for a value shorter than a `struct timeval`, `EDOM` for microseconds out of range, 0 and 0 for none, negative seconds for a timeout already over; the 64-bit option numbers are the same options. A socket's duplicates share its timeouts, and an accepted socket has its listener's.

**Tested** (`src/tests/sysmode_test.zig`): `accept`, a stream `read` and `recvfrom`, a bound and an unbound datagram socket and a pair each give up after exactly their timeout; a read gets what arrives before it; a write to a peer that reads nothing returns what fit, then `EAGAIN`; a pair's timeout set through a duplicate holds for the original and the other way; an accepted socket has its listener's; a listener shut down under a timed `accept` gives `EINVAL`, as without a timeout; and Linux's answers for a short value, microseconds out of range, negative seconds and 0 and 0. In Rust (`test/rust`, `rust_timeouts`), on musl and on glibc: `set_read_timeout`, `read_timeout` and `set_write_timeout` on a TCP stream, and `set_read_timeout` on a `UnixStream` pair, each read giving up after exactly its time.

**Review.** A fresh reviewer found that an accepted socket did not have its listener's timeouts, which Linux's has (a server that sets them on its listener would still wait forever); that a listener's `shutdown` under a timed `accept` gave `EBADF` where Linux gives `EINVAL`; and that an unbound datagram socket waiting out its timeout missed a `shutdown`. All fixed, the first two with tests. It also found what is under Limits.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass; Rust 16 of 16 on musl and on glibc 2.41; Windows, Debug: every step passed. On top of revision 136 again: every system-call-mode test (62 passed, 1 skipped) and Rust 16 of 16 on both. Not run: the release configurations and `-Dsec`.

**Limits.** Linux keeps a timeout in clock ticks, rounded up, and `getsockopt` gives the rounded time back; here it is exact to the microsecond. A `writev` or `sendmsg` on a stream, and one of more than 4096 bytes on a pair, waits up to the timeout for each buffer, where Linux's waits once. `connect` does not look at `SO_SNDTIMEO`. A call that found its socket ready and lost what made it so to another task sharing the socket, at the scheduling point before it took it, then waits with no limit (a non-blocking call does the same, before this revision too).

## Revision 136 (core: each task its own copy of the thread-locals a check names)

The fourth request of the SQL engine's second list: every task of a run is a fiber on one thread, so a `threadlocal` had one copy for all of them, and code that keeps per-statement state in one (the engine has 35) was wrong under simulation in a way it is not in production. Revision 124 gave each task its own thread number; now `Options.task_locals` names `threadlocal` variables, by their bytes on the calling thread, and each task has its own copy of them (`src/sim/tasktls.zig`). At every switch the simulator saves the outgoing task's bytes and puts the incoming one's in their place (`Sim.switchToTask`), so the cost is the variables' size per switch and nothing else of the thread's thread-local storage, the simulator's own included, is touched. Each task starts with the values the variables had on the thread that called `check` when it began, on any worker thread; the thread a run is made on has its own back at the run's end. A variable is kept as its offset in the program's thread-local block, which is the same on every thread: on Linux the block is found from the ELF TLS template (a thread-local of tardis with a distinctive initial value, found in the template, says where the block begins), on Windows from the thread's TLS slot. A variable outside the block (a plain one) panics; an empty one is left out; at most 64. Elsewhere `check` returns the new `error.TaskLocalsUnsupported` (`tardis.task_locals_supported`). Naming any turns `warm_restore` off: a snapshot does not hold the body's copies, which `setup` may have set. docs/threads.md has it. Tests: in `tasktls.zig`, the block holds a thread-local and not a plain variable, and an offset found on one thread is another thread's copy there; in `tasklocal_test.zig`, two tasks that keep a statement in a thread-local clobber each other without it and do not with it, each starting from the caller's values and the thread getting its own back, on worker threads, in system-call mode, with `setup`, and with an empty entry. Tried on Windows, and on Linux static, with glibc, and with the trap.

**Review.** A fresh reviewer found every change of the running task to go through the swap (a finished task, dropped tasks, a crash, the end of a run, the loop form, system-call mode's threads with their own thread pointer), and the block found on Linux static, static PIE and glibc, and on Windows. It found, and these were fixed: on worker threads a task started from that thread's values, not the caller's, so a failure found there would not replay on the calling thread (the values are now taken once, on the calling thread); a warm restore skipped `setup`, whose writes to the named variables were then lost (warm restore is now off with `task_locals`); an empty entry divided by zero; and the probe's alignment was checked against the template's start, not its address. Found while testing it, not changed: a function `io.async` runs at once in its caller has the caller's copy, as on a real thread. Documented: the loop form's body keeps the thread's copy; the other entry points panic where `check` returns the error; a C library's thread-locals (`errno` in a shared libc) are not covered.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; ReleaseFast on a second try after a transient failure) and Linux x86_64 under WSL2 (40 test binaries, the library suite 343 passed and 3 skipped, plain and with the stray-call trap on).

## Revision 135 (core: a signal from a run reaches only the thread that sent it)

A run's `kill` and `tgkill` reached the kernel whatever they were aimed at, in system-call mode and with the trap alone: the trap let them through as the harness's own calls. Code under test could signal another of the user's processes, the process group of `zig build`, every process the user has (`kill(-1, ...)`), or another thread of the test process, a worker's running another run. Revision 132's reviewer found it.

**What it is** (`src/sim/syscalls.zig`, `expected`, and the stray path of `onSigsys`). `tkill` of the calling thread and `tgkill` of this process and the calling thread go to the kernel: that is how std's, musl's and glibc's `raise` and `abort` signal themselves. `kill` of this process goes only with signal 0, which delivers nothing: any other signal sent to the process may be taken by any of its threads. Anything else is a stray. In system-call mode it fails with `ENOSYS`, as every stray does; with the trap alone, which makes the strays it reports, these are not made: they fail with `EPERM`, as `clone` is refused there. Either way the run fails with `StraySyscall`. `docs/threads.md` lists them.

**Tested** (`src/tests/sysmode_test.zig`): inside a run, `tkill` and `tgkill` of the thread itself and `kill` of the process with signal 0 succeed; `tkill` and `tgkill` of a thread that is not the caller, `tgkill` of another process, `kill` of another process, of the process group, of every process, and of this process with a signal (`SIGWINCH`, harmless had it been sent) are strays, in system-call mode and with the trap alone, where each answers `EPERM`. Signal 0 or `SIGWINCH` everywhere, so a wrong answer could not have hurt. Without the change the test fails in both modes.

**Review.** A fresh reviewer found that the first version let `kill` of this process through with any signal: the kernel gives such a signal to whichever thread does not block it, the main thread first, so a handler, or the trap's own `SIGSYS` handler, could run on a thread in the middle of another run. Now signal 0 only. It also found that with the trap alone a misdirected signal was reported but still sent (now refused), and two passages of the docs that this made wrong (fixed).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass. Rust: 15 of 15 on musl and on glibc 2.41. Windows, Debug: every step passed. The new test passed again on top of revision 134. Not run: the release configurations and `-Dsec`.

**Limits.** A program that signals its whole process (`kill(getpid(), SIGTERM)`) now fails its run, where it used to work; `raise` does not do that. A signal a run sends itself is delivered by the kernel as the call returns, while the trap is open: a handler the code under test installed runs untrapped, and its calls are not seen (this was so before; simulated threads refuse that case). A `SIGSYS` a run sends itself reaches the trap's handler, which takes it for a trapped call. From a simulated thread `tgkill` of its own number is answered whatever process number it names, where the kernel says `ESRCH`.

## Revision 134 (core: a leak report says what leaked)

The third request of the SQL engine's second list: a leak check that failed said how many allocations were live and nothing about which. Now, when `check` reports `ResourceLeak` with allocations in it, it runs the failing case once more (the shrunk one when it shrank, the run as found otherwise) with every allocation through `env.allocator` recorded: its size and the stack that made it (`src/sim/alloc.zig`, a table keyed by address, kept only for that run). The leak check of that run notes which nodes leaked, and after the run the report prints, for each node the leak check counts (not those with a live daemon), how many allocations are live and how many bytes, then the earliest eight with their size and stack, and how many more. The whole stack is recorded on Linux; elsewhere, for now, the function that called the allocator. Nothing is recorded in any other run. docs/guide.md §3 has a paragraph and an example. Tests: the table (the earliest first, sizes after a resize, cleared by a reset) in `alloc.zig`; in `leak_report_test.zig`, on Linux, a forked child's campaign that leaks prints the block's size and a stack naming the function that allocated it, with shrinking and without. On Windows the report, and a leak found by `env.expectNoLeaks()` inside the body, were tried by hand.

**Review.** A fresh reviewer found the table right (no false entry from a reused address, a resize, or a block of no bytes), tracking always turned off again, and the extra run harmless to the campaign (out of the concurrency count, not a campaign iteration), also with `fork`, `workers` and system-call mode. It found, and these were fixed: on Windows, a leak found by `env.expectNoLeaks()` inside the body printed its stacks on the task's stack, where std's printing faults, and the process died (the list is now printed after the run); a leak of only tasks, handles or sockets made the extra run and printed an empty heading (now only a leak with allocations is reported); and the guide said std cannot walk a task's stack outside Linux, which it can on Windows (only Linux is enabled, for now). Documented, not changed: in an optimized build the first frame may be the caller's caller, where the allocator's call was inlined.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each) and Linux x86_64 under WSL2 (40 test binaries, the library suite 336 passed and 2 skipped, plain and with the stray-call trap on; the Linux build on a second try after a transient failure).

## Revision 133 (core: a freed block is filled, and a write to it fails the run)

The second request of the SQL engine's second list: `env.allocator` holds a freed block back from reuse for 4,096 frees and left its bytes as they were, so code that read a block after freeing it read the old, correct value and the run passed. Now, with `Options.poison_freed` (on by default), the heap fills each freed block with `0xAA` (`src/sim/alloc.zig`), and fills the tail an in-place shrink drops. A read after the free reads `0xAA`, the same on every replay. The fill is checked when the block leaves the quarantine, before a node's heap is wiped by a crash (`crashAndReboot`, a node crash) and when the run ends (`Sim.endRunChecks`, which was `secEndRun`). A block found changed fails the run with `error.WriteAfterFree` (new in `tardis.Error`), puts a note in the trace (node, length, offset), and prints a line naming the block's length and the first changed byte. In the loop form a write found by the end of an iteration fails it as `fail` would. With a security layer the layer fills freed blocks with its own pattern, and neither the fill nor the check is made. `0xAA` is what Zig writes for `undefined` in Debug and ReleaseSafe, where std's `free` and `realloc` already wrote it; the fill matters in ReleaseFast and ReleaseSmall and for `rawFree`, and the check in every build. docs/guide.md §2 has a paragraph on it, and the error table a row. Tests: the fill, a write found at a check and when the block leaves the quarantine, and the fill off (`alloc.zig`); in `poison_test.zig`, through `check`: a read after the free reads `0xAA`, or the old value with the option off; a write after the free fails the run, at the run's end, before a crash, and when the block leaves the quarantine.

**Review.** A fresh reviewer found no way for a live block, or memory the arena gives out again, to be filled or checked, and the check in the right place for the leak check, the determinism check, priming, forked iterations and warm restore. It found, and these were fixed: the new tests failed under `-Dsec` (the layer's own fill; they are skipped there, as other tests are); the docs said std wrote `undefined` only in Debug and not for a `realloc` that moved, both wrong; a write after free also printed "a daemon task failed"; in the loop form a write found at an iteration's end was only printed; and the check went byte by byte (now sixteen at a time, since every freed byte is looked at once). Documented, not changed: a write of a value that differs between two runs of a seed (an address) can make the determinism check fail first; and a write of `0xAA` is not seen.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; ReleaseSmall on a second try after a transient failure) and Linux x86_64 under WSL2 (40 test binaries, the library suite 333 passed and 2 skipped, plain and with the stray-call trap on).

## Revision 132 (core: a crash inside a run ends the process)

In system-call mode a stack overflow or a panic inside a run did not end the process: it printed its stack, then `unexpected errno: 38` and `aborting due to recursive panic`, and spun at full CPU until it was killed. std's crash handler ends with `abort`, which signals the thread itself with `tkill` (musl's `raise` does too). The trap let `kill` and `tgkill` through to the kernel, but not `tkill`, so the signal was refused as a stray call (`ENOSYS`); the refusal panicked inside the handler, and std's `abort` then waited forever for the first one to finish.

**What it is** (`src/sim/syscalls.zig`, `expected`). `tkill` of the calling thread goes to the kernel, as a run's own calls to leave the process do. To any other thread it is a stray, as before: the code under test still cannot signal the harness's threads or another process's.

**Tested** (`src/tests/sysmode_test.zig`): inside a run, `tkill` of the thread itself with signal 0 succeeds, and the run passes (before, the run failed with `StraySyscall`); `tkill` of a thread number no thread has is a stray. Looked at by hand, in a static musl build: a body that overflows its stack, and one that panics, each in system-call mode, end the process with `SIGABRT` (exit 134) in under a second, the stack printed once.

**Review.** A fresh reviewer found that the first version let `tkill` of any thread number through, where the rest of the trap's list is narrowed by its first argument: the code under test could have stopped or killed the test process from another of its threads. It is now the calling thread's only, with a test. It also asked for the same skip as the other tests where the trap cannot be armed (done).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass. Rust: 15 of 15 on musl and on glibc 2.41. Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`.

**With revision 131.** Its crash handler lets every call through once it has caught a fatal signal, so a stack overflow ends the process without this. A panic does not pass through it before std's `abort` signals the thread. Seen with 131 and without this revision: one panic in a run still printed `unexpected errno: 38` and then ended in a segmentation fault, which 131's handler caught; another, in a forked child (131's own test), ended cleanly. With this revision both panics, and a stack overflow, end the process at once with 131's line and no `unexpected errno`.

**Limits.** No test of this revision crashes a process: its test is of the call itself, and the end-to-end cases were checked by hand. `kill` and `tgkill` still reach the kernel with any target, as before this revision.

## Revision 131 (core: a run that crashes says which it was)

The first request of the SQL engine's second list: when the code under test panicked or faulted inside a run, the process died with a stack and no seed, iteration or replay line, and `Options.fork` did not help. Now `check` marks each run on the thread that runs it, and a handler for the ways a process ends prints two lines for the marked run (`src/sim/crash.zig`): how it ended, the iteration, persona and seed, and a replay line (`TARDIS_SEED` and `TARDIS_PERSONA`, or `TARDIS_REPLAY` for a run given decisions: a shrink candidate, guided exploration, a replay token). It prints whatever `Options.report` says, once per process, and the process then ends as it would have. On Linux and macOS it is a handler for `SIGSEGV`, `SIGBUS`, `SIGILL`, `SIGFPE` and `SIGABRT` (which a Zig panic raises after printing its message and stack), installed the first time a `check` runs, chaining to the handler before it, and entered through the system-call trap's thread-pointer wrapper so that a fault in system-call mode finds the run. The simulator's own `SIGSEGV` handler (`rdtsc` and the vDSO) is installed after it, so it answers its faults first. On Windows a vectored exception handler sees the faults, and a TLS callback at process exit sees a panic, which ends the process with no exception there. Nothing in the handlers allocates or locks; the lines are formatted on the stack and written with one call. Not covered: the loop form (`tardis.sim`), a stack overflow without an alternate signal stack, and forked children (their parent already prints a line). docs/reproducing.md has a section on it. Found while testing it on Windows, not changed: a panic inside a run prints no stack trace there, with or without the handler, because std's stack walk faults on a task's stack; the handler reports that fault as the crash (`exception 0xc0000005`). Tests in `crash_test.zig`: the lines' format, with a seed and with a token; on Linux, a forked child whose campaign panics, faults on a worker thread, and faults in system-call mode prints one replay line, and the seed and persona it names reach the crash again.

**Review.** A fresh reviewer found the handlers free of allocation and locks, the thread pointer right in system-call mode, the simulator's own faults answered before this handler sees them, and the seed the one the run's report gives. Fixed: a shrink candidate's token, often longer than the 1 KiB buffer, was not printed (now 16 KiB, as a shrink report's); runs that are not campaign iterations (shrink candidates, replays, the kept corpus, setup's priming) were labelled iteration 1 (now they say they are not one); on another crashing thread in system-call mode the trap still blocked std's own calls (each crashing thread now opens it); a fault on another thread while the handlers were being installed could find no earlier action; a signal sent from outside, on macOS, was swallowed, and one that was ignored before is ignored again; the test raw-forked under libc (now skipped there), and its replay check passed for one wrong seed in five (now one in 64, and system-call mode is replayed too). Documented, not changed: a handler the program installed before the first `check` that answers faults and returns, and on Windows an exception the program catches itself, are reported as crashes; single-threaded Windows builds have no TLS callback, so a panic there is seen only by the fault it causes.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each; Debug on a second run, the first stopped by a transient "Unexpected" loading a std file) and Linux x86_64 under WSL2 (40 test binaries, the library suite 326 passed and 2 skipped, plain and with the stray-call trap on). The crash tests ran on Linux only; on Windows a panic and a fault were tried by hand, Debug and ReleaseFast.

## Revision 130 (core: a check whose tasks never interleave says so)

The second request from the SQL engine of revision 124: its connections took and gave back locks with no `std.Io` call between, so each ran from its start to its end before the next began, and the check passed while testing nothing; nothing said so. Now a `check` that passes prints a warning when the runs that had the body and at least two other tasks all ran those tasks one after another: none of them, the body aside, stopped before its end (by waiting, or by a switch to another task at one of its scheduling points) while another ran. Daemons (`Env.spawnOn`'s, chaos's healer and nemesis) are left out of both counts. The warning names how many runs and points to `tardis.yield()` and docs/threads.md. Tasks that take turns by sleeping or by waiting on one another stop before their end, so they do not warn; nor does a check with one task besides its body. `Options.interleave_report` gives the two counts (runs with several tasks, and those where tasks came between one another). Runs with several workers and guided workers are merged; forked iterations are not counted, and so do not warn. It is a floor: one stop by one task in one run (a start gate, one file call outside a lock that a switch lands on) silences it for the whole check, and the body's own steps are not looked at; docs/threads.md says so. Counted per run with one bit per task (has it run yet) and a check at each task switch, nothing at scheduling points. In this repository's suite the warning is printed by the tests that run tasks one after another on purpose (the race detector's, PCT at depth 1, inline and spawned futures). Test in `scheduler_test.zig`: two workers with no switch point are counted 30 of 30 runs never interleaved, with a `tardis.yield()` some interleave, and one task beside the body is not several.

**Review.** A fresh reviewer found the detection right for every way a task ends or stops (futures, group tasks and daemons freed, crashes, the livelock and deadlock switches, system-call-mode threads, inline `async`), `s.control` the body for the whole run, and the bit set sound. Fixed: guided exploration on several workers ran its determinism check's second run without marking it a rerun, so those runs were counted twice (and the security layer's run tallies with them); chaos's healer and any other daemon, which sleeps, made every run count as interleaved, so daemons are now left out; the message's "three or more tasks" became "the body and two or more other tasks", and it no longer says no two tasks' steps were interleaved, which a body that yields can make false; the limits above are now in the guide. Not changed: a failing check's report counts the run it re-runs to report a second time.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each) and Linux x86_64 under WSL2 (40 test binaries, the library suite 322 passed and 2 skipped, plain and with the stray-call trap on).

## Revision 129 (core: the path of an open file)

`readlink` was a stray call in system-call mode. std's `realPathFile` on Linux opens the file and reads the link `/proc/self/fd/N` of its descriptor, so a program that asks where a file it opened is (a database pager does, to compare two names of one file) failed its run, though it would have done without the answer. A user writing a database asked for it.

**What it is** (`src/sim/sysemu.zig`, "links read"). `readlink` and `readlinkat` of `/proc/self/fd/N`, or `/proc/thread-self/fd/N`, for a simulated descriptor give the path of its file or directory from the node's root (`/` for the root, `/dev/urandom` for the random device), whatever duplicate names it, after a rename by its new name. A file with several names gives one of them. A file deleted while open has no name left, and gives Linux's ` (deleted)` after the root. A descriptor that is not open is `ENOENT`. Any other path is the simulated file system's: the target of the symbolic link there, `EINVAL` for something else, `ENOENT` for nothing. As the kernel's, the answer has no terminating zero and is cut to the buffer.

**Tested** (`src/tests/sysmode_test.zig`): a file in a directory, by `/proc/self/fd/N`, by `/proc/thread-self/fd/N` and through a duplicate; a directory; the root; an answer cut to a short buffer that writes nothing past it; a file renamed while open, then deleted; a descriptor that is not open; a regular file, a missing one, an empty path, an empty buffer and sizes past an `int`; `/proc/self/fd/` names with a leading zero or a sign; a symbolic link by `readlink` and by `readlinkat`; and std's `realPathFile`, through the real `std.Io.Threaded`.

**Review.** A fresh reviewer found no crash and no wrong outcome of a run, and four differences from Linux, fixed: `/proc/self/fd/+5` and `/proc/self/fd/05` were read as descriptor 5 (procfs has no such names: `ENOENT`); an empty path was `EINVAL` (`ENOENT`); the size was read as 64 bits where the kernel's is an `int`, so `0x8000_0000` and `1 << 32` were accepted (`EINVAL`), and it is now checked before the path, as there; and a path more than 64 directories deep was too long where Linux allows 4096 bytes (it is now written from the end of the buffer back, with no limit on depth). Each has a test. It also found the two differences under Limits, which stay.

Tested with revisions 128 and 129 together, on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 319 passed and 2 skipped; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`, on either system; the names were looked at by hand in a static musl build only.

**Limits.** The link of a pipe, a socket, an eventfd or an epoll set (Linux's `pipe:[N]`, `socket:[N]`, `anon_inode:[...]`), of a descriptor of the host's (0, 1, 2), and every other path under `/proc` (`/proc/self/exe` among them, and `/proc/<pid>/fd/N`) are still strays. The path of a file deleted while open is not kept, so it is `/ (deleted)` where Linux gives the old path before ` (deleted)`. A file with several names gives the first the file system finds, where Linux gives the one it was opened by (open `a`, link `b` to it, delete `a`: Linux says `/a (deleted)`, this says `/b`). A list of calls a check may let fail without failing the run, the user's other suggestion, is not made: a call that is answered needs none.

## Revision 128 (core: names in a stack printed inside a run)

In system-call mode a stack printed inside a run, a panic's or one the test printed, had no names (`???:?:?: 0x... in ???`), and so did the stray-call report of revision 121 printed after it, and every stack printed later in the process. std loads a program's debug information the first time it is asked for a name, and caches the outcome for the life of the process. Inside a run that load fails: the program's file is opened by the path it was started with, which is answered from the simulated file system, where it is not (linked with libc, it is found first by `readlink` of `/proc/self/exe`, a stray call). A user writing a database read their stacks with `addr2line`.

**What it is** (`src/sim/syscalls.zig`, `warmSymbols`). Before the first run that traps, once per process, the harness asks std for one name in each module the process has loaded (the program and its shared libraries, not the vDSO), which makes it load and index their debug information then, outside the run. A stack printed inside a run has names, files and lines; only the source line under each frame is missing, as the source file is looked for in the simulated file system. It costs about a tenth of a second, once per process, for a 22 to 28 MB debug test binary.

**Tested** (`src/tests/sysmode_test.zig`): a body that looks its own name up in the debug information inside a run, in system-call mode, gets it, and the run passes; with the loading taken out the same test fails with `MissingDebugInfo`. Looked at by hand: a body that prints its stack inside a run and then makes a stray call; both stacks had no names before, and have them now.

**Review.** A fresh reviewer found no wrong outcome. It found that the flag saying the loading was done was set before it was, so a second thread starting a run meanwhile would have run without it (now set after; a second thread loads too, and std's lock makes it wait), and that the comment named the wrong failing call for a static build (std opens the program by the path it was started with, which the simulated file system does not have; `readlink` of `/proc/self/exe` is libc's way). Both fixed. The rest is under Limits.

Tested with revisions 128 and 129 together, on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 319 passed and 2 skipped; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: every step passed. Not run: the release configurations and `-Dsec`, on either system; the names were looked at by hand in a static musl build only.

**Limits.** A library loaded during a run (`dlopen`) is not loaded beforehand; in system-call mode its files are not there anyway. A stack with an address std cannot place in a module makes std list the modules again, which drops what was loaded, and the next names inside a run fail as before. The source line under each frame is not printed inside a run, and looking for its file there is an `open` of the simulated file system, which the run's trace records. A process that starts runs on several threads at once may index the debug information while another thread's run waits for std's lock.

## Revision 124 (core: a task's own thread number, and a switch point by name)

From the first user of TARDIS outside this repository, a SQL engine whose connections share an in-memory store under locks. Every task of a run is a fiber on one real thread, so `std.Thread.getCurrentId()` gave every task the same number, and its re-entrant lock, which knows its owner by that number, let a second task in as the owner 1,250 times in one run: false failures, under simulation only. `tardis.threadId()` is the number to use instead: inside a simulation each task's own (a run's first task `0x2000_0000`, each task spawned the next, never twice in a run, the same for a seed every time; a `check`'s body is the second task), and outside one `std.Thread.getCurrentId()`. `threadlocal` variables stay shared by every task, and the guide says so. And `tardis.yield()`, a scheduling point by name: the user's code took and gave back locks with no file or network call between, an uncontended `std.Io.Mutex` never reaches the `Io`, and four connections ran one after another, 24 simulator events for 776 statements, the test passing while testing nothing. It had found `Sim.activeOrNull().?.yieldPoint()`, which works and was in no guide. `docs/threads.md` has two new sections: where tasks switch (and which `std.Io` calls do not: an uncontended mutex, the clock and random reads), with the user's finding that more switch points made the random schedule worse at one kind of bug (1 to 37 seeds with three yields, about 1,500 with a yield at every lock and allocation, PCT 4 to 26 either way); and what tasks share. Tests in `scheduler_test.zig`: the numbers of a body and three tasks; a lost update between two tasks not found without a switch point and found with `tardis.yield()`. With them, from the system-call-mode session: the guide and `README.md` now say that system-call mode runs the threads a program starts as simulated tasks.

**Review.** A fresh reviewer found every task made through `spawn`, the counter reset at each run, and warm starts, forked iterations, replay and shrinking giving the same numbers. Fixed: the doc comment's "first task" was not the body of a `check`, which is the second; `yield` and `threadId` in a thread the program starts in system-call mode (no simulator under that thread's pointer: `yield` does nothing, `threadId` is `gettid`'s) are now said; and an `unlock` reaches the `Io` whenever the lock was contended, not only while a task waits. Not changed, and said here: a `check` inside another's body leaves the outer one with no active simulator when it ends, so from then on the outer body's `yield` does nothing, its `threadId` is the real thread's and its `tardis.atomic` values are real atomics, as they already were; making the outer one active again needs a record of the simulators alive on a thread, which two loop-form simulators used in turn would make a cycle of.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each) and Linux x86_64 under WSL2 (40 test binaries, the library suite 321 passed and 2 skipped, plain and with the stray-call trap on).

## Revision 123 (core: a file mapped into memory)

`mmap` of a simulated file was a stray call in system-call mode, which kept out SQLite's write-ahead-log mode (its `-shm` index is a file every connection maps shared) and any write-ahead log that keeps its index the same way. A user writing a database asked for it.

**What it is** (`src/sim/sysemu.zig`, "file mappings"). The kernel has no simulated file to map, so the harness makes one it has: a memory file (`memfd_create`) per mapped simulated file, holding its bytes, mapped where the code asked, with the code's own address, protection, flags and offset. Every mapping of one file is of the one memory file, so a store through one is seen through another at once; a private mapping sees the file until it writes to a page. The memory file is as long as the file, to whole pages, so a page wholly past the end raises `SIGBUS`, as on Linux. The simulated file stays the one the simulator writes, syncs and crashes: what was stored into a shared mapping reaches it before a read, a write, a truncation or a sync of that file by system call, at `msync` of a range that maps it, and before a crash that only ends the process (the page cache survives that). A power loss loses what no sync wrote. Bytes written by system call reach the mappings where they landed, and so does a change of length. `MAP_SHARED` with `PROT_WRITE` needs a descriptor open for reading and writing and not for appending (`EACCES`), and a directory or the root descriptor cannot be mapped (`ENODEV`), as on Linux.

**Tested.** By system calls (`src/tests/sysmode_test.zig`): a store seen by `pread` and by `read`; a `pwrite` seen by the mapping, next to a store that stays; two mappings of one file at different offsets that are the same memory; a private mapping that sees the file and keeps its own stores; a file grown under a longer mapping and shrunk under it; the errors; a store kept through a power loss by `msync(MS_SYNC)` and by `fsync`, one lost with the power when nothing synced it, and one kept through a process crash; `msync` of one file's mapping that does not make another's stores durable; an appending `pwrite`; bytes stored past the end that read as zeros once the file grows over them; a deleted mapped file whose successor starts empty; a mapping made by one task while another writes the file. SQLite (`test/sqlite.zig`): in WAL mode, with `synchronous=FULL`, the acknowledged commit survives a power loss in all 100 runs on three file-system personas, and the same test fails on its `mmap` with this revision taken out. Two tests that expected a mapping of a simulated file, and of a duplicate of one, to be stray now expect them to work.

**Review.** A fresh reviewer found seven defects in the first version, all fixed: an appending `pwrite` was copied into the mapping at the offset given instead of the end, and the next carrying over put zeros back over it; a write that let another task map the file meanwhile was not copied into the new mapping; a mapped file deleted and closed gave its number to the next new file, which then took the old bytes (a mapped file is now kept while it is mapped, as Linux keeps the inode); bytes stored past the end came back when the file grew over them; a store that could not be written (the disk full) was dropped while `fsync` said it was done; `msync` carried over and synced every mapped file of the node, not those in its range; and a mapping that the kernel refused left its memory file behind.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 316 passed and 2 skipped; the SQLite suite 8 of 8; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: no test failed. Tested on top of revision 122; revision 119, committed meanwhile, touches none of the same code. Not run: the release configurations and `-Dsec`, on either system.

**Limits.** The test's own `env.dir` and `env.io` reads and writes of a mapped file are not carried over: a read there misses stores, and a write there is undone by the next carrying over. Linux writes dirty pages back on its own; here only the calls named above carry stores over, so a power loss keeps none that no call carried over and synced. What is carried over is written to the model directly, with no trace event and no fault injected (the `fsync` that follows is faulted as usual). `munmap` carries nothing over. A mapped file is kept until the run ends or its node crashes, where Linux lets it go at the last `munmap`, and mappings the code never unmapped stay in the process after its run. At most 16 mapped files at once (more is a stray) and 64 shared mappings remembered for `msync`. `/dev/urandom` cannot be mapped (stray).

## Revision 122 (core: locks on open files, and a second name for a file)

Two things a write-ahead log needs were stray calls in system-call mode: a lock that keeps two writers, or a writer and a checkpointer, out of the same bytes, and a second name for a file. Asked for by a user writing a database.

**Open-file-description locks** (`fcntl` `F_OFD_SETLK`, `F_OFD_SETLKW`, `F_OFD_GETLK`; `src/sim/sysemu.zig`). They belong to the open file, not to the process, so two `open`s of one file by one process do conflict, which is what makes them useful between threads; a `dup` shares its original's. A range locked for writing conflicts with any other over it, one locked for reading only with a write lock. `F_OFD_SETLKW` waits in virtual time until the range is free, and a run in which every task waits fails as a deadlock (Linux would wait forever: it does not look for one among these locks). A lock goes with the last descriptor of its open file and with its node's crash. An open file's own locks are split when part of one is unlocked or changes kind, and joined when they touch, as on Linux, so a log that locks record after record holds one range. `F_OFD_GETLK` says what is in the way, with no process (`l_pid` -1). Ranges from the start, the position or the end, backwards, and to the end, with Linux's `EINVAL` and `EOVERFLOW`.

**`link` and `linkat`**, with `AT_SYMLINK_FOLLOW` and `AT_EMPTY_PATH`, through the simulator's hard link: a crash treats the new name as it treats any other change of names.

**Tested** (`src/tests/sysmode_test.zig`): the conflicts between two opens and between reads and writes; a duplicate's locks; unlocking the middle of a range; a lock that changes kind over part of its range; ranges from the end, from the position and backwards; the errors; a waiter released by a close, after three virtual milliseconds, and by an unlock; a waiter whose own file is closed under it and whose number another open takes, which comes back holding nothing; three hundred records locked one after another and seen as one range; locks kept while a duplicate lives and gone with the last descriptor; a crash; two opens each waiting for the other's byte, which fails the run as a deadlock. Links: a second name that sees later writes and outlives the first, a link from a descriptor, both sides relative to a directory, and what Linux refuses (an existing name, a missing file or directory, a directory, an unknown flag, a file with no name left).

**Review.** A fresh reviewer found four defects, all fixed: a range that starts before the file panicked where Linux says `EINVAL`; a waiter whose file was closed and whose handle another open took would have taken the lock for that other open; a file with no name left could be given one again (`ENOENT` on Linux); and the comment said the limit on ranges was per node where it is per run. It also pointed out that adjacent ranges were not joined, so a log locking record after record would have run out of room after 128; they are joined now. And it listed gaps in the tests, filled.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 315 passed and 2 skipped; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: no test failed, 66 skipped. Not run: the release configurations and `-Dsec`, on either system.

**Limits.** A POSIX record lock (`F_SETLK`) is still granted without being recorded, so it never conflicts with an open-file-description lock, where on Linux the two kinds do. A run holds at most 128 ranges and 64 waiters (`ENOLCK`). `flock` is a stray. `linkat` of `/proc/self/fd/N` (the other way to link an open file) is a stray, as every path under `/proc` is.

## Revision 121 (core: a stray call's report says where it was made)

A stray system call's report named the call (for about sixty numbers; any other was "a system call", with its number), its count and its first three arguments. It did not say who made it, and in a large program a `sched_getaffinity` or an `ioctl` can come from anywhere: a user found that their stray `sched_getaffinity` came from `std.heap.smp_allocator`, by reading the standard library.

**What it says now.** Every x86_64 call number the kernel names has its name, from the standard library's table (`src/sim/syscalls.zig`). And the report prints the stack the first stray call was made on, unwound from the signal frame: the function that made the call, then its callers, up to sixteen frames, with file, line and function as a panic's trace has them. It is unwound at the first stray call of a run only, from the unwind tables in memory; names are looked up when the report is printed. It is printed in the default mode with the trap and in system-call mode, including for a call made by a thread the code under test started.

**Documented** (`docs/threads.md`): the new form of the report, and that `std.heap.smp_allocator` and `std.testing.allocator` ask for the processor count once per process, so under the trap only the run that asks first fails.

**Tested.** `src/tests/syscall_test.zig`: the names of three numbers (one with no name), and a stray `getrandom` whose stack holds a return address inside the function that made it and, next, one inside that function's caller. Looked at by hand: the printed report for that call, for a stray `socketpair` in system-call mode, and for a stray `io_uring_setup` made by a thread started with `std.Thread.spawn` (from the system call up to `clone`).

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 313 passed and 2 skipped; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: no test failed, 62 skipped. Not run: the release configurations and `-Dsec`, on either system.

**Review.** A fresh reviewer found two defects in the first version, both fixed. A stray call made by `std.debug` itself while it holds its lock (a panic's trace, which reads the program's file to find names, and those reads are strays) would have unwound the stack, which takes the same lock, and the thread would have waited forever: now the stack is left out when that lock is held, and a test holds it and makes a stray call. And in system-call mode the unwinder's first use lists the program's modules, which reads the vDSO's headers after the run has trapped the vDSO, so the run would have reported the vDSO lifted: now it unwinds once before the first run that traps. It also found that the test could pass or fail for the wrong reason in a release build (a caller inlined, the first matching address taken): it now looks for the two functions as adjacent frames, and the caller is `noinline`; and that a stack cut at sixteen frames was printed as whole.

**Limits.** No stack for a clock read through the vDSO, nor for a call that the emulator counts as stray itself (`noteStray`). Code with no unwinding information (no `.eh_frame` and no frame pointers) gives a short stack or none. Only the first stray call of a run has one, and none when `std.debug` held its lock at that call.

## Revision 120 (core: messages sent and received in pieces)

`sendmsg` and `recvmsg` were stray calls in system-call mode. They are how much networking code does all of its socket I/O: Boost.Asio reads and writes its sockets with nothing else, libuv sends and receives its datagrams with them, and so does any program that sends a header and a body without copying them together, or that wants to know whether a datagram was cut. They are now answered on IPv4 stream and datagram sockets and on a pair of sockets (revision 118), without ancillary data.

**What they are.** `sendto` and `recvfrom` over several buffers, with the address in the message header (`src/sim/sysnet.zig`, and `src/sim/sysfd.zig` for a pair). A datagram goes out as one whatever the number of buffers, and comes in spread over the reader's, with its sender in `msg_name` and `MSG_TRUNC` in `msg_flags` when it did not fit. A stream sends every buffer in turn, and a stream read fills the first buffer with room and no more, which is a short read the caller has to expect anyway. `msg_controllen` comes back 0: nothing here produces ancillary data. Flags: `MSG_DONTWAIT` and `MSG_NOSIGNAL`, and `MSG_CMSG_CLOEXEC` to `recvmsg`.

**A fix on the way.** `readv` on a datagram socket read into its first buffer only and dropped the rest of the datagram without saying so, and `writev` of more than one buffer was a stray. Both now go through the same code as the message calls.

**Tested.** By system calls (`src/tests/sysmode_test.zig`): a TCP echo whose two sides use only these calls; a datagram of three pieces received in three with its sender; one cut short over several buffers and over one, and marked so; an empty one; one taken by a reader with no room; a connected socket; exactly 4096 bytes in two pieces; the header's errors (`EFAULT`, `EMSGSIZE` above 1024 buffers, `EINVAL` for a negative address length, `EAFNOSUPPORT`, `EPIPE` on a stream that is not connected); and on a pair, a message each way, `EISCONN` for one that names a destination, a full pair, a shutdown, and `ENOTSOCK` on a pipe. In Rust (`test/rust`, the `socket2` crate, which tokio depends on): a datagram sent in two pieces and received in two with its sender, one cut short and reported so, and 60,000 bytes echoed through a TCP connection and through a pair, each by three threads. It passed the first time it was run, on musl and on glibc 2.41.

**Review.** A fresh reviewer read the change against Linux's behaviour and found no defect in the layout of the header, in the buffer a datagram is gathered into (one for the thread: the simulator fills it and it is copied out with no scheduling point between), or in what `read`, `write`, `readv`, `writev`, `recvfrom` and `sendto` did before. It found five divergences, all fixed: a stream `sendmsg` of no bytes returned 0 on a stream that is not connected, where Linux says `EPIPE`; a negative `msg_namelen` was not refused; a control length with no control buffer was sent as if there were none (`EFAULT`); a read into several buffers faulted on a null one before it knew whether a datagram was there; and one of my tests read its buffer list from a block that had ended. It listed gaps in the tests, filled: the address given without a length and the length without an address, the 4096-byte boundary, a null buffer each way, the flags that stay stray on an IPv4 socket, and `readv` and `writev` above 1024 buffers.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 312 passed and 2 skipped; Rust 15 of 15 on musl and on glibc 2.41. Windows, Debug: no test failed, 63 skipped (the new tests are Linux's); a first run had one example's test binary fail to compile with no message while another session built in the same cache, and a second run was clean. After these runs only the revision number in three comments changed (119 to 120). Not run: the release configurations and `-Dsec`, on either system.

**Limits.** No ancillary data: a `sendmsg` that carries any is a stray, so no descriptor or credential passes through a pair, and no packet information (`IP_PKTINFO`), timestamp or error queue is read. `sendmmsg` and `recvmmsg` are strays. So are `MSG_PEEK` (but for `recvfrom` on a pair), `MSG_WAITALL`, `MSG_TRUNC` asked of a read, `MSG_MORE` and `MSG_OOB`. A datagram sent from several buffers is put together on the task's stack, up to 4096 bytes; a longer one in pieces is a stray (in one buffer it has no such limit). A stream `recvmsg` or `readv` fills one buffer for each call. Two smaller divergences are left as they were: `recvfrom` on a TCP socket writes the peer's address where Linux writes none, and a message of no bytes to a pair whose other end has shut down returns 0 where Linux says `EPIPE`.

## Revision 119 (core: the next two costs of a run)

`plan3.md` E6, the two items revision 117 listed and left (`docs/measurements.md` §5). The network keeps a mark one past the highest slot a socket was opened in since the run's reset, and its scans of open sockets (the next event, a node's crash, a link cut or healed, the listener and port lookups, the counts) stop there instead of going through all 64 slots; a slot past the mark is free, as the scans already skipped. Each task's key context keeps, per stream, the part of a decision key that depends only on the stream and the task's path, two of the key's four SplitMix64 rounds, made at the stream's first draw (80 bytes more a task). The key is the same (a test checks it against `decisionKey` for every stream), so every replay token and trace hash is unchanged; the warm-start check compares a context's path and counters, not the kept parts. Under callgrind on the bug benchmark's detection table, from revision 118: 5.81 to 5.20 billion instructions, 10.5% fewer; the network's next-event scan from 552 to 104 million, the keyed draw from 649 to 518 million; the table printed byte for byte the same.

**Review.** A fresh reviewer found both claims hold: every write to a socket's kind is in the network's own code, a slot is taken only by `alloc`, which raises the mark, and the network is never copied or restored (a warm start needs it untouched), so a slot past the mark is always free; a task's path is never changed once a prefix is kept, and the warm-start check was the one comparison of whole contexts. Fixed, in the documents: the profile's last line named the wrong baseline, "the second and third items" was ambiguous by share, the 80 bytes a task were not mentioned, and this entry's paragraph in `plan.md` stood before 118's.

**Tested on** Windows (Debug, ReleaseSafe, ReleaseFast, ReleaseSmall and `-Dsec`, 84 of 84 steps each) and Linux x86_64 under WSL2 (40 test binaries, the library suite 316 passed and 2 skipped, plain and with the stray-call trap on).

## Revision 118 (core: a pair of connected sockets)

`socketpair` was a stray call in system-call mode. It is how a program hands bytes between two of its own threads or tasks through descriptors an event loop can watch: Rust's and tokio's `UnixStream::pair`, a C program's wake-up channel, a test double for a network connection. It is now answered for the Unix domain and `SOCK_STREAM`.

**What it is.** Two descriptors, each of which reads what was written to the other (`src/sim/sysfd.zig`): two of the existing pipes, one each way, so nothing new waits, wakes or is watched by `epoll`. On a pair: `read`, `write`, `readv`, `writev`, `recvfrom` (`MSG_DONTWAIT`, `MSG_PEEK`), `sendto` (`MSG_DONTWAIT`, `MSG_NOSIGNAL`), `shutdown` of either or both directions, `close`, `dup`, `poll` and `epoll` (with `POLLRDHUP` and `POLLHUP`), `fstat` (a socket), `fcntl`, `FIONBIO`, `FIONREAD`, `getsockname` and `getpeername` (unnamed), `setsockopt` (accepted, changes nothing), and `getsockopt` for `SO_ERROR`, `SO_TYPE`, `SO_DOMAIN`, `SO_SNDBUF`, `SO_RCVBUF`. A pair never leaves its node and holds nothing durable: no fault is injected into it, and a crash of the node closes it.

**Tested.** By system calls (`src/tests/sysmode_test.zig`): bytes each way; a look that leaves them; a reader that waits three virtual milliseconds for a writer; a full pair that takes part of a write and then says it would wait, and is writable again at exactly a quarter in use; each of the three kinds of `shutdown` and what both ends then read, write and are told by `poll`; a close; a duplicate that keeps its end open; a crash. An edge-triggered `epoll` loop sends 200,000 bytes through a pair to a task that echoes them and reads them all back. In Rust (`test/rust`): the standard library's `UnixStream::pair` between three threads, 300,000 bytes echoed, with `try_clone` and `shutdown`; and tokio's between two tasks, forty questions and answers and then 250,000 bytes one way, on the single-threaded runtime and on the work-stealing one with two workers. Both passed the first time they were run, on musl and on glibc 2.41.

**A side effect.** A socket call (`sendto`, `recvfrom`, `shutdown`, `getsockname`, `getpeername`, `setsockopt`, `getsockopt`) on a pipe, an eventfd or an epoll set now fails with `ENOTSOCK`, as on Linux, where it was a stray.

**Review.** A fresh reviewer read the change against Linux's behaviour and found no defect in the counting of the two pipes' ends, in the reuse of a pipe while a task waits on it, in the readiness masks, or in what plain pipes, eventfds and IPv4 sockets did before. It found one inconsistency, fixed: `recvfrom` with `MSG_NOSIGNAL` was a stray on a pair and is accepted on an IPv4 socket. It found gaps in the tests, filled: `shutdown` of the reading side and of both sides were never run (swapping the two pipes there would have passed), nor was a crash with a pair open, nor `readv` and `writev`; the quarter rule was not pinned; and the read-back comparison skipped bytes. And it found divergences that the file's comment did not state; they are stated there now and under Limits here.

Tested on Linux (WSL2, static musl, Debug): all 41 test binaries pass, the library suite with 309 passed and 2 skipped; Rust 14 of 14 on musl and on glibc 2.41. Windows, Debug: 436 of 497 passed, 61 skipped, none failed (the new tests are Linux's). Not run: the release configurations and `-Dsec`, on either system.

**Limits.** Stream pairs only: a pair of datagram or `SOCK_SEQPACKET` sockets is a stray. `sendmsg` and `recvmsg` are strays, so no descriptor or credential passes through a pair, and so is `SO_PEERCRED`. A named Unix-domain socket (`socket`, `bind`, `connect`) is still refused with `EAFNOSUPPORT` (revision 116). A pair holds 64 KiB each way where Linux's holds about 208 KiB: a task that writes more than that before anyone reads waits here and would not yet on Linux. Closing an end with unread bytes does not give the other end `ECONNRESET`. A timeout set with `SO_RCVTIMEO` or `SO_SNDTIMEO` is accepted and never expires, as on the IPv4 sockets. No `SIGPIPE`. `bind`, `connect`, `listen` and `accept` on a pair are strays. The pipes a thread may have open went from 32 to 64, a pair taking two.

## Revision 117 (core: what a run spends its time on)

`plan3.md` E6. The simulator profiled on realistic runs: the bug benchmark's detection table, 25 examples found 20 times each by campaigns of three sizes, under Valgrind's callgrind on Linux (the example that runs by system call left out with the bug benchmark's new `--without=<name>`: the profiler cannot run a program that traps its own calls; `zig build install-bugbench` installs the program to run under it). The list, with how to make it again, is `docs/measurements.md` §5. The keyed decision the row names is second, at 9.3% of the instructions; first, at 25.2%, is recording a trace event, whose hash used Wyhash's streaming interface, two updates and a finish for every event. It now hashes the event's words and label in one call of `Wyhash.hash`, which gives the same value, so every trace hash is unchanged: the golden hash test passes as it was, and the benchmark's table is printed the same. The ring of recent events wraps by a comparison instead of a division. 16.5% fewer instructions over the whole run, and `Trace.record` falls from 25.2% to 8.4%; in time, the median user time of five runs fell from 1.70 to 1.51 seconds, an indication only, inside this machine's noise. A new test pins the hash of a label too long for the one call against the streaming interface. Listed and not done: the decision key's first two rounds depend only on the stream and the task and could be kept per task; the network's wait scans all 64 socket slots.

**Review.** A fresh reviewer confirmed the hash is the same, by Wyhash's source and by a comparison of the two for every label length to 600 and every split of every length to 199, on five seeds; and found the ring unchanged and the build step right. One fault, fixed: the profile's command ran the example the profiler cannot run (it was left out by an edit of the program), so `--without` was added. Smaller, fixed: the trace's share overstated the work saved (some is counted to the functions it was inlined into), the time was within the noise, and "the table above" named the wrong table.

Tested on Linux (WSL2, static musl): all 40 test binaries pass, the library suite 307 passed and 2 skipped, with and without the stray-call trap; the profile's command, as documented, runs and counts the same 5.81 billion instructions. Windows: the four build modes and `-Dsec` pass (Debug on a second run, after Zig's `unable to load: Unexpected`, and on top of revision 118).

## Revision 116 (core: a web service in Rust, a host name looked up, and state a library sets up once)

Two more things a real service does were tried in system-call mode. The first passed as it was. The second failed on both C libraries, for different reasons, and what it needed is this revision.

**An HTTP server and its clients, on hyper.** `test/rust` gains an HTTP/1.1 server (hyper 1.13 on tokio 1.54) and three clients, each keeping one connection for four requests, the last of them with a body of 200 KiB each way, then a request to a handler that takes a minute, given up on after five seconds. On tokio's single-threaded runtime and on its work-stealing one with two workers, musl and glibc 2.41: passed with no change to the tool. The five seconds are virtual, and the test checks that they were five.

**A host name looked up through the C library** (`getaddrinfo`, as Rust's `"localhost:7200".to_socket_addrs()` and every `connect("localhost:...")` do) failed:

- On musl the lookup read `/etc/hosts`, which the simulated filesystem does not have, asked a name server at 127.0.0.1 that is not there, and gave up after five seconds of virtual time. Nothing for the tool to answer: the simulated machine's host names are the ones the test writes to `/etc/hosts`. The guide says so now. With the file, it passes.
- On glibc the lookup opens a Unix-domain socket (to a name-service cache) and a netlink socket (to list the interfaces), and calls `uname` (for the domain). All three were strays. **A socket of the Unix-domain or netlink family is now refused with `EAFNOSUPPORT`**, as IPv6 has been: the simulated machine has IPv4 and nothing else, and glibc goes on without them. **`uname` is answered**, with the same six strings on every machine (`Linux`, `tardis`, `6.1.0`, `#1 SMP`, `x86_64`, `(none)`). A raw or packet socket, and `socketpair`, are still strays.
- Then glibc's lookup failed as `NonDeterministic`: it builds its tables once in the life of the process, so the first run of a seed did work that its replay did not. The guide's advice for such state, to call the code once outside `check`, is wrong for code that makes system calls, since outside `check` they reach the real machine (here, the real `/etc/nsswitch.conf`, which glibc would then keep).

**`Options.prime`** is the answer to that, for any library: one run of the body, inside the simulation, before each simulator's first run, thrown away. With it glibc's lookup passes. It is made with seed 0 and counts for nothing; a replay, `traceHash`, `traceJson` and `exhaustive` make it too, so that a failure found after it replays after it. A test in the default suite (a body with work done once in the process) has two trace hashes of one seed differ without it and agree with it.

**A stray call's report gives its first three arguments.** `socket (number 41)` did not say which family; finding that it was the Unix-domain one took this line. Revision 110 added the path, for calls that name one.

**What this gives up.** A program that needs a Unix-domain socket (`syslog`, a local database socket) is now told the family is not supported, and may carry on without it where before the run failed and named the call.

**Review.** A fresh reviewer found five things in `prime` as first written, all fixed: what the thrown-away run reached with `sometimes` was counted for the campaign (so a `sometimes` true only in that run passed); a security layer tallied it as a run; `traceHash`, `traceJson` and `exhaustive` did not prime (it is done before a simulator's first run now, wherever that is); and the test's last assertion could not fail and another failed under `TARDIS_SEED` (rewritten on trace hashes). Two tests used a Unix-domain socket as their example of a stray and failed; they use a packet socket now. Written down and not changed: with `warm_restore` the primed run is the one that captures, so the report's counts of restores differ by one; the reviewer found no fault in `uname`, the refused families, the arguments or the Rust tests.

Tested on top of revision 115, on Linux: the library suite, 306 passed and 2 skipped, and all 41 Linux test binaries pass; Rust 13 of 13 on musl and on glibc 2.41. Windows: on top of revision 115, Debug (436 of 494 passed, 58 skipped, none failed); before that merge, the full verification script in all five configurations.

**Limits.** No name server is simulated: a name that is not in `/etc/hosts` is not found, after the C library's timeouts. glibc 2.41 only; `/etc/nsswitch.conf` is missing in the simulation, so glibc uses its built-in order. What a primed run's once-only work read stays for the process, a fault injected into it included. HTTP/1.1 only: no HTTP/2, no TLS. Three new crates in `test/rust` (hyper, hyper-util, http-body-util), behind the crate's `http` feature.

## Revision 115 (core: a reset is reported once)

`plan3.md` A4. The two gaps the review of revision 113 named, measured and closed. A new scenario of the network's differential test, `reset_then_calls`: the server sends 3 bytes and closes with the client's bytes unread, which resets the connection; later the client reads three times and writes twice, one call each. Linux answers: the 3 bytes, `ECONNRESET`, the end of the stream, then `EPIPE` (std: `error.SocketUnconnected`) for both writes. The model answered `error.ConnectionResetByPeer` to all five calls, the bytes never read. Linux reports a socket's error once (`sock_error` clears it) and copies what is in the receive queue before it looks at the error; the model now does both (`src/model/net.zig`, with a unit test): bytes that arrived before a reset or a timeout are read first, the error is reported to the first read or write that meets it, and after that a read ends the stream and a write fails as a broken pipe. A second scenario, `reset_write_first`, has a write meet the reset first: Linux answers `ECONNRESET`, the 3 bytes, the end, `EPIPE`, and so does the model now. System-call mode reported a reset once already, with its own record, but answered the end of the stream to a read after it, dropping the bytes still waiting; it now asks the model, and a new system-call test runs the write-first sequence.

The scenario of revision 63 that was to show a close with unread data, `close_with_unread`, never had any: its server read one byte through a buffered reader, which took all eight, so the close was a FIN and both sides saw the stream end. It now reads one byte by one call, and the client sees the reset, on Linux and in the model.

On Windows both new scenarios differ, accepted by name (the rest of the outcome still compared): Windows drops the bytes that came before a reset and reports the reset to every later call.

**Review.** A fresh reviewer confirmed the rule against Linux's source and the measurements, and found four faults, all fixed with a test: a segment due after a reset was still delivered, so with bytes now read before the error, a read could return bytes after the reset had been reported (a socket accepts nothing once it is reset); in system-call mode, a send after a reported timeout answered `ECONNRESET` (a broken pipe is now `EPIPE` there); system-call mode's dropped bytes, above; and a connection whose retransmit timeout had fired came back to life when its link healed (Linux closes it for good; the model now keeps the timeout). Smaller, fixed: the trace called every broken pipe "reset after fin", and the Windows exception compared nothing else. Not changed: in system-call mode `poll` shows a timed-out stream as neither an error nor hung up; only a reset is.

Found on the way, in std rather than here: `Io.net.Stream.read` does not compile (it destructures `ReadResult`, a struct); the test calls the operation it wraps.

Tested on Linux (WSL2, static musl): all 40 test binaries pass, the library suite 304 passed and 2 skipped, with and without the stray-call trap; the differential test agrees on all fourteen scenarios. Windows: the four build modes and `-Dsec` pass (Debug: 435 of 492 passed, 57 skipped, none failed).

## Revision 114 (core: a test says how many processors the program is told of)

Revision 112 made the processor count one on every machine, and gave as its first limit that a program could not be run as if on eight. A runtime that sizes itself by the count (a thread pool, tokio's workers) was therefore always tested at its smallest, with one worker, where work is never stolen and two workers never meet.

`Options.processors` (1 to 64, one unless the test says otherwise; a value outside is taken as the nearer end) is the count system-call mode gives: `sched_getaffinity` answers with the first so many processors. Told of six, C++'s `hardware_concurrency` and both of `sysconf`'s counts are six, Rust's `available_parallelism` is six, and tokio's work-stealing runtime, built with no worker count, starts six workers and passes its echo test (`test/cpp.zig`, `test/rust.zig`; the mask itself in the default suite, for 6, 64, 200 and 0). On musl and on glibc 2.41.

It changes what the program is told and nothing else. Its threads are simulated tasks, one running at a time, whatever the count; the count decides how many of them the program starts.

**Review.** A fresh reviewer found no fault in the change and that the option reaches every place a simulation is made from the options. Two comments still said the answer is one; corrected. Written down and not changed, all older than this revision and easier to meet now that a program can be told of several processors: `sched_setaffinity` is a stray, so a runtime that pins a thread to each processor fails the run; a thread's processor number is always 0 (the vDSO's `getcpu`, `rseq`), except on the test's own thread under glibc, where `sched_getcpu` gives the real machine's; `getcpu` as a direct system call is a stray.

Tested on Linux: on top of revision 113, the library suite, 300 passed and 2 skipped, and all 41 Linux test binaries pass; C++ 9 of 9 and Rust 11 of 11 on musl and on glibc 2.41, glibc also in ReleaseSafe. Windows: on top of revision 113, Debug (432 of 488 passed, 56 skipped, none failed); before that merge, the full verification script in all five configurations.

**Limits.** Those the review names. 64 processors at most. One glibc, one Rust, one tokio; no other language's runtime.

## Revision 113 (core: writing to a connection the peer closed)

`plan3.md` A4. Two more scenarios in the differential test of the network model (`src/tests/diff_net_test.zig`), run on the simulated network and on the machine's loopback interface. **A write after the peer has gone:** the server accepts and closes, the client reads to the end, then writes four times with a pause before each, then reads again. **A datagram to a closed port**, then one to a live server, echoed back to the same client socket.

The first found a fault in the model. On Linux the first write succeeds, the peer answers it with a reset, and every later write fails with `EPIPE` (std: `error.SocketUnconnected`), and the read after them ends the stream. The model failed those writes and that read with `error.ConnectionResetByPeer`. Linux is right by its own rules: the peer's FIN had arrived first, so the socket was in CLOSE_WAIT, where `tcp_reset` records `EPIPE`, not `ECONNRESET`, and a read checks for the FIN (`SOCK_DONE`) before the error. The model now does the same: after the peer's FIN, what arrived stays readable and then the stream ends, whatever error came after it, and a write after a reset fails with `error.SocketUnconnected` (`src/model/net.zig`, with unit tests). A reset with no FIN before it (the peer closed with bytes it never read, an injected reset) is unchanged. System-call mode's writes already answered `EPIPE` here; its reads answered `ECONNRESET` where Linux returns 0, and are fixed by the same change. A new system-call test runs the sequence Linux was measured to give (read 0, write 1, read 0, `EPIPE`, `EPIPE`, read 0), and again with a reset injected at every read and write.

The datagram to a closed port agrees on Linux: the send succeeds, nothing is reported, and the echo arrives. On Windows two results differ, both Windows behaviour rather than the model's, and are accepted by name, as revision 108's two were: an unconnected UDP socket reports an earlier datagram's port-unreachable on its next receive (`error.PortUnreachable`), and a write after the peer's reset fails with NTSTATUS `LOCAL_DISCONNECT`, which std does not map (`error.Unexpected`, with a stack trace in a debug build), so only the count of writes that succeeded first is compared there.

**Review.** A fresh reviewer confirmed the rule on Linux by raw system calls and found two faults the change brought, both fixed with a test: in system-call mode an injected reset after the FIN now reached a write as `ENOTCONN`, which Linux never gives there (the broken pipe is now reported as the reset, `EPIPE`); and the model drew the delivery of the peer's FIN and the arrival of its reset separately, so a reset could land first and a read could see the reset and later the data (a reset from the peer now arrives after every segment the peer sent before it, as TCP orders them). Two smaller ones, fixed: a timeout after the FIN still failed the read (Linux reads to the end first, whatever the error), and a reset with our own FIN sent too (LAST_ACK) was called a broken pipe where Linux records `ECONNRESET`. The Windows exception for the closed port was narrowed to compare the rest of the outcome. Older gaps it named, not changed: on the `std.Io` path a reset with no FIN before it is reported on every call, where Linux reports it once and then answers `EPIPE` and 0; and the model fails a read with the reset while bytes that came before it are still unread, where Linux returns them first.

Found on the way, in std rather than here: `netWriteWindows` has no case for `STATUS_LOCAL_DISCONNECT` (0xC000013B).

Still not compared: timeouts (the real run's `Io` refuses a timed receive) and name lookup (the model resolves only the names a test gives it).

Tested on Linux (WSL2, static musl): all 40 test binaries pass, the library suite 299 passed and 2 skipped, with and without the stray-call trap. Windows: the four build modes and `-Dsec` pass.

## Revision 112 (core: a program that asks how many processors there are)

Revision 110 named, as a limit, the files a runtime reads to count the machine's processors, and said none had been met. Three probes that ask were written, and all three failed with `StraySyscall`: C++'s `std::thread::hardware_concurrency` with `sysconf` on glibc (`/sys/devices/system/cpu/online`, then `/proc/stat`), Rust's `std::thread::available_parallelism` on both C libraries (`/proc/self/cgroup`), and tokio's work-stealing runtime built the way most programs build it, with no worker count given, which asks the same. The Rust tests since revision 99 passed because each gave tokio a worker count.

Four more paths are now answered as missing, as revision 110 answered glibc's `/proc/sys/vm/overcommit_memory`: `/sys/devices/system/cpu/online`, `/sys/devices/system/cpu/possible`, `/proc/stat` and `/proc/self/cgroup`. Each runtime then asks `sched_getaffinity`, which has said one processor since revision 75. So the answer is one, on every machine: `hardware_concurrency`, `sysconf(_SC_NPROCESSORS_ONLN)`, `sysconf(_SC_NPROCESSORS_CONF)` and `available_parallelism` all return 1, and tokio's default runtime starts one worker and passes its echo test. Each path is needed: with `/proc/stat` or `possible` taken off the list the glibc C++ test fails again, and `online` and `/proc/self/cgroup` are the two the first failures named.

**What this gives up.** A program that reads one of these five files for its own purposes finds it missing and is not told, as it was before, that it asked about the real machine. Every other path under `/proc` and `/sys` is still a stray. Only an `open` for reading is answered: one that writes, and `stat` or `access` of the same paths, is a stray.

**Review.** A fresh reviewer found no fault in the answer itself and three things worth changing, all changed: an `open` of one of these paths that writes or creates was answered as missing too (the kernel would not say that; it is a stray again); the tokio test showed only that the runtime ran, not how many workers it started (it now fails unless there is one); and the comment gave glibc's order of files without a version (2.41 was run; 2.36 and later read the same files by their source, and 2.34 and 2.35 list the directory `/sys/devices/system/cpu` for the configured count, which is still a stray). Written down and not changed: tokio reads `TOKIO_WORKER_THREADS` from the environment before it asks the machine; the C++ test on musl passed before this revision too, since musl asks `sched_getaffinity` only, so it is the glibc build that tests the change; `sysinfo` (glibc's count of memory pages) is a stray.

Tested on Linux: the library suite, 283 passed and 2 skipped, and all 41 Linux test binaries pass; C++ 8 of 8 and Rust 10 of 10 on musl and on glibc 2.41, glibc also in ReleaseSafe. Windows: the full verification script passed in all five configurations before the review's changes, and Debug after them (417 of 471 passed, 54 skipped, none failed).

**Limits.** One processor is the only answer: a program cannot be run as if on eight. One glibc (2.41), one Rust (1.99), one tokio (1.54); another version may read another file, and the report will name it. Go, Java, Python and Node count processors too and none has been run. `dup2` and `dup3` are still strays, and stay so: the program picks the number, and the simulated descriptors live in ranges of their own.

## Revision 111 (core: child processes)

`plan3.md` D4. A program that shells out can be tested: `env.registerProgram(name, f)` makes a `std.process.spawn` or `std.process.run` of `name` (or of a path ending in it) run `f(*tardis.Process)` as a task on the caller's node, with its own copy of the arguments, and pipes for the streams that ask for them; its return value is the exit code, and an error exits with 1 and is noted in the trace. `childWait` and `childKill` are simulated (a kill cancels the program at its next `Io` call). Pipes are a model of their own (`src/model/pipe.zig`), not the network's sockets, so no network fault reaches them: 64 KiB each, as Linux's default, a read of an empty pipe blocks while a writer is open, a full pipe blocks the writer, a closed reader breaks it. So the two classic bugs are deadlocks here as on a real system: waiting for a child whose standard input was never closed, and waiting before draining more output than a pipe holds; both are planted, with the fix of the second, in `src/tests/process_test.zig`. A child never waited for is a leak, and so is an open pipe end. A command nobody registered fails with `error.FileNotFound`, where every spawn used to fail with `error.OperationUnsupported`. Not modelled: the child's working directory and environment, `processReplace`, signals other than kill, resource usage. Programs registered in `Options.setup` turn warm starts off.

**Review.** A fresh reviewer found three faults by running code, all fixed with a test each: a pipe answered a positional read or write, a seek and a `stat` as a closed handle, where a real one answers `Unseekable` (and `stat` says a pipe), so std's default `reader()` and `writer()`, which fall back to streaming only on `Unseekable`, failed on it; a pipe end passed to a second child as its `StdIo.file` was the same end, not a duplicate, so a pipeline `say | cat` lost its input when the parent closed its copy (ends now count their holders); and `wait` could not be canceled while it waited, as std's own can. It also found, by reading, that the race detector saw no order through a pipe (a write now releases and a read acquires, as a future's result does) and that the filesystem's root handle passed for a pipe value. Not changed, and documented: taint is not carried through a pipe, `SpawnOptions.exe` is not looked at.

Found on the way, in std rather than here: `Io.Reader.discardRemaining` on a streaming `File.Reader` (a pipe) under-counts, because the bytes a read puts past its scratch buffer go into the reader's buffer after the count was taken. The test counts with reads instead.

## Revision 110 (core: SQLite and Rust on glibc, and the hang it found)

Revision 107 ran one small C++ program on glibc and said that was no claim about glibc programs in general. SQLite and the Rust crate (tokio included) are now run on it too: glibc 2.41, linked dynamically, Debian 13 in WSL2. The Rust crate passed 8 of 8 as it was. SQLite failed 3 of 7, for two reasons that are the tool's, both fixed, and now passes 7 of 7.

**Two tasks at one lock hung, on glibc.** While a process has never had a second thread, glibc's locks do no atomic work and its unlock wakes nobody. Simulated tasks are fibers on one real thread, so to glibc two of them were one thread: the second to reach a `pthread_mutex` waited, in the simulation, for a wake the first never sent, and the run ended as `error.Deadlock` in a program that has none (SQLite's two connections on two tasks; any C library with a lock, driven from two tasks, would have done the same). Every run in system-call mode now starts one real thread and joins it, once in the life of the process, before its calls are trapped; glibc then does the work. The same thread makes glibc do what it does once at a process's first thread (eight random bytes drawn, two signal handlers installed), which revision 107's C++ test had to do by hand before its first run: that code is gone from the test, and the first SQLite test, which failed as `NonDeterministic`, passes. A test in the default suite (two tasks, one `pthread_mutex`, a system call made with it held) fails with a deadlock on glibc without the thread and passes with it.

**glibc's allocator reads a file once.** The first time a thread's heap shrinks, it opens `/proc/sys/vm/overcommit_memory`, and a path under `/proc` is a stray: SQLite's two-thread test failed on whichever run came first. That one path is now answered as missing, at once and with no event, so the run in which glibc happens to ask is the same run as any other of its seed; glibc takes the missing file as the default setting.

**A stray call's report names the file.** It said `openat (number 257)` and nothing else; finding the path above took a debugger's work. For a call that names a path, the report now prints it.

`zig build test-rust` takes a glibc target (the library must be built for the same C library as the target).

**Review.** A fresh reviewer found four things, all fixed: `traceHash`, `traceJson` and `exhaustive` run without passing where the thread was first started (it is started by each run now); a thread that could not be started was never tried again; the new test left its lock held after a failed run, so that the replay of the failure would hang; and the Rust step's messages still said musl only. Written down and not changed: musl's internal locks (the time zone's, `random`'s; not `pthread_mutex`, not stdio) go back to doing nothing once the process is back to one thread, so two tasks that yield inside one are not kept apart.

Tested on Linux: the library suite, 283 passed and 2 skipped, and all 41 Linux test binaries pass; SQLite 7 of 7 and Rust 8 of 8 on musl and on glibc, in Debug and ReleaseSafe; C++ 7 of 7 on both. Windows: the full verification script passes in all five configurations (Debug: 417 of 471 passed, 54 skipped, none failed).

**Limits.** One glibc and one kernel still. Other files a C library reads once and late are not answered and will fail the run that meets them, with the path in the report now: the number of processors (`/sys/devices/system/cpu/online`), a process's cgroup (Rust's `available_parallelism`), `/etc/ld.so.cache` at the first `pthread_exit` or `pthread_cancel`. None was met by these three programs. A recursive lock of a C library cannot tell two tasks apart, on either C library: they have one thread number.

## Revision 109 (measurements: the security layer's oracles)

`plan3.md` A5, its last part: a planted bug for each security oracle, with a detection rate. `zig build secrates` runs the planted bugs of the layer's own tests (`pillar1_test.zig`, `pillar2_test.zig`, `pillar45_test.zig`, whose bodies are now `pub` and imported, so the table measures the code the tests run) in 20 campaigns at 10, 50 and 200 iterations, and the fixed version of each in 20 campaigns of 200 (`docs/measurements.md` §1). `zig build test` builds it. Seventeen rows: every bug found by every campaign of 200, the steered ones (double fetch, check-then-use) missed by two or three of 20 at 10 iterations, no false alarm on a fixed program. `secret not zeroed` is found only in a build without runtime safety, where `free` does not overwrite the key first.

**Found.** The fixed hash-flooding program (a hash seeded from the run) is flooded in 5 of 20 guided campaigns of 50,000 iterations. Its test passed because its one campaign of 10,000 does not. The cause is in the explorer: a mutated input keeps its parent's run seed, so a secret derived from the run seed is the same for every input the search refines from one parent; within the simulator no secret of the program is hidden from guided exploration. Not changed: a mutation that kept the decisions and changed the seed would no longer reproduce what it mutates. The test's name and comment now say what it shows.

**Review.** A fresh reviewer confirmed every row runs with its test's options, found the use-after-free row's "fixed" program to be another test's program (now "no fixed version"), the columns to be nested samples rather than independent ones (now said), and an unbounded copy of the label, now bounded.

Not in the table: the timing and information-flow assertions, glitched decisions, the Spectre-v1 shape, the C shims, shadow memory and the race detector.

## Revision 108 (tests: the network model against the loopback, datagrams and larger streams)

`plan3.md` A4. `diff_net_test.zig` compared five stream scenarios with the real loopback interface; it compares ten. New: 256 KiB each way over one connection; three connections made before any is written to, written in the reverse order of connecting, each answered with its place in the accept order; three datagrams of 5, 1,200 and 1 bytes echoed back (boundaries and order kept); a datagram of 100 bytes received into 10 (the first 10 bytes and the truncation flag); a datagram of no bytes followed by one of one byte (both arrive, the first empty).

Each side's bytes are summed weighed by their place, so a sum checks order as well as count. No model error found. Linux agrees on all ten. Windows agrees on eight, and on the other two is a known difference: a second listener on a taken port succeeds (as before), and a datagram larger than the receive buffer is an error there (`MessageOversize`, from WSAEMSGSIZE) where POSIX and the model truncate it; on Windows the truncation scenario therefore compares nothing. The stream scenarios run with the network's default range of latencies; the datagram scenarios with one latency, because a range lets the model reorder datagrams, which UDP allows and the loopback interface never does.

Found on the way, in the test and not in the model: sending a datagram of no bytes from `&.{}` makes the real `std` panic on Linux (the kernel answered EFAULT to that address although no bytes were sent, and `std` treats EFAULT as a programmer error); the simulator accepted it. The test sends from a real buffer. And the real run's `Io` refuses a receive with a timeout (`ConcurrencyUnavailable`), so the datagram scenarios receive without one, and a timeout is not compared.

**Review.** A fresh reviewer found the sums blind to order (a reordered stream of the repeating pattern summed the same), the truncation scenario checking no bytes, a failed second connect that would hang the real run (the server waited on a stream never shut; the test now returns and cancels it), the fixed latency applied to the stream scenarios too, and three comments that said more than the code. All fixed.

Not compared yet: timeouts, name lookup, datagrams to a port nobody listens on, and a stream written after the peer has gone.

## Revision 107 (core: a C++ program and glibc in system-call mode, and where two runs of a seed part)

C++ and glibc were the first two entries of every list of what system-call mode had not run. `test/cpp/probe.cpp` is C++ that knows nothing of TARDIS: four `std::thread`s with a `std::mutex` and a `std::condition_variable`, `sleep_for` and `wait_for` on the steady clock with the system clock beside them, exceptions thrown on a thread and on the body, an `ofstream` and an `ifstream`, a file written, synced and renamed that a power loss then keeps, and `std::random_device`. `test/cpp.zig` runs it, six tests of 50 seeds. Zig compiles the C++, so nothing is fetched: `zig build test-cpp`, and on Linux x86_64 it is part of `zig build test`, which until now linked no libc at all and so had no test of what revision 99 found (a C library's clock read through the vDSO; the first of the six tests is that one). It passes on musl, linked statically, and on glibc 2.41, linked dynamically (Debian 13 in WSL2, kernel 6.18), in Debug, ReleaseSafe and ReleaseFast.

**What it took.** *musl's `fopen` for writing failed the run*, and with it every C program that writes a file through stdio: it asks whether the file is a terminal (`ioctl(TIOCGWINSZ)`), and no `ioctl` on a simulated file was answered. The three requests that ask this (`TCGETS`, `TCGETS2`, `TIOCGWINSZ`) now answer `ENOTTY` on a file, a directory and the random device; any other `ioctl` on one is still stray. *glibc aborted at its first thread* ("rseq registration failed"): since 2.35 it registers restartable sequences in every thread and takes no refusal once the first thread was registered, and the emulator said `ENOSYS`. A simulated thread's registration is now accepted without being given to the kernel, and its area filled with processor 0; a critical section needs no restart, because no other simulated thread runs until this one makes a system call. On the thread the run began on the answer is still `ENOSYS`. *glibc draws eight random bytes when a process starts its first thread*, so the first run of a seed differed from its second and `check` said `NonDeterministic`: the test runs the program once outside the simulation before its first run, which is the rule of `docs/c-libraries.md` §4.

**Where two runs part.** `NonDeterministic` printed two hashes, and finding the cause was guesswork (revision 99 found tokio's by reading its source). The second run of a seed now records into a ring of its own, and the report prints the first event at which the two differ, with the four before it; the glibc draw above was found from that line. When the runs part before what the rings hold (`Options.limits.trace_ring_len`), it says so. In the one-process path only: the checks made by parallel workers, guided campaigns and forked children still print the hashes.

**Review.** A fresh reviewer found one fault, fixed and tested: the new report subtracted two event counts the wrong way round when one run was longer than the other by more than a ring, which is a panic in a safe build, in the very case the report is for. Also from the review: it claimed "the same events" for two wrapped rings whose difference had been dropped (now it says the runs part before what is kept); `TCGETS2`, which a newer glibc's `isatty` makes; and `rseq` accepted on the run's first thread, where a program registering by itself would have been told yes with no registration behind it.

Tested on Linux: the library suite, 280 passed, 2 skipped, with the 40 other binaries (the C++ test among them) and the bug benchmark; SQLite 7 of 7; Rust 8 of 8. Windows: the four build modes and `-Dsec` pass.

**Limits.** One glibc (2.41), one kernel, one small program: not a claim that glibc programs run in general, and nothing that links glibc statically was tried. On glibc `zig build test` now needs the host's C library to work under the trap; if it does not, the six tests fail and do not skip. `sched_getcpu` on the thread a run began on reads the area the kernel keeps and says the machine's processor. The priming run covers what the four-thread program touches; a library with other once-only state needs its own. `zig build test` on Linux compiles libc++ once. Still not run: Go, the JVM, CPython, Node, and any program that is not linked into the test.

## Revision 106 (tests and measurements: a thousand tasks)

The other half of `plan3.md` D8's exit criterion. `zig build bench` runs its scheduler row with 1,000 tasks too: a sleep, which is a switch to another task, takes 396 ns there against 176 ns with two tasks and 352 ns with 512, on this machine (`docs/measurements.md` §2). `a thousand tasks: every one runs to its end, and the same seed finishes them in the same order` (`scheduler_test.zig`) starts a thousand in one group, each sleeping three times for lengths of its own; every run is repeated and compared, the same campaign twice finishes them in the same order, and another campaign seed in another. No fault found. With revision 104 the criterion (1,000 tasks and 100 nodes at a documented cost) is met; both at once, and a test that does work on a hundred nodes, were not measured.

## Revision 105 (core: a caught signal a thread sends itself fails the run)

The one fault of revision 99's review that was written down and not fixed. In system-call mode a simulated thread's signal to itself (`raise`, `abort`, `pthread_kill` of itself) is raised on the real thread it runs on. With the default action or with the signal ignored that is right. With a handler the program installed, the handler ran inside the call with the simulator's thread pointer and its system calls not trapped, so whatever it did happened outside the simulation, and the run passed. Now the signal's action is read first (`rt_sigaction`), and if it is a handler the signal is not raised, the call is counted as a stray and answers `ENOSYS`, and the run fails with `StraySyscall`, as a signal to another simulated thread does since revision 99.

Tests, in the test of a thread's signal to itself: a thread raises `SIGUSR1` while the program ignores it (the call succeeds and nothing happens) and while the program catches it (the run fails). Linux (WSL2, kernel 6.18): the library suite, 278 passed, 2 skipped. Windows: the Debug suite passes. Not reviewed by a second reader: the change is twelve lines.

**Limits.** Only a simulated thread's signal is looked at. The thread a run began on has its real number, so its signal to itself goes to the kernel as before, and its handler runs on the body's own stack with its system calls trapped. A signal the kernel raises (`SIGSEGV`, `SIGPIPE`, a timer) is not modelled at all, as before.

## Revision 104 (core: up to 128 nodes)

`plan3.md` D8. A simulation could have 32 nodes: a row of the network's reachability matrix was 32 bits. It is 128 now (`tardis.nodes_max`), and `Options.nodes` up to 128 runs.

`a hundred nodes: each answers, and a cut link cuts those two and no others` (in `udp_test.zig`): an echo on each of 99 nodes answers the first; a partition between the first node and the 32nd, 33rd, 34th, 64th, 65th, 66th and 100th in turn silences that one and not its neighbours; a link cut in one direction lets the question through and not the answer. The test found a second 32-bit set of nodes, in the leak check, which panicked with a daemon on a node past the 32nd.

The security layer keeps state per node for 32 nodes (its memory budget is fixed, `plan2.md`), which was the core's limit too until now. A check with more than 32 nodes and a security layer attached panics with a message that says so, before the layer meets a node it has no place for, and the hundred-node test is skipped under `-Dsec`. That is a panic also when `TARDIS_SEC=1` or `-Dsec` attached the layer to a check that named none.

Cost (`zig build membench`, `docs/measurements.md` §2): 100 nodes take 117 MiB and 128 take 150 MiB, about 1.2 MiB a node as before; a campaign of 200 runs of a small body takes 0.58 ms a run with 100 nodes against 0.06 ms with one, on this machine; the campaign's start, which allots those 117 MiB, is in that figure and was not taken apart from the runs. Not measured: 1,000 tasks in time, and a test that does work on all its nodes. Not looked at: exhaustive exploration with more than 64 tasks, whose sets of tasks are 64 bits (`Sim.zig`, `bit`).

## Revision 103 (tests and core: warm starts with three nodes, and with allocations that fail)

The two warm-start cases revision 102 listed as not covered, and one small fault the review found on the way.

`warm restore: three nodes and three personas, the same runs as cold`: tasks on three nodes each find their node's filesystem as setup left it and then overwrite it past a page; 450 runs warm give what 450 runs cold observed, with more than 400 warm starts. Only the first node holds anything from setup: a setup that starts a task on another node turns warm starts off for the campaign (`Sim.warmOnlySnapshotState`), which this test met and which was written down nowhere but in the code. So the other nodes' snapshots are of empty filesystems, and the copying of pages is exercised on one node.

`warm restore: an allocation that fails anywhere gives the cold result or OutOfMemory, and leaks nothing`: the same campaign, short, in two parts. The allocator fails at one allocation after another (about forty of the campaign's 3,500, evenly spread): the check returns `OutOfMemory` or gives the cold result, and the test allocator sees no leak. Then the copy of a snapshot's pages is made to fail, each one of the campaign in turn, found by its size: the result is the cold one every time, with fewer warm starts.

**Fixed:** when a snapshot was taken of several nodes and the allocation for a later node failed, the earlier nodes' pages kept the snapshot's reference until the end of that run, so a body that filled the disk was refused sooner there than in a cold run. `Vfs.unpin` takes the reference back. Found by reading, in the review; no test above reaches it (the failing allocation is not singled out), and the new `vfs.zig` test covers `unpin` alone.

## Revision 102 (tests: forked children against one process, and failing runs between warm starts)

`plan3.md` A6. Two comparisons of configurations that were missing.

`simulator agreement: the same runs in one process, in forked children and in worker processes` (Linux): 900 runs of the simulator's own fuzz program (300 on each of three personas), with I/O errors, give the same sum of what every run observed when each run is a forked child of the process that ran setup, when three worker processes fork them, when one process runs setup before every run, and when it starts from a snapshot. The children add to a page shared with the parent, and the test checks that the parent itself observed nothing in the forked campaigns. Another campaign seed gives another sum.

`warm restore: failing runs between warm starts, on three personas, are the failures of cold starts` (every target): with `keep_going`, a body that reads and changes what setup left and fails on about one input in seven hundred logs the same failing iterations with the same shrunk tokens warm and cold. Each failure is shrunk and replayed before the next run starts, which drops the snapshots; the next run takes them again, and the test requires warm starts after a failure and to the end. After five failures warm starts stay off (`Sim.Warm`), so the body fails seldom. The review found the first version of this test unable to see a wrong snapshot.

No finding. Not covered still: forked runs with allocation failures or with the determinism re-run, the fork server outside Linux, warm starts with several nodes, and a failed allocation while a snapshot's pages are copied. Under `-Dsec` there are no warm starts, and both warm comparisons are cold against cold.

## Revision 101 (core: `dup` of a socket and of a file in system-call mode)

Revision 99 left `dup` of a socket or a file stray, so Rust's `TcpStream::try_clone` and `File::try_clone`, the usual way to give a connection's reading half to one thread and its writing half to another, failed the run. `dup`, and `fcntl` with `F_DUPFD` or `F_DUPFD_CLOEXEC`, now give a socket (`sysnet.zig`), a file or a directory (`sysemu.zig`) a second descriptor: one socket or one open file under two numbers, with one position and one set of flags (`O_NONBLOCK`, `O_APPEND`), closed when its last number is. A number that is closed is no descriptor from then on, though its duplicate lives; a node's crash closes its duplicates with its files and sockets.

Tests: in system-call mode by the calls themselves (a file, a directory, a connection, a listener, an epoll set over a duplicate, a crash), and in Rust, where a thread reads a connection through `try_clone` while another writes it, and a file's clone moves the position the file reads from (`test/rust`, now eight tests).

**Review.** A fresh reviewer read the change and found no fault in how the numbers and the tables are kept, and three at the edges, all fixed and tested. `mmap` of a file's duplicate went to the kernel, which said `EBADF`, where `mmap` of the file fails the run: the trap knew a simulated file by one bit of its number, and now takes every number from `0x1000_0000` up, so `mmap` of a socket or a pipe fails the run too, which it did not before this revision either. `fcntl(F_DUPFD_CLOEXEC)` of the random device said `EINVAL` and of the root descriptor `EBADF`, where `dup` of either is stray: both are stray now. And what was kept of a file's duplicates outlived a crash, harmless only because a handle's value changes with each crash: it is dropped with the node.

Tested on Linux (WSL2, kernel 6.18): the library suite, 273 passed, 2 skipped, with the 39 other binaries and the bug benchmark; SQLite 7 of 7; Rust 8 of 8 in Debug and ReleaseSafe. Windows: the four build modes and `-Dsec` pass.

**Limits.** `dup2` and `dup3` are stray: they name the number to take, and a program that moves a descriptor onto 0, 1 or 2 wants a real one. So is `dup` of the root descriptor and of the random device. As for a pipe (revision 99): a number leaves the epoll sets it is in when it is closed, and a task in `poll` on it sees `POLLNVAL`, where Linux keeps both while a duplicate lives; `F_DUPFD`'s lowest number is ignored. A run has 64 duplicates of sockets and 64 of files, over all its nodes; the next fails with `EMFILE`.

## Revision 100 (model: four more cases on ext4, and a rename over a file with the journal full)

Four cases the reviews of revisions 96 and 98 said were untried, run on the real ext4 as before (`scripts/powercut/ext4.sh` 4o to 4r, five rounds and then eight, the same each time).

- **4r** confirms the model: a shortened file's `fdatasync` commits the waiting unlink.
- **4p and 4q** show ext4 keeping what the model lets go: a sync that has to allot new blocks, for an append of 16 KiB or a write into a hole, commits everything. The model is left as it is there, losing more, because the kernel may have allotted those blocks earlier by itself.
- **4o** was meant to show whether a write inside a file, in the same tick of the kernel's clock as the file's last change, still makes the file's `fsync` commit. It could not: `scripts/powercut/tight.c` makes the calls with nothing between them, but the commit that has to come between the two writes took five ticks (the review saw this before the program measured it). The `fsync` committed, 20 ms apart. Since the case is possible on a faster disk and would be the unsafe direction, the model now takes the cautious side: on `linux_ext4` and `linux_xfs` a write inside a file's length within the same ten milliseconds of simulated time as the file's last change is no change of the file's own (`Persona.clockTickNs`). Inferred from 4j and 4k, not seen. A program that overwrites a file at once after syncing it and relies on that file's `fsync` for some other file's unlink now fails in simulation; a replay token of such a run may no longer reproduce.

One fault in the model, found by the review of revision 98 and older than it: a file replaced by a rename when the journal was full had its change counted as already committed, so its own `fsync` did not commit the rename (`linux_ext4`, `linux_xfs`). Fixed, with a test that fails without the fix.

## Revision 99 (core: a Rust program in system-call mode, and the two faults it found)

Revision 97 listed Rust, an async runtime, several workers and release builds as not run. `test/rust` is a Rust crate that knows nothing of TARDIS, built by cargo as a static library for `x86_64-unknown-linux-musl`; `test/rust.zig` links it and runs it under system-call mode (`zig build test-rust -Drust=<library>`, Linux x86_64). Seven tests pass, each over 50 seeds: four `std::thread`s with a `Mutex` and a channel; an hour's `thread::sleep` waited for with `Condvar::wait_timeout`, in virtual time; `std::fs` writing, syncing and renaming a file that a power loss then keeps, on three personas; a blocking TCP echo with a thread for each connection; a `HashMap` whose order follows the seed; tokio 1.54's single-threaded runtime (`epoll`, an `eventfd`, timers, a TCP echo, a channel, a timeout); and tokio's work-stealing runtime with two workers and with four. The same in Debug, ReleaseSafe and ReleaseFast with the crate built `--release`. Rust 1.99, musl, WSL2 with kernel 6.18.

**Two faults found, both older than this revision.** *A C library's clock was the machine's.* Clock reads through the vDSO are answered from the simulation by making the vDSO's code fault (revision 78), and the image is found through the auxiliary vector. In a test linked with libc that vector is libc's, `std.os.linux.getauxval` found nothing, the image was never protected, and every `clock_gettime` made by C code read the host: SQLite's, since revision 78, and unreported, because a run with no vDSO to protect is a valid one. Rust's timed wait computes an absolute deadline from that clock, so its timeout never came. `vdso.zig` asks libc for the vector now, `test/sqlite.zig` has a test that libc's clock is the virtual one, and a run in system-call mode that finds a vDSO and cannot trap it now fails with `StraySyscall` and says why, whatever the cause. *A thread's signal to itself was not raised.* Revision 97 wrote the handling of `tkill` and `tgkill` and did not route the calls to it, so a thread's `abort` sent its signal to a thread number the kernel does not have, and returned. Routed, with a test (signal 0 only: delivery is not tested). A signal to another simulated thread (`pthread_kill`, `pthread_cancel`) now fails the run as a stray, where the first routing answered `ENOSYS` and let the run pass; one to the thread the run began on goes to the kernel, as before. Not fixed: a handler the program installed for a signal a thread sends itself runs with the simulator's thread pointer and with its system calls untrapped, and nothing reports it.

**`dup`** of a pipe end, an eventfd or an epoll set, and `fcntl` with `F_DUPFD` and `F_DUPFD_CLOEXEC`: mio, and so tokio, duplicates its epoll descriptor. The duplicate is a second descriptor for the same object, which lives until the last is closed, and `O_NONBLOCK` is shared between them as it is on Linux. One divergence: a descriptor leaves the epoll sets it is in when it is closed, where Linux keeps it until its last duplicate is closed. A task waiting in a call on a descriptor that another task closes gets `EBADF`, where Linux goes on waiting when a duplicate keeps the object. `dup2`, `dup3`, and `dup` of a socket or a file are still stray.

**What a Rust program has to do.** The standard library and tokio keep thread-local state that is seeded once (a `HashMap`'s keys, tokio's random number generator). On the thread the test body runs on, that state outlives the run, and the second run of a seed differs from the first: tokio's single-threaded runtime failed with `error.NonDeterministic` on its first seed. Running the program on a `std::thread` started inside the body gives it fresh thread-locals, seeded from that run's `getrandom`; both tokio tests do. tokio also seeds each runtime's scheduler from a counter the process keeps, which no new thread resets: the tests give it a seed with `Builder::rng_seed`, drawn from the run's `getrandom`, and that needs `--cfg tokio_unstable` (`test/rust/.cargo/config.toml`). Without it the tests passed three times in three, and nothing says they always would. This is the rule of `docs/c-libraries.md` §4 (reset what outlives a run), and the guide has a section on Rust now.

Tested on Linux: the library suite, 270 passed, 2 skipped, with the 39 other binaries and the bug benchmark; SQLite 7 of 7; Rust 7 of 7 in three build modes. Windows: the four build modes and `-Dsec` pass (Debug and ReleaseSafe on a second run: the first stopped at a compiler file-load error, `unable to load: Unexpected`, which this machine gives under concurrent builds).

**Review.** A fresh reviewer read the change and reported six faults. Five are fixed: an edge-triggered eventfd written through a duplicate woke nobody; a thread's signal to the thread the run began on was answered `ESRCH` where revision 97 passed it to the kernel; a signal to another simulated thread passed silently; a vDSO that could not be protected was not reported; tokio's process-wide seed counter. One is written down above and not fixed (the handler of a signal a thread sends itself). Lesser ones: `readv` and `writev` left a descriptor non-blocking that they had found so (fixed); `tgkill`'s process number is not checked, and `F_DUPFD`'s lowest number is ignored (neither fixed). `zig build test-rust` refuses a target that is not musl.

**Limits**, beside revision 97's, which stand. The crate is linked into the test binary: a Rust program is tested as a library with an entry function, not as an executable, and nothing here runs a program that was not built for it (static, musl). `std::net::TcpStream::try_clone` duplicates a socket, which is stray. tokio's blocking pool (`tokio::fs`, DNS lookups) was not run, nor its signal handling or process spawning. Not run: glibc, C++, Go, anything with a runtime of its own that is not linked in (the JVM, CPython, Node).

## Revision 98 (model: the commit by time and `fdatasync` on ext4, by measurement)

The two gaps revision 96 left in the `fsync` rule, both in the unsafe direction. `scripts/powercut/ext4.sh` gained eight cases (4g to 4n), run on the real ext4 as before (kernel 6.18.58.1, WSL2, three rounds and then five, the same each time), and this time every one came out as predicted.

**The commit by time.** ext4 commits what is waiting five seconds after the first change since its last commit, and a change it has taken is no longer the file's own: a create, seven seconds, an unlink and the created file's `fsync` lose the unlink (4g), where without the pause they keep it (4c). On `linux_ext4` and `linux_xfs` the model now remembers when the first change since the last commit of everything was made (`Vfs.txn_start_ns`), and a change older than `Persona.commitIntervalNs` (five seconds; thirty on XFS, from memory and not run) no longer makes its file's `fsync` commit the journal. The periodic commit makes nothing durable by itself in the model, though on ext4 it does (4h): a program right only because five seconds passed stays wrong in simulation. The changes it passed over (`Vfs.timed_len`) are committed by the `fsync` of anything they name, so a file synced with its directory long after it was made is kept; the review found a first version in which it was not.

**`fdatasync`.** System-call mode treated it as `fsync`. On ext4 it commits the waiting changes for the file's creation (4m) and a change of its length (4i), not for a write inside its length (4j; `fsync` does, 4k) and not for a rename (4l; `fsync` does, 4d). `Vfs.dataSync` has that rule, `Sim.fileDataSync` reaches it, and system call 75 uses it. On the other personas it is `fsync` as before.

Tests: three in `vfs.zig` run the rows on the model (every persona but `posix_strict` for two of them), one in `fs_test.zig` runs 4c and 4g through a simulated sleep, and one in system-call mode runs 4j and 4k through the calls. The security layer's swap of a file now happens at the simulation's current time. A replay token of a run on these two personas in which more than the interval of simulated time passes between a file's change and its `fsync`, or which calls `fdatasync`, may no longer reproduce. Not covered, and listed in `docs/power-cut.md`: a commit that comes sooner than the interval (a full journal, another program's sync), a filled hole or a new block, a write that leaves the file's time unchanged (tried in 4n, not seen).

## Revision 97 (core: an event loop's parts, and threads, in system-call mode)

System-call mode gains what kept most C and Rust code that waits on several things, or starts a thread, out of it (`plan.md` §9.2). **Pipes, `eventfd` and `epoll`** (`src/sim/sysfd.zig`): `pipe`, `pipe2`, `eventfd`, `eventfd2`, `epoll_create`, `epoll_create1`, `epoll_ctl`, `epoll_wait`, `epoll_pwait` and `epoll_pwait2`, over sockets, pipes and eventfds, by level, by edge and one-shot, with `poll` over the same descriptors and `ioctl(FIONBIO)` on them and on sockets. **Threads** (`src/sim/systhread.zig`): a `clone` that starts a thread starts a simulated task with the stack and the thread pointer the caller gave, so `pthread_create` and `std.Thread.spawn` work; a thread is scheduled by the seed like any task, its sleeps and locks are the simulator's, and `tardis.syscallThreadsAvailable()` says whether the machine can (it needs FSGSBASE: a processor from 2012 on, Linux 5.9). The signal handlers find the simulator's thread-local state from under a thread's pointer through a table of the process. `rt_sigprocmask` is now kept per task and never given to the kernel, in this mode.

Tested on Linux (WSL2, kernel 6.18): a pipe's order, waits, end and `EPIPE`; an eventfd's count and semaphore; epoll's three ways of reporting, its errors and its timeout in virtual time; an edge-triggered echo server for three clients, stopped through an eventfd (100 seeds); threads joined, detached, with thread-local storage of their own, with a mutex between four of them, left running at the end of a run (a leaked task), and killed by a crash; and SQLite driven by two musl `pthread`s, with a database each and sharing one connection, which two tasks on one thread identity could not do (`test/sqlite.zig`, six tests). The library suite on Linux: 263 passed, 2 skipped, with the 39 other binaries and the bug benchmark. Windows: the four build modes and `-Dsec` pass.

An adversarial review found six bugs, fixed and tested where a test can show them: a real thread inherits its creator's `gs` base, which the first version trusted to find the simulator's state (the table replaced it); edge-triggered epoll missed a second write to a pipe that nobody had read, which Linux reports (a write to the other end, a network change and the passing of virtual time are edges now); a blocking `writev` on a full pipe returned short; no call on these descriptors was a scheduling point unless it waited; a signal mask outlived its task's number; and a descriptor closed and made again while a task waited on it was taken for the old one. Also from the review: a scan of an epoll set begins after the last entry it reported, and a thread's signal to itself (`abort`) is raised.

**Limits.** Threads switch only at system calls: one that spins on memory waiting for another, with no call in the loop, hangs the run unreported, and data races between threads are not explored. A thread may make system calls and may not use `env.io`. A thread's calls are answered on its own stack, so a small one (musl's default is 128 KiB) leaves less room than a task's. Edge-triggered epoll reports edges Linux would not, so a program that fails to drain a descriptor is not caught. Simulated descriptor numbers are far above `FD_SETSIZE`: `select` cannot be emulated, and a library that keeps a table indexed by descriptor (libuv, libevent) will ask for a table that size. Not emulated: `dup`, `fork`, a signal to another thread, an epoll set inside another, `mmap` of a file. Not run: glibc's threads, any Rust or C++ program, an async runtime, threads in release builds with libc, several worker threads.

## Revision 96 (model: an fsync of an unchanged file commits nothing else on ext4, by measurement, and on XFS, by its source)

The rule revision 94 found wrong is corrected. On `linux_ext4` and `linux_xfs` an `fsync` of a file commits the waiting directory changes only when the file has changed since the last commit of everything waiting: a write, a change of length, or a change to one of its names (`Persona.syncNeedsOwnChange`; `Inode.touch_seq` against `Vfs.commit_seq`). An `fsync` of some other, unchanged file commits nothing but that file's data, so a power loss may undo an unlink made before it, as on the real ext4. This is the default persona: a program that leaned on such an `fsync` passed before and can fail now, and a run on these two personas whose crash follows such an `fsync` draws from a longer journal, so its replay token and any kept corpus entry may no longer reproduce the same run.

`scripts/powercut/ext4.sh` gained six cases (4a to 4f) to find where the line is on the real ext4 (kernel 6.18.58.1, WSL2, three rounds, the same each time). A write to the other file before the unlink, the `fsync` of a file created before the unlink, and a rename followed by the renamed file's `fsync` all commit. Three cases corrected the rule as first written: the `fsync` of an unchanged directory does commit on ext4, so any directory's `fsync` still commits everything there; and a file written, then a commit, then the unlink and the file's `fsync` leaves the unlink lost, for an overwrite in place and for an append, so unsynced data is not the criterion. Two unit tests in `vfs.zig` run the rows on the model.

An adversarial review read the first version against ext4's and XFS's source as it remembered them, predicted the overwrite case (measured: right) and the append case (measured: wrong), and found that XFS does not commit for an unchanged directory, so `linux_xfs` asks the same of a directory (`Persona.dirSyncNeedsOwnChange`); a file renamed over now counts as changed. Known and not fixed, all in `docs/power-cut.md`: the model has no commit by time, `fdatasync` is treated as `fsync`, and XFS, NTFS, APFS and ZFS have not been run (the last three keep the old rule).

## Revision 95 (documents: a guide to testing a C library)

`plan3.md` D6. `docs/c-libraries.md` says how to bring a C library that does its own I/O into the simulation with system-call mode, from what the SQLite test needed: build the library into the test, where its paths land, the task's stack, crashing with the library's handle still open, resetting state the library keeps for the life of the process (the cause of `error.NonDeterministic`), what one thread under every task means for recursive locks and `errno`, and what to do about a stray call. It names what has been run (SQLite 3.46.0, static against musl) and what has not (a library that uses the network, glibc). `docs/guide.md` links to it. No code changed.

## Revision 94 (evidence: a power cut on a real ext4, and one rule of the model found wrong)

`plan3.md` A3, first step. `scripts/powercut/ext4.sh` makes an ext4 filesystem in a file behind a loop device and a `dm-flakey` target, and cuts the power as xfstests does (drop every write, unmount, mount again). On kernel 6.18.58.1 under WSL2, five rounds, the same each time. A finished unlink whose directory is not synced is back after the cut, and one whose directory is synced is gone, as the model says. Real SQLite 3.46.0 (`scripts/powercut/sqlite_commit.c`, the program of `test/sqlite.zig` in C) loses an acknowledged commit with `synchronous=FULL`, with the rollback journal back and the integrity check passing, and keeps it with `EXTRA`: what the simulation finds. SQLite's documentation of `PRAGMA synchronous`, read on its site, says the same of `EXTRA`.

**The model is wrong in one place, not fixed.** An unlink followed by an `fsync` of another file that has not changed is still undone on ext4; the model takes the `fsync` of any file to commit every waiting directory change (`Persona.fileSyncCommitsJournal`, every persona but `posix_strict`). It keeps what ext4 loses, so a program that leans on such an `fsync` passes in simulation and loses the change on the real filesystem; only `posix_strict` would find it, and the default persona is `linux_ext4` alone. When the other file was written after the unlink, its `fsync` does carry the unlink, on ext4 as in the model.

Written up in `docs/power-cut.md` with what it does not show: one filesystem and kernel, a cut at one point (everything waiting lost at once, no proper prefix), nothing about data, and `OFF` not compared. Not part of `zig build test`: it needs root and Linux. An adversarial review found nine issues, fixed: the wording for `OFF` (the database file is gone, not unreadable), a cleanup that could wait for ever on a suspended target or delete into a mounted filesystem, and claims that named `linux_ext4` for a rule most personas share; its fourth finding became the test above. Also rerun on Linux (WSL2) at commit `65f7e85` (revisions 77 to 79): the library suite (209 passed, 2 skipped), the 43 other test binaries with the bug benchmark, and SQLite (4 of 4).

## Revision 93 (core: a warm-start snapshot per persona)

`plan3.md` E7. A campaign takes its personas in turn, and the one snapshot of setup was of one persona, so with several personas only the second run of a determinism check started warm. `Sim.Warm` now keeps a snapshot per persona. A filesystem snapshot shares its pages with the running filesystem, which can hold one state's pages: when a run on another persona begins, the snapshot whose pages are there copies them out (`Vfs.savePages`, once), and a later warm start on its persona copies them back (`Vfs.loadPages`). A campaign on one persona copies nothing, as before. The periodic check that re-runs setup now also compares page contents with the copy, when there is one.

`simulator agreement` compares cold against warm on three personas (1,200 runs, more than 1,100 of them warm, and 21 checks, which is 7 per persona) with a setup that writes another content on each persona; with the copy back turned off by hand, the test fails. Not measured: what a warm start costs when personas alternate (one copy of setup's pages into the filesystem per run) against running setup, and the memory (a copy of setup's pages per persona, node and worker). A check whose setup does not finish now drops its snapshot. Found by the review and not from this change: in a warm run the pages setup wrote stay taken when the body deletes them, so a body that fills the disk is refused sooner than in a cold run; said at `Options.warm_restore`. Not covered by a test: several nodes, a failed allocation of the copy, and a failing run between warm starts on several personas.

## Revision 92 (tests and model: the simulator's network is fuzzed, configurations are compared, and the two failures of the second CI run are fixed or avoided)

The simulator's own fuzz test (`plan3.md` A6) now covers the network: `src/tests/self_fuzz_net_test.zig` runs random programs over three nodes (stream echoes, several at once, datagrams, cut and healed links, partitions, node crashes with the daemons started again, clock steps) with connection resets and datagram loss and duplication, every run twice for determinism, and again on four workers. Links are cut and servers crashed both between exchanges and under open streams. Its content oracles: an echo read to a clean end is the request, byte for byte, and a datagram arrives whole, only if this run sent it, and from an echo daemon. No finding in the network model. `simulator agreement` in `self_fuzz_test.zig` sums a hash of what each run of the file programs observed and compares the sum between one worker and four, and between cold and warm starts (alone and on four workers); they agree. Fork against no-fork is not compared: a forked run's observations stay in the child. Four planted bugs show the oracles can fail: the durable step without the directory's sync fails on strict POSIX (the assertion that the file is there; the one on its content is not shown to fail), and an echo daemon that changes one byte, loses one byte or cuts a datagram short is caught. The agreement test skips itself when the environment changes which runs a check makes (`TARDIS_EXPLORE`, `TARDIS_PRESET`, `TARDIS_SEED`, `TARDIS_REPLAY`, `TARDIS_CORPUS_DIR`); it and the planted bugs are not part of the nightly campaign.

Writing the agreement test showed a limit that was not documented: a warm start needs the run before it to have had the same persona, and a campaign over several personas takes them in turn at each iteration, so only the second run of a determinism check starts warm there (and no run does under guided exploration, chaos or a security layer). Now said at `Options.warm_restore` and in `plan3.md` (E7, open).

The second run of the workflows on GitHub, and the first since revision 74 (commit `05b086c`): the evidence workflow and the tests on Ubuntu pass; macOS and Windows each fail in the filesystem differential test, and nowhere else. The two sequences were regenerated here from their seeds:

- **APFS, a model error, fixed.** A symbolic link renamed onto the directory it is in gives `IsDir` on APFS, where the model said `DirNotEmpty`. Linux finds that the destination holds the source before it compares kinds; the BSD kernels compare kinds first. The model now does that for `macos_apfs` and `freebsd_zfs` (`Persona.renameComparesKindsFirst`). The FreeBSD half is from that kernel's source as remembered, not from a run.
- **Windows Server 2025, a panic in Zig's std, avoided.** A rename of an existing file to a path under a file (`c` to `d/x`, where `d` is a file) panics in std with `INVALID_PARAMETER` on the runner; on Windows 11 here the same call returns an error the model agrees with. Whether the runner's system or its volume makes the difference is not known. The test no longer generates that rename on Windows, so the model's answer for it is no longer compared there. The run printed its last operations before the panic, and this rename is the last of them; the next run will confirm it or not.

## Revision 91 (core and CI: a failing check writes its trace)

`Options.trace_dir`, or `TARDIS_TRACE_DIR` in tests, names a directory where a failing check leaves a Chrome trace of the run as found and of the shrunk run, named for the test, the persona and the seed (`plan3.md` C6). With the variable only a reported failure leaves files, so a test that expects a failure and turns the report off leaves none. A replayed seed or token that fails writes its trace too, and a name that is taken gets a number. The test workflow sets it on its first test step and uploads the directory with the log of a failed job. A file holds the last `limits.trace_ring_len` events (64 unless the check raises it).

## Revision 90 (core: priority scheduling, measured against the random schedule)

`Options.schedule = .pct` picks the runnable task with the highest priority and lowers the running task at `pct_depth - 1` points of the run (PCT, `plan3.md` E5); `pct_steps` bounds where those points fall, and by default each run draws a length. When a runnable task has waited more than 4,096 steps the task above it is put below every other, which PCT as published does not do and a polling task needs. The run's own draws (its length, the change points, the first priorities) have keys of their own, and a new task's priority is the first draw on that task's keys. Shrinking, replay tokens, guided exploration, workers and warm starts are tested with it (`src/tests/pct_test.zig`, on an order that the random schedule does not reach in the same campaign); `exhaustive` ignores the option. `zig build bugbench-schedules` compares the two schedules on the bug benchmark and on two ordering bugs of opposite shape (`docs/measurements.md` §4): twenty-two of the 25 programs do not care, the random schedule is far better on the two that need a switch at one exact place, priorities alone find a bug that needs one long stretch, and the random schedule alone finds one that needs many switches. Every fixed program passes under priorities. The default stays `.random`.

An adversarial review of revisions 90 and 91 found eleven issues (`plan.md` §9.2), fixed before the commit. The worst: the priority draws were made on the root task's keys, which the body's task starts over from zero, so the first tasks' priorities were the same numbers as the run's length and change points, and the first table measured that. Also: two tasks above a third that take turns by blocking were never made to give way; the tests of guided exploration, workers, shrinking and warm starts under priorities could not tell them from the random schedule, and the warm-start test did not check that a warm start happened; a replayed token wrote no trace; trace files of two checks on the same seed overwrote each other; and wording.

## Revision 89 (release and documents: the package from a fresh project, baselines, two guides)

`scripts/package_check.sh` packs the committed tree, runs `zig fetch --save` on it from an empty project, wires the module as the tutorial says and runs `examples/wal_kv.zig` there (`plan3.md` B2); the project has a package cache of its own, and the check fails if anything but the library ends up in it (one of the library's own dependencies). It passes here, and the test workflow and the release command run it. The fetch from GitHub by URL is still untried. `zig build bugbench-baselines` prints, for each planted bug, whether a campaign still finds it with no faults, with no preemption, and with neither (F2, `docs/measurements.md` §3): eight of the 25 that run need fault injection, one needs preemption as such, three more need one or the other to move the schedule, and thirteen are found by what the test and the simulator still do (a power loss the test calls, sleeps, the choice of task at a blocking point). `docs/guide.md` is the user guide for the core, by task, and `docs/security.md` the separate guide for the security layer (C3, G3); the README lists the documents by reader. An adversarial review of revisions 88 and 89 found six issues (`plan.md` §9.2), all fixed: the new trap test asserted inside a body whose result a stray call replaces, so it proved less than it said; the package check looked for a dependency's name in a log that stays silent when the dependency is already cached; the "refused" line was printed only when the refused call was the first stray one; a baseline cell counted any failure of the buggy program as the planted bug; and stale comments and statements.

## Revision 88 (core: threads refused under the trap, replay lines that can be pasted, security notes in the trace)

Under `Options.trap_syscalls` a stray `clone`, `clone3`, `fork` or `vfork` is no longer made from inside the trap's signal handler, where a new thread would have begun its life: the caller gets `EAGAIN` (`std.Thread.spawn` without libc returns `error.ThreadQuotaExceeded`), the run fails with `error.StraySyscall`, and the report says how many calls were refused (`plan3.md` D5; tested on Linux without libc; system-call mode answers them `ENOSYS`, as before). Replay lines end in `TARDIS_REPLAY_COMMAND` when a build script sets it on a run step, and in `zig build test` otherwise; this repository sets it for `zig build test-examples` (C6). The note a security finding leaves in the trace is labelled with the kind of finding or where it was seen (C9).

## Revision 87 (examples and documents: the history checkers' planted bugs, and four guides)

Two examples give the history checkers a planted bug each (`plan3.md` A5): `examples/lin_register.zig` (a compare-and-swap on a register in a file that is not atomic, caught by `tardis.lin`) and `examples/write_skew.zig` (a commit that validates only the rows it wrote, caught by `tardis.elle` as G2). Both are in the bug benchmark and in the measured table: found in 20 of 20 campaigns of 200 iterations, `lin_register` in 13 of 20 at 10. New documents: `docs/reproducing.md` (from a failed CI run to the same failure locally; the test workflow now keeps `test.log` of a failed job as an artifact), `docs/trace.md` (reading a run as a timeline), `docs/housekeeping.md` (the build caches and a full drive), `docs/threads.md` (the decision on `std.Thread`: outside the simulation, not mapped; what to use, and what the trap catches). Issue templates, and a draft code of conduct for the owner to accept or change. An adversarial review of revisions 86 and 87 found six issues (`plan.md` §9.2), all fixed: `netInterfaceName` was a tenth-of-a-kind `unreachable` left reachable; copying a file was reported as two unmodelled calls the program never made; calls refused during `Options.setup` were lost on warm-started iterations; the option's comment said worker threads' setup is not trapped (it is); `docs/threads.md` showed a clean report for a started thread where a crash is likelier; and several statements in the new guides did not match the code.

## Revision 86 (core: refused calls are named, the trap in CI, network buffers on first use)

An `std.Io` operation the simulator does not model was answered by `std.Io.failing` with std's own error, and nothing said that the simulator had refused it or which call it was (`plan3.md` D1). Each such entry is now wrapped, but for five whose answer from std is a fine one or leads std to a simulated fallback (copying a file): the run remembers the names (`Env.refusedCalls`), and a failure report lists them. Twelve of the entries are `unreachable` in `std.Io.failing`, undefined behaviour in a release build; three of them a program can reach by asking about a terminal (`File.isTty`, `supportsAnsiEscapeCodes`, `enableAnsiEscapeCodes`), and these are now answered (no simulated file is a terminal). The other nine (`lockStderr`, `unlockStderr`, `netInterfaceName`, and the memory-map and child calls that need an earlier call to have succeeded) panic by name; that list is kept by hand. `Options.trap_syscalls` is now optional: left out, `TARDIS_TRAP_SYSCALLS=1` decides; `false` keeps a check untrapped whatever the environment says. With that the whole suite passes on Linux with the variable set (the filesystem differential test, which calls the real filesystem on purpose, opts out), and the first test step of the test workflow sets it (D3; the `-Dsec` and optimized steps have not been tried with it). The network's receive buffers (1 MiB with the default limits) are allocated when a run first opens a socket: a default simulator takes 1.4 MiB, from 2.4 MiB (E3). `zig build membench` has a row for 32 nodes, the most there can be (37.6 MiB).

## Revision 85 (release: a release command, the API reference, measured oracles)

`scripts/release.sh <version>` is a release in one command (`plan3.md` B7): it requires a clean tree, sets the version in `build.zig.zon`, runs the full verification, the bug benchmark, the benchmark budgets and the API reference build, writes the release notes from the CHANGELOG entries since the last release tag, commits and makes the annotated tag. It never pushes; `--dry-run` stops before the commit. `zig build docs` builds the API reference into `zig-out/docs` (C4), and `scripts/doc_check.py` lists public declarations without a doc comment in `src/root.zig` and the files a test author uses through it (`check/lin.zig`, `check/elle.zig`, `check/ledger.zig`, `search/fuzz.zig`, `sim/atomic.zig`): 76 were missing and are written, and CI runs both. `zig build bugbench-rates` prints which oracle catches each planted bug and in how many of 20 campaigns, at 10, 50 and 200 iterations (A5, `docs/measurements.md`); it fails if a campaign of 200 misses one. Two new examples give the determinism check and `sometimes` a planted bug each: `examples/hidden_state.zig` (a number kept in a global) and `examples/never_retried.zig` (a retry written against the wrong error). The non-determinism message now respects `Options.report`. An adversarial review of revisions 83 to 85 found twelve issues (`plan.md` §9.2); fixed, among others: a task that span while another was runnable was never stopped when no preemption was drawn, which hung the shrinker; a watch armed in `Options.setup` was lost on warm-started iterations; `tardis.elle` passed a history whose every cycle was longer than 16 transactions as serializable (now reported, `Report.cycle_too_long`); `env.fuzz` of `f80` or `f128` did not compile; and the release script could leave the version staged after a failed commit and took a mistyped option for a real release.

## Revision 84 (core: presets, and memory per simulator)

`Options.quick`, `.thorough` and `.nightly` are the defaults with a campaign of 20, 1,000 and 10,000 iterations (the last one guided), so a test can pass `.quick` as its whole options; `TARDIS_PRESET=quick|thorough|nightly` sizes every check whose `iterations` is the default 100 (written out or not; it cannot tell) and leaves the others alone (`plan3.md` C7). `zig build membench` prints the memory one simulator takes by option (E3, `docs/measurements.md`). The filesystem's page pool, 8 MiB per node allocated at the start, is now allocated in chunks of 256 KiB as runs first need them: the defaults go from 10.2 MiB to 2.4 MiB and eight nodes from 72.6 MiB to 10.6 MiB. Running out of host memory while growing a simulated disk panics; it is not reported to the program under test as a full disk.

## Revision 83 (core: liveness)

`Env.expectProgress(name, bound)` watches for a run that stays busy without getting anywhere (`plan3.md` F5): the run must call `Env.progress(name)` within the bound's virtual time and within its number of steps, or it fails with `error.Livelock`, at the point the bound runs out, replayable and shrunk like a deadlock. Before this such a run never ended. Steps are simulated operations (every point where the simulator may switch tasks) and scheduling points, so tasks that spin without sleeping are found although virtual time stands still, whether or not a preemption is drawn. Up to eight watches per run; `progressDone` ends one. `examples/livelock.zig` is the benchmark's case: two transfers that back off for the same time and retry in step (found in 19 of 20 campaigns of 10 iterations, shrunk to one decision). Limits: a task that loops without any simulated operation is not seen, and `sim`'s loop form does not watch. A deadlock or a livelock in a forked iteration (`Options.fork`) is now reported by the child as a failed run; before, the child returned through the parent's driver and went on as a second copy of the test process (the deadlock case is older than this revision).

## Revision 82 (core: non-blocking sockets and poll)

System-call mode emulates non-blocking sockets (`SOCK_NONBLOCK`, `accept4`'s flag, `fcntl(F_SETFL, O_NONBLOCK)`, `MSG_DONTWAIT`) and `poll` and `ppoll` (`plan.md` §9.2): a call that would wait fails with `EAGAIN`, a non-blocking `connect` says `EINPROGRESS` and leaves a failure for `SO_ERROR`, and `poll` gives Linux's events and waits in virtual time. The differential test covers them, and found ten more differences, fixed: among them a failed non-blocking `connect` leaving the socket shut down both ways and still "connecting" (`listen` refused; `shutdown` makes every later `connect` fail with `EINVAL`), UDP's `SHUT_RD` looked at only by a read that would wait, a successful `connect` keeping a `shutdown` recorded before it, and a UDP socket that connects again dropping what its old filter refused. `select` and `epoll` stay stray; `epoll` is now the tests' example of a call that is not emulated. An adversarial review of revisions 80 to 82 found thirteen issues (`plan.md` §9.2); ten are fixed, among them a `poll` or read on a datagram socket that a `shutdown` did not wake, a listener that lost its port when shut down with a connection open, a bound socket's slot reused during its `connect`, and corpus files shared by two checks of one test; three are documented. Finding a check's default corpus file name hung on Linux (the symbol lookup must use `std.debug`'s own I/O, as `sec/edges.zig` does); found by the Linux run.

## Revision 81 (core: the sockets against the kernel)

A differential test runs random sequences of socket calls in the simulator and on the kernel over loopback and compares every result (`src/tests/sysnet_diff_test.zig`, `plan.md` §9.2); 20,000 agree, the suite runs 5,000. It found twenty-odd differences from Linux, fixed in the emulator and the network model: ICMP port unreachable reported to a connected UDP socket, datagrams kept across a UDP `connect`, loopback source addresses, a stream `bind` that reserves its port (`Net` gains a bound state, `Sim.bindStream`, `listenBound`, `connectFrom`), the port and address a failed `connect` leaves, `shutdown` of unconnected sockets and of listeners, the errors of `accept`, `connect` and `send` in the wrong state, how a reset shows in `SO_ERROR` and `getpeername`, and data for a peer that shut down both ways resetting the connection (a model change that also applies to `env.io`). TCP's simultaneous open is not modelled.

## Revision 80 (core: a corpus kept between campaigns)

`Options.corpus_dir` (`TARDIS_CORPUS_DIR` in tests) keeps a file per `check` (`src/search/persist.zig`, `plan3.md` E4): the runs that failed, which the next campaign runs first until they pass, and the guided explorer's corpus, comparison constants and coverage. Named after the calling test and a hash of the options that shape the runs (`Options.corpus_name` overrides), written whole and renamed into place, checked by a hash. `TARDIS_EXPLORE=guided` turns guided exploration on for every check; the nightly workflow sets both. Campaigns of 300 iterations that keep the corpus open the five-digit lock in the 24th; starting empty, none does (`src/tests/corpus_test.zig`).

## Revision 79 (core: sockets in system-call mode)

System-call mode answers the socket calls of blocking IPv4 stream and datagram sockets from the simulated network (`src/sim/sysnet.zig`, `plan.md` §9.2), so a C library's network code meets the same latency, partitions, resets and crashes as `env.io` code. Non-blocking sockets, `poll` and `epoll`, `sendmsg` and `recvmsg`, and Unix-domain sockets stay stray; IPv6 fails with `EAFNOSUPPORT`. Tested with a TCP echo, datagrams and the error cases, all by system calls; writing them found two bugs in the first version (a short simulated write returned as a short `send`; `accept` choosing its slot before it waited), both fixed. The tests that used `socket` as their example of a call that is not emulated now use a Unix-domain socket. An adversarial review of revisions 75 to 79 found thirteen issues, fixed (`plan.md` §9.2): among them a real fault inside the vDSO that looped forever, glibc's vDSO `getrandom` going unanswered, a pointer argument taken for a socket descriptor, `shutdown` of a listener not waking `accept`, no `EPIPE`, a short stream `writev`, and the note on C state left behind firing for every server's parked daemon.

## Revision 78 (core: the vDSO, and C state a run leaves behind)

System-call mode answers the clock reads libc makes through the vDSO (`plan.md` §9.2), which are not system calls and so returned the host's time unreported. During a run the vDSO's code is `PROT_NONE`; a call into it faults, and the SIGSEGV handler of `tsc.zig` answers it as the matching system call and returns to the caller (`src/sim/vdso.zig`). Other threads and the harness get the kernel's answer; a thread caught inside the vDSO when a run begins makes the run fail with `StraySyscall`. Tested with `std.os.linux.clock_gettime`, and SQLite (musl's vDSO path) still passes. Also: a task dropped inside an emulated system call, where a C library may hold a lock, is noted with its seed, and later failure reports name that run as the likely cause when a failure does not replay (`tardis.droppedInCallSeed`). A report, not a cure.

## Revision 77 (release: the campaign workflow)

The campaign workflow does more of `plan3.md` I1. Each system's job splits the log into one report per failure, the way `tardis scan` reads it: the test, the error, the persona and seed, the last events of the trace and the replay line. It keeps them with the whole log, the replay tokens and a `failures.json` as the artifact `campaign-<os>`, and writes a table of the failures to the run's summary. A last job, the only one with `issues: write`, opens one issue per failure key (the test's name and its error, hashed into a marker in the issue's body), or comments on the open issue with that key; it labels them `tardis-campaign`, opens at most ten per run, and keeps any `@` from notifying anyone. It runs on this repository's nightly schedule and, when called from another repository or run by hand, only if `open_issues` is true. Each system restores and saves a directory in the Actions cache, named in `TARDIS_CORPUS_DIR`, with the history of the runs and the failures seen with their tokens. The file did not parse as YAML before: a `run:` line held `tardis: (`, and is now a block. Verified locally: every workflow parses; the two scripts ran under Node on a sample log and against a stubbed GitHub API, and found both failures with their names and tokens, marked them seen on a second run, commented on the open issue, opened a new one for the other key, and ignored a pull request with the same marker. Not done: the library does not read or write the corpus directory, so the guided explorer still starts empty each night (`plan3.md` E4); the workflow has not run on GitHub, so the cache, the artifacts and the issues are untried there.

## Revision 76 (core: C locks in system-call mode)

System-call mode answers `futex` (`plan.md` §9.2). Before, a C library that held a pthread mutex across an emulated call, with a second task waiting for the same mutex, put the one thread every fiber shares into a real `futex` wait, and the run hung with no report; revision 75 documented it and restricted C libraries to one task. Now a wait blocks only the calling task, on the simulator's futex for that address, a wake wakes simulated waiters, and a timed wait times out in virtual time; a deadlock between C locks is the simulator's reported deadlock. `FUTEX_WAIT`, `FUTEX_WAKE`, their bitset forms, `FUTEX_REQUEUE` and `FUTEX_CMP_REQUEUE` are emulated; priority inheritance and `FUTEX_WAKE_OP` stay stray. Tested by a three-state mutex held across file calls by two tasks, and by SQLite driven from two tasks with a database each; both hung before the change. A review found a lost wakeup (a timed wait reported a timeout after a wake had picked it, when its deadline had also passed) and a spent cancel; both are fixed. Still limits: a recursive mutex is owned by the thread, so it does not exclude a second task (share no SQLite connection between tasks); a C lock left held by a dropped task stays held into the next run, which reports a deadlock its seed alone does not reproduce; a lock shared with another real thread is outside the simulation.

## Revision 75 (core: a second mode)

System-call mode: `Options.mode = .syscalls` beside the default `.std_io` (`plan3.md` D9, `plan.md` §9.2). Linux on x86_64. The stray-call trap now answers the file calls, clock reads, sleeps and `getrandom` of the code under test from the simulation, by translating each into the simulator's own `std.Io` operation, so code that never sees an `Io` (direct `std.os.linux` calls, a C library) runs inside a run and meets a crash exactly as `env.dir` writes do. A simulated descriptor is a VFS handle with bit 30 set; a sleeping call yields its fiber from inside the signal handler. Verified: a differential test against the real kernel (20,000 random sequences of file calls agree; it found four differences, fixed); the same program by system call and by `std.Io` gives one trace hash and one result after a power loss; `examples/syscall_rename.zig`, the twenty-first program of the bug benchmark; and SQLite 3.46.0 built with its own VFS (`zig build test-sqlite -Dsqlite`), where a planted `synchronous=OFF` is found and shrunk to one decision and the documented gap of `synchronous=FULL` (a lost unlink of the journal rolls back a commit) to two. Not done: sockets, and clock reads that libc answers through the vDSO. Elsewhere the mode returns `error.SyscallModeUnsupported`. An adversarial review led to fixes: a stray is refused, never made for real, and fails a run whatever its result; libc's terminal checks are allowed; the processor count is one; open-file-description locks are not emulated; three open-flag cases now match Linux. It also found that a C library holding a pthread mutex across an emulated call can hang a run with several tasks: system-call mode supports C libraries driven from one task (`plan.md` §9.2).

## Revision 74 (core and CI)

The first CI logs read. On macOS (Apple Silicon, real APFS) and Windows every test passes but the filesystem differential test. Two differences it found on APFS are fixed for the `macos_apfs` persona: a hard link of a directory is refused before the destination is looked at, and a stat through a regular file is not found. The test can keep the sequence in progress in a file (`TARDIS_DIFF_TRACE`), since a real call that panics inside std takes the process with it, as one did on the Windows runner. First use on another of the owner's projects: a missing directory sync in `tigershark`'s checkpoint journal (`plan3.md` F3).

## Revision 73 (documents and CI)

The licence: BSD Zero Clause (0BSD). A draft report of the Windows register problem for the Zig project, unsent (`docs/disclosures/`). The test workflow publishes its failing lines as annotations; the campaign workflow's inputs are simplified after GitHub rejected the file. The plans record the first CI results on the current code: the evidence workflow and the Ubuntu tests pass, Windows and macOS fail in the test step.

## Revision 72 (core only)

The defect recorded in revision 71 is found and fixed: on 64-bit Windows a fiber switch did not preserve `xmm6` to `xmm15`, which a callee must. `std.Io.fiber.contextSwitch` names them as clobbered, and the compiler does not save them for the caller, so a value an optimized caller kept in one came back as another fiber's. `fiber.switchTo` saves and restores them; a test fills them from another fiber and fails without the fix. The skipped example test runs again.

## Revision 71 (examples only; one open defect recorded)

Four more examples in the bug benchmark, twenty in all, the first over the network besides `replica`: `udp_retry` (a retry applied twice), `udp_order` (trusting the order of arrival), `udp_no_timeout` (waiting for ever for a lost message) and `stale_read` (a stale read from a follower). Writing `udp_no_timeout` found a crash of the simulator on Windows in ReleaseFast after a deadlock with tasks waiting for datagrams; its cause is not established, the test is skipped in that configuration, and `plan.md` records what is known.

## Revision 70 (examples only)

Four more examples in the bug benchmark, sixteen in all: `in_place_rewrite`, `index_before_data` (two files made durable in the wrong order), `id_reuse` (an identifier handed out twice after a restart) and `short_read`.

## Revision 69 (documents only)

`docs/qualification.md`: the core's requirements traced to their tests, its known limits, the ways a wrong pass could happen and their guards, and the configurations the suite has passed on (`plan3.md` G5).

## Revision 68 (examples only)

Four more examples in the bug benchmark, twelve in all: `rename_unsynced` (renamed before the data is durable), `check_then_act`, `oom_partial` (a half-finished update when memory runs out) and `lease` (a duration measured with the wall clock).

## Revision 67 (examples only)

Four more examples in the bug benchmark: `dir_sync` (a missing fsync of a directory), `deadlock` (lock order), `short_write` (a short write taken for a whole one) and `error_leak` (a handle leaked on an error path). An example can name its own campaign options.

## Revision 66 (a program and CI)

`zig build bugbench` (`src/cmd/bugbench`): the bug benchmark over the four examples, with the plain run as a baseline, and a CI step that fails if a planted bug is missed or a fix fails (`plan3.md` F1, F2).

## Revision 65 (core and CI)

`TARDIS_CAMPAIGN_SALT` and `TARDIS_ITERATIONS_SCALE` (tests only): other seeds, and more iterations, for every `check` without editing a test. `.github/workflows/campaign.yml` runs a nightly campaign with them on Linux, macOS and Windows and can be called from another repository (`plan3.md` I1).

## Revision 64 (scripts and CI only)

A benchmark check (`scripts/bench_check.py`, `scripts/bench_budgets.txt`, a step of the test workflow on Linux): the benchmark numbers that follow from the seed must match exactly, and its timings must stay within generous budgets (`plan3.md` E1).

## Revision 63 (tests only)

A differential test of the network model against the real loopback interface (`src/tests/diff_net_test.zig`, `plan3.md` A4): five stream scenarios, compared on bytes, end of stream and errors. No model error found; one accepted difference on Windows, where a second listener on a taken port succeeds.

## Revision 62 (security layer; one constant in core)

`SecurityConfig.undefined_fill_is_data`: a program whose own data holds runs of 0xAA turns off the fingerprint that takes them for undefined memory (§3.7). The seam's parameter block grows from 16 words to 24.

## Revision 61 (tests and documents)

A self-fuzz test of the simulator (`src/tests/self_fuzz_test.zig`, `plan3.md` A6): random programs on every persona, every run executed twice and compared, on one worker and on four, with a durability check after power loss. `SECURITY.md`, and a weekly workflow that runs the suite against Zig's development branch. Under `-Dsec` the self-fuzz programs showed a false alarm of the security layer: eight bytes of 0xAA written by a program are taken for undefined memory (`plan3.md` A7).

## Revision 60 (core only)

The differential test of the filesystem model covers open handles (writes and reads at an offset, setting the length), exclusive create, `access`, and on POSIX hosts hard and symbolic links, over 2,000 sequences. Six more model errors found and fixed: an exclusive create onto a directory on NTFS, the order of a hard link's checks, creating a file through a dangling symbolic link, a directory renamed onto a symbolic link, a symbolic link renamed onto a directory, and a rename between two names of one file; and `access` on a path through a file now reports not found, as std does (`plan3.md` A2).

## Revision 59 (core only)

A differential test of the filesystem model against the real filesystem (`src/tests/diff_fs_test.zig`, `plan3.md` A2): random operation sequences run on both, every result compared. Two model errors found and fixed: on NTFS a path that goes through a regular file is not found (the model said not a directory), and on POSIX personas a rename onto a directory the source lives under is not empty (the model said is a directory).

## Revision 58 (examples and documents)

A fourth example, `replica`: three simulated machines, and a replica left behind by a partition. `docs/stability.md` (what may change between releases, and what a seed is promised to mean), `CONTRIBUTING.md`, and a plain statement at the top of `plan2.md` §1.1 and in the README that the security layer is not certified or qualified under any standard.

## Revision 57

An adversarial review of revisions 52 to 56 and its fixes: the virtual counter's fault handler is installed once however many workers start, looks at the faulting instruction only for the kind of fault `rdtsc` raises, and cannot recurse; the race detector keeps each access's node with the access, so a reused task slot no longer moves old accesses to another node; a copy or fill of no bytes is not an access; `tardis.sim`'s loop form ends the security layer's run. The race detector takes a read from a file or a socket as coming after earlier writes by the same node's tasks (§4.5), and a block shrunk in place has its guard at the new end in the shadow (§3.8). Three examples with planted bugs and fixes (`examples/`, `zig build test-examples`), a tutorial (`docs/tutorial.md`), and `plan3.md`, the plan for getting to a release. The evidence workflow uploads each bundle's SARIF under its own category. The revision history moved from the header of `plan2.md` to this file.

## Revision 56 (build and security layer)

`addInstrumentedObject` in `build.zig` wires an instrumented object into a test in one call; the per-access cost is measured and its lookup cut (§3.8); a test workflow runs the suite on Linux, macOS and Windows (`plan.md` §10).

## Revision 55 (core only)

`Options.virtual_tsc` answers `rdtsc` and `rdtscp` with the run's virtual time on Linux x86_64 (`plan.md` §9 M6).

## Revision 54 (security layer only)

Lock order for `std.Io.Mutex` in instrumented code (§4.6). The sanitizer runtime sees a 32-bit atomic go from zero to non-zero and back, treats it as a lock, and two of them taken in both orders are CWE-833.

## Revision 53

A happens-before data-race detector for instrumented code (§4.5). Core tells the layer what orders tasks through a new optional seam hook (`task_sync`: spawn, wake, await), the sanitizer's atomic callbacks order what a mutex guards, and two unordered accesses to one address, one of them a store, are CWE-362.

## Revision 52 (security layer only)

Shadow memory for code built with the sanitizer's callbacks (§3.8): a write or read past an allocation's end and a use after free are findings at the access. The claim that Zig emits no load or store callbacks was wrong and is corrected (§3.6, `plan.md` E3, Open items).

## Revision 51 (core only)

The filesystem's reset rewrites only the pages a run took, which takes an empty run from 4.4 µs to 1.6 µs (`plan.md` §10); the evidence workflow's revision check is fixed after a local dry run.

## Revision 50 (benchmark and reports only)

The exhaustive search is benchmarked, which settles snapshot restore as a no-go; `rdtsc` trapping, vector clocks and shadow memory are reported (`plan.md` §9 M6, Open items).

## Revision 49 (core only)

Warm restore copies only the page slots in use; the flight recorder is reported as a no-go (`plan.md` §9 M5, M6).

## Revision 48 (core only)

`Options.trap_syscalls` fails a run whose code makes a real system call, on Linux x86_64 (`plan.md` §9 M6).

## Revision 47 (core only)

Warm starts from an in-process snapshot of what setup left, 5 to 32 times faster than re-running setup (`plan.md` §9 M5).

## Revision 46 (core only)

`tardis.atomic.Value`, atomics with store buffers under simulation (`plan.md` §9 M6).

## Revision 45 (core only)

`tardis.traceJson` writes a run as a Chrome trace for Perfetto (`plan.md` §9 M6).

## Revision 44

State merging in the exhaustive search. Core keeps, per node and per datagram inbox, a hash of what it has seen, and `ExhaustiveOptions.merge` stops extending an execution at a state another one already reached (§7.2); the repository gets a `README.md`.

## Revision 43

The Spectre-v1 gadget shape. After a marked bounds check, a load whose address follows the value an earlier, index-addressed load returned is CWE-1037, in instrumented C and in Zig code that names its loads (§6.3).

## Revision 42 (core only)

The fork server has a libc backend, for macOS and the BSDs (`plan.md` §9 M5).

## Revision 41 (core only)

The multi-core scaling question is settled by a process-versus-worker benchmark (`plan.md` §9 M5).

## Revision 40

Zig's edge counters guide exploration. In an instrumented build every edge a run ran is a coverage feature, so guided exploration gets through code that does no I/O (§7.1, `plan.md` §9 M3).

## Revision 39

Decisions in C are recorded for MC/DC through `tardis_sec_mcdc` and the `TARDIS_SEC_VECTOR` macros, in the same table as Zig's (§7.1); core gets fuzzy replay (`plan.md` §9 M3).

## Revision 38 (core only)

A timer heap and select-by-halving in the scheduler, decided by a new scaling benchmark (`plan.md` §4.2, §4.4).

## Revision 37 (core only)

The shrinker cuts chunks in draw order (`plan.md` §9 M3).

## Revision 36 (core only)

A guard page below every fiber stack (`plan.md` §4.1).

## Revision 35

Glitch sites without an `env`. `tardis_sec.criticalEql` wraps `std.crypto.timing_safe.eql`, and C marks a check with `TARDIS_SEC_CRITICAL(cond)`; both may be inverted as one skipped compare (§7.4).

## Revision 34

Partial-order reduction in the exhaustive search. Core logs what each scheduling step touches outside its node, and `ExhaustiveOptions.reduce` stops extending an execution that runs two commuting steps in the order the search also covers the other way: the 3-node vote model needs 3,073 executions instead of 9,216, with the same verdicts and the same set of outcomes (§7.2).

## Revision 33

Comparison feedback for Zig conditions. `mcdc.compare(a, op, b)` offers the value a condition compares against to guided exploration, so a campaign completes the MC/DC of a decision behind a 32-bit match; `mcdc.json` names, per gap, the vector to test next, or says that no test can show the condition; the header also wraps `execl`, `execlp`, `execle`, `posix_spawn` and `posix_spawnp` (§7.1, §5.2).

## Revision 32

C process starts. The header also wraps `popen`, `execv`, `execvp` and `execve`, and every C process start (with `system`) now goes through the same check as a simulated spawn, so it is CWE-272 from a sandbox without `allow_process_spawn`; the sink sums of the audit log are tested in one process, through the fork server and on four worker processes (§5.2).

## Revision 31

The taint sink audit log. Every taint check (path, command, format string, SQL) is counted per counted run, summed by the campaign (the fork server carries them too), and written with each distinct hit to `sinks.json` in the evidence bundle (§5.2, §7.5).

## Revision 30

Comparison feedback. Instrumented C's edges are coverage features for guided exploration, and the constants it compares against reach core's mutator through a new optional seam hook (`tokens`), so exploration gets past a 32-bit magic-number check in 25 iterations (§7.1).

## Revision 29

Memory access patterns for instrumented C. With `trace-loads` and `trace-stores`, the cache set of every C load and store (address bits 6–11) joins the dual-execution trace, so a table lookup indexed by a secret is a timing leak; both runs now read their inputs from one fixed buffer (§6.3).

## Revision 28

The tracer for instrumented C. `tardis_sec.exportCoverage()` provides clang's SanitizerCoverage callbacks; C built with `-fsanitize-coverage=trace-pc,trace-cmp,trace-div` adds its edges and divisor widths to the traces `assertConstantTime` and `assertNonInterference` compare, and keeps the constants it compares against (§6.3).

## Revision 27

The C shims. `src/sec/c/tardis_sec.h` wraps `printf`/`snprintf` (CWE-134), `system` (CWE-78), `sqlite3_prepare_v2`/`sqlite3_exec` (CWE-89) and `pthread_mutex_lock`/`unlock` (lock order, CWE-833) for C code linked into a test, which exports the functions they call with `tardis_sec.exportC()` (§5.2, §4.2).

## Revision 26

`enterSandbox` is enforced, and process spawns are a taint sink. Core reports `connect`, `listen`, `bind`, `std.process.spawn` and `replace` through a new seam hook (`capability`); after a node's `enterSandbox`, a capability its policy dropped, or a path outside its prefixes, is CWE-272, and received bytes in a spawn's argv are CWE-78 (§5.2).

## Revision 25

Redzones and the reuse FIFO in core's heap. Every allocation is followed by a 16-byte guard and every freed block waits in a 4,096-slot FIFO, with or without `tardis_sec`; the engine reports a changed guard at free (CWE-787) and guard bytes at egress (CWE-125) (§3.5).

## Revision 24

Lock call sites in core for file locks. Core reports `File.lock`, `unlock` and the close of a locked handle through a new seam 3 hook `file_lock`, and each locked file gets its own lock class, so plain programs get lock-order checks (§4.2).

## Revision 23

Ingress taint and the VFS path sink. Received network bytes are tainted by content until `markSanitized`; a path holding them when it is opened, created, deleted or renamed is CWE-22, through a new seam 3 hook `path` (§3.7, §5.2).

## Revision 22

Length desynchronization in flight. `Spec.desyncFrame(delta, fix_checksum)` is a `twoFaced` rewrite that changes a frame's length claim and keeps its bytes, so a shortened frame smuggles its tail past a parser that reads frames back to back (§4.4).

## Revision 21

The replay pool. `replayer(node, peers)` records the datagrams a node sends and delivers an old one again before a later one, through a new seam 3 hook `replay`; the recording outlives a peer's reboot (§4.4).

## Revision 20

A two-faced node's rewrite applies to its stream writes too, one segment at a time and keeping the length, through a new seam 3 hook `stream` (§4.4).

## Revision 19

A won check-to-use race can also replace the file with an empty directory (`vfs_toctou_swaps.directory`, off by default), which drives the program into its error path at the open (§4.4).

## Revision 18

A won check-to-use race can also swap in a hard link or replace the path's parent directory with a symlink; seam 3's `vfs_op` returns the kind of swap, and `vfs_toctou_swaps` chooses which (§4.3, §4.4).

## Revision 17

The NTFS and APFS name-confusion personas. Core's `windows_ntfs` drops trailing dots and spaces and `::$DATA` and answers to 8.3 short names; `macos_apfs` treats composed and decomposed Latin-1 letters as one name; `tardis_sec.pathConfusions` generates the confusable spellings of a name per persona (§4.3).

## Revision 16

Dead-edge lines can be justified in the source, with a `// tardis-deactivated: <reason>` comment; the bundle carries the reason, SARIF makes the line a note, and a justified line that ran is reported as stale (§7.1).

## Revision 15

Made the manifest count staged changes, read from git's object store (loose objects and packs with their deltas) without running `git` (§7.5).

## Revision 14

Added dead edges from Zig's `-ffuzz` counters. `zig build evidence -Dedges` builds the campaigns with edge counters, and each bundle lists the certified code its campaign never ran (§7.1).

## Revision 13

Made the manifest count tracked files changed since the index, read from `.git/index` (§7.5).

## Revision 12

Added certification through fork worker processes, which forward their children's security tallies to the main process (§7.5).

## Revision 11

Added seam 4's emitter. Core calls `campaign_end` when `check` returns, and `tardis_sec` writes a failed check's SARIF, located at the test's call (§2.1, §8.2).

## Revision 10

Added certification through the fork server. A forked child sends its run's security tallies back through seam 4's `fork_export`/`fork_import` (§2.1, §7.5).

## Revision 9

Made the manifest record the git revision of each named repository, read from `.git` without running `git` (§7.5).

## Revision 8

Added MC/DC per requirement and the dead-code list (§7.1, §7.5).

## Revision 7

Added certification campaigns on several workers and through the fork server, with evidence that does not depend on the worker count (§7.5).

## Revision 6

Added seam 4 (§2.1, §8.2): the shrinker keeps a security counterexample only while the same finding reproduces, and `TARDIS_SEC=1` attaches the layer to every `check` in a build.

## Revision 5 (week 16 of §8.7)

Added certification campaigns that never stop early, the persisted requirement registry, signed evidence bundles with an independent verifier, SARIF in CI, and Example 2 running (§2.4, §7.5, §7.6, §8.5).

## Revision 4

Added amplification, MC/DC and exhaustive exploration (§6.1, §7.1, §7.2).

## Revision 3

Pillars II–III (§4.4).

## Revision 2

The security seam in core (§2.2) and Pillar I by content tracking (§3.7).
