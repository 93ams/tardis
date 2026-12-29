# A power cut on a real filesystem

The crash model says what a power loss may undo. This page records where
that has been checked against a real kernel, and where it has not
(`plan3.md` A3). On ext4: one rule step by step, with the SQLite
finding that rests on it (revisions 96 and 98), and then 3,040 random
programs with the power cut at every write (revision 228, "Every power
cut", below). On XFS and btrfs: the same rules and random programs
(revision 238, "XFS and btrfs", below). Each found places where the model promised more than the
filesystem gives, corrected since. "Rule by rule", at the end, says what of the model
has a measurement and what has none.

## The claim

In every persona but `posix_strict`, a change to a directory (a create, a
rename, an unlink) waits in a metadata journal. A call that has returned
is not a call that is durable: a power loss keeps a prefix of the waiting
changes, anything from none of them to all, and loses the rest
(`Persona.journalPrefixOnCrash`, `Vfs.crash` in `src/model/vfs.zig`). An
`fsync` of a directory commits them all (on `linux_xfs`, only of a
directory with a change to one of its entries waiting). So does an `fsync`
of a file (`Persona.fileSyncCommitsJournal`): of any file on
`windows_ntfs`, `macos_apfs` and `freebsd_zfs`, and on `linux_ext4` and
`linux_xfs` of a file that has changed since the last time everything
waiting was committed (`Persona.syncNeedsOwnChange`, since revision 96;
before it, of any file on all five). On those two a change stops counting
when the filesystem's own periodic commit has passed over it
(`Persona.commitIntervalNs`), and an `fdatasync` counts fewer changes than
an `fsync` (`Vfs.dataSync`), both since revision 98.

`test/sqlite.zig` rests on this. With `PRAGMA synchronous=FULL`, SQLite's
default, a commit in the default journal mode ends by unlinking the
rollback journal, and SQLite does not sync the directory after that. The
simulation finds a run where the power loss undoes the unlink: the
journal is back, the next open takes it for an unfinished transaction and
rolls back, and the acknowledged row is gone. With `EXTRA` the row is kept.
The test runs three personas (`linux_ext4`, `linux_xfs`, `posix_strict`)
and does not say which one the failing run was on.

## The experiment

`scripts/powercut/ext4.sh`, run as root on Linux. It makes an ext4
filesystem in a file, behind a loop device and a `dm-flakey` target, and
cuts the power the way xfstests does: the target is switched to drop every
write, the filesystem is unmounted (so what it still held in memory never
reaches the disk), the target is switched back, and the filesystem is
mounted again, which replays its journal.

Each round does twenty-five things, each followed by a power cut. They
are numbered as in the script; 4a to 4f were added in revision 96, 4g to
4n in revision 98 and 4o to 4r in revision 100:

1. Create a file, sync it and its directory, unlink it.
2. The same, then sync the directory.
3. The same, then `fsync` another file that has not changed since it was
   last synced.
4. The same, then append to another file and `fsync` that one.
   - 4a. Append to another file, then unlink, then `fsync` the other file.
   - 4b. Unlink, then `fsync` another directory in which nothing changed.
   - 4c. Create another file, unlink, then `fsync` the created file.
   - 4d. Rename a synced file, then `fsync` it.
   - 4e. Overwrite a second file in place; append to a third and `fsync`
     it, which commits everything waiting; unlink; `fsync` the second.
   - 4f. The same with an append to the second file.
   - 4g. As 4c, with a pause of seven seconds between the create and the
     unlink: longer than ext4's commit interval of five.
   - 4h. Unlink, a pause of seven seconds, and no `fsync` at all.
   - 4i. As 4, with `fdatasync` (`sync -d`) in place of `fsync`.
   - 4j. Unlink, then overwrite another file inside its length and
     `fdatasync` it. A fifth of a second passes before the unlink, so
     that the overwrite changes the file's time of modification.
   - 4k. The same with `fsync`.
   - 4n. As 4k without the pause, the other file having been written and
     synced just before.
   - 4l. As 4d with `fdatasync`.
   - 4m. As 4c with `fdatasync`.
   - 4o. As 4n from one C program (`scripts/powercut/tight.c`), with
     nothing between the calls. It prints how far apart, by the kernel's
     coarse clock, the file's last change and the overwrite were.
   - 4p. As 4f with an append of 16 KiB, which needs new blocks (the
     filesystem's blocks are of 1 KiB).
   - 4q. Unlink, then a write into a hole of another file (a new block,
     no new length) and its `fdatasync`.
   - 4r. Unlink, then another file shortened and its `fdatasync`.
5. `scripts/powercut/sqlite_commit.c`, which is the program of
   `test/sqlite.zig` in C (create a table, insert a row, commit a second
   row and print the acknowledgement), with `synchronous=OFF`.
6. The same with `FULL`.
7. The same with `EXTRA`.

After the cut it looks for the unlinked file, or for the database file and
its journal, then opens the database, runs `PRAGMA integrity_check` and
looks for the second row.

The C program is built by gcc from a SQLite amalgamation (the one the
build pins in the first run, see below), with
`-DSQLITE_THREADSAFE=0`, which `zig build test-sqlite` does not pass. It
closes its connection before the cut, where the simulated program is cut
with the connection open. Neither changes the file calls of the commit.

## The result

Run on 2026-11-22: kernel 6.18.58.1 (WSL2), e2fsprogs 1.47.2, ext4 with the
default mount options. Rows 1 to 4 and the SQLite rows: five rounds with
SQLite 3.46.0, the same in each. Rows 4a to 4f: three rounds in a later
run on the same day, the same in each; that run repeated every other row
with the same results, its SQLite being 3.54.0, another amalgamation that
was on the machine. Rows 4g to 4m: three rounds in a third run on the
same day, and five in a fourth, which added row 4n and looked for the
created file in 4g; the same in every round, and both runs repeated every
other row with the same results. Rows 4o to 4r: five rounds in a fifth
run on the same day and eight in a sixth, the same in each, every other
row again as before. The filesystem, 256 MiB, has blocks of 1 KiB.

| Step | After the power cut | The model |
|---|---|---|
| unlink, directory not synced | the file is back | allows it |
| unlink, then `fsync` of the directory | the file is gone | requires it |
| unlink, then `fsync` of an unchanged file | **the file is back** | required it gone, which was wrong; allows it since revision 96 |
| unlink, then a write to another file and its `fsync` | the file is gone | requires it |
| 4a: a write to another file, unlink, then that file's `fsync` | the file is gone | requires it |
| 4b: unlink, then `fsync` of an unchanged directory | the file is gone | requires it (not on `linux_xfs`) |
| 4c: a create, unlink, then `fsync` of the created file | the file is gone, the created file is there | requires both |
| 4d: a rename, then `fsync` of the renamed file | the rename is kept | requires it |
| 4e: an overwrite in place, a commit, unlink, then the overwritten file's `fsync` | the file is back, the overwritten data is there | allows it |
| 4f: an append, a commit, unlink, then the appended file's `fsync` | the file is back | allows it |
| 4g: a create, 7 s, unlink, then `fsync` of the created file | the file is back, the created file is there | allows the first since revision 98, requires the second |
| 4h: unlink, 7 s, no `fsync` | the file is gone | does not require it: see below |
| 4i: unlink, then an append to another file and its `fdatasync` | the file is gone | requires it |
| 4j: unlink, then an overwrite inside another file and its `fdatasync` | the file is back, the overwritten data is there | allows it since revision 98 |
| 4k: the same with `fsync` | the file is gone, the overwritten data is there | requires it |
| 4n: as 4k, at once after the other file's last change | the file is gone, the overwritten data is there | requires it |
| 4l: a rename, then `fdatasync` of the renamed file | the rename is undone | allows it since revision 98 |
| 4m: a create, unlink, then `fdatasync` of the created file | the file is gone, the created file is there | requires both |
| 4o: one program: a file synced, unlink, an overwrite inside it and its `fsync`, at once (20 ms apart by the coarse clock, once 24) | the file is gone, the overwritten data is there | requires it at that distance |
| 4p: an append of 16 KiB, a commit, unlink, then the appended file's `fsync` | **the file is gone** | allows it back: loses more, see below |
| 4q: unlink, then a write into a hole of another file and its `fdatasync` | **the file is gone** | allows it back: loses more, see below |
| 4r: unlink, then another file shortened and its `fdatasync` | the file is gone | requires it |
| SQLite, `synchronous=OFF` | the database file is gone, so there is no table to read | (not compared) |
| SQLite, `synchronous=FULL` | the database file is there, the integrity check passes, the journal is back, the acknowledged row is lost | finds such a run |
| SQLite, `synchronous=EXTRA` | the acknowledged row is kept, no journal | passes |

So the lost unlink is real on ext4, and the `FULL` finding is SQLite's
behaviour on a real kernel and not a product of the model. SQLite's
documentation says the same of `EXTRA`
(<https://www.sqlite.org/pragma.html#pragma_synchronous>).

## Where the model was wrong

The third row. The model took the `fsync` of any file to commit every
waiting change. On ext4 the `fsync` of a file with nothing new to write
did not: the unlink before it was still lost. The fourth row shows the
other case: a file written after the unlink carried the unlink out with
its own `fsync`.

The model therefore kept something ext4 loses, which is the unsafe
direction: a program that relies on an `fsync` of some other, unchanged
file to make a directory change durable passed in simulation and loses the
change on ext4. Only `posix_strict`, where an `fsync` of a file commits
nothing but that file, would find it.

**Fixed in revision 96** for `linux_ext4` and `linux_xfs`: an `fsync` of a
file commits the waiting changes only when the file has changed since the
last commit of everything waiting. A change is a write, a change of
length, or a change to one of the file's names (its creation, a link to it
or away from it, a rename of it or over it). Rows 4a to 4f were run to
find where that line is, and three of them corrected earlier versions of
the rule:

- **4b.** An `fsync` of a directory commits everything on ext4 even when
  nothing in that directory changed, so on `linux_ext4` any directory's
  `fsync` still commits all. By ext4's source as remembered, that is
  because it journals a directory's own blocks and forces a commit for
  every such inode; not looked up.
- **4e and 4f.** Unsynced data is not the criterion. A file written before
  a commit and synced after it gets its data written and commits nothing
  else: the commit in between had already taken the file's own change.
  This held for an append too, which a reading of the kernel had
  predicted otherwise (the append stayed inside the file's first block; a
  larger one, row 4p, does commit).

Two unit tests in `src/model/vfs.zig` run these rows on the model.

## The commit by time, and `fdatasync` (revision 98)

Two things the rule of revision 96 still had wrong, both in the unsafe
direction, both now measured (rows 4g to 4m) and corrected for
`linux_ext4` and `linux_xfs`.

**The commit by time.** ext4 commits everything waiting five seconds after
the first change since its last commit (the default, `commit=5`). After
that the change is no longer in the file's hands: row 4g is row 4c with a
pause, and the created file's `fsync` no longer carries the unlink out.
The model now keeps the time of the first change since the last commit of
everything, and a change older than the persona's interval
(`Persona.commitIntervalNs`: five seconds on `linux_ext4`) stops counting
as the file's own. The time is the simulation's.

Row 4h is the other face of the same commit: left alone for seven
seconds, ext4 had made the unlink durable by itself. **The model does not
take that over.** In the model the periodic commit makes nothing durable
by itself: a change stays lost to a power cut until an `fsync` commits it,
however long the program waits. That loses more than ext4 does, which is
the safe direction, and it is deliberate: the interval is a mount option,
and a program that is correct only because five seconds passed is not
correct.

What the periodic commit passed over must still be within reach of an
`fsync`, or a correct program would fail: a file made, synced a minute
later with its directory, has to be there. So the model remembers how
many of the waiting changes the periodic commit passed over
(`Vfs.timed_len`), and the `fsync` or `fdatasync` of any file or directory
that one of them names commits those, and not the changes made after. In
row 4g that is the created file, kept, and the unlink, lost. (A first
version of this revision left those changes out of reach; the review
found it, and the row was then looked at again for the created file.)

**`fdatasync`.** In system-call mode it was `fsync`. On ext4 it commits
for fewer of the file's changes: for its creation (4m) and a change of its
length (4i), not for a write inside its length (4j, where `fsync` does
commit: 4k) and not for a rename (4l, where `fsync` does: 4d). The model
now has `Vfs.dataSync` with that rule, and the system call reaches it.
Only system-call mode has the call; `std.Io` has no `fdatasync`. The data
itself is durable after either call.

What the rule still gets wrong, or does not cover:

- **The interval is exact in the model and not on a kernel.** ext4 can
  commit sooner: when its journal fills, or when any other program on the
  machine syncs. A file changed, then an unlink, then the file's `fsync`
  within the interval (row 4a) commits the unlink in the model always, and
  on ext4 unless such a commit fell between the two. Unsafe direction; it
  needs another writer or a great deal of metadata. A program that wants
  the unlink durable syncs the directory.
- **A sync that has to allot new blocks commits on ext4, and not in the
  model** (rows 4p and 4q, revision 100). ext4 allots the blocks of
  unsynced data when it writes the data out, and at an `fsync` or
  `fdatasync` that is a change of the file's own, made now: the call
  commits, and the unlink goes with it. Compare 4f and 4j, where the
  data fitted blocks the file had and nothing was committed. The model
  does not take this over, and loses more than ext4 there, on purpose:
  the kernel writes unsynced data out by itself after some seconds or
  under pressure of memory, and blocks allotted then belong to an earlier
  commit, after which the same `fsync` commits nothing. A program that
  needs the unlink kept syncs the directory.
- **`fdatasync` of a directory** is `fsync` in the model; not run.
- **A write that changes nothing in the inode** was looked for and could
  not be made. A write inside a file's length changes nothing in its
  inode but its time of modification (that is the difference between rows
  4j and 4k), and the time comes from a clock that moves in ticks, of
  four milliseconds on the kernel that was run. A write in the tick of
  the file's last change would leave the inode alone, and the `fsync`
  after it would commit nothing. Row 4o tried for it from one program,
  but the file's last change has to be committed first, and that commit
  took five ticks: the two writes were 20 ms apart, and the `fsync`
  committed, in all thirteen rounds. On a faster disk they could share a
  tick. The model therefore takes the cautious side since revision 100
  (`Persona.clockTickNs`): on `linux_ext4` and `linux_xfs` a write inside
  a file's length, within the same ten milliseconds of simulated time as
  the file's last change, is no change of the file's own. Inferred, not
  seen; it loses more.
- **The interval's edge.** Seven seconds were measured, and none. The
  model takes a change of 4.99 seconds ago to be the file's own. A real
  transaction may have begun earlier than the program's first change.
- **XFS and `fdatasync` after a rename.** XFS commits there (measured,
  revision 238), where ext4 (4l) and the model do not. Loses more.
- **Changes the model does not see.** A change of length to the same
  length, an access time updated by a read, or the first use of a file
  the kernel had not yet loaded all make ext4 commit, by its source, where
  the model commits nothing. That direction loses more than ext4 does,
  and a program would have to rely on such an accident to notice. It also
  means the third row depends on the unchanged file being one the kernel
  already had in memory, which it was.
- **XFS** was modelled from its source as remembered: a file's `fsync`
  forces the log only when the file's inode has a change in it, and so
  does a directory's, which is why `linux_xfs` differs from `linux_ext4`
  in row 4b. Its interval in the model is thirty seconds (its periodic
  log work), and its `fdatasync` has ext4's rule. Measured since, and
  right: "XFS and btrfs", below.
- **Not changed:** `windows_ntfs`, `macos_apfs` and `freebsd_zfs`, where an
  `fsync` of any file still commits everything and nothing has been run.
- **Other mount options** (`data=journal`, `nodelalloc`, fast commits) were
  not tried and would change these rows.

## Every power cut (revision 228)

The rows above are steps somebody thought of, with one cut each. What
nobody thought of needs random programs and a cut everywhere.

`scripts/powercut/vm.py` does the steps of a program on a real filesystem
in a virtual machine (QEMU with KVM, as an ordinary user; the machine's
only program is `scripts/powercut/guest.zig`), while QEMU logs each write
and each flush of the disk in order. A second machine goes through the log,
and at every write makes the disk that a power cut there leaves, mounts it,
which replays the journal, and prints the names, lengths and bytes of the
files. Of the writes since the last flush, a disk may have done any: it is
given all of them, and some choices of a few.

`src/tests/powercut_test.zig` then holds the model to each outcome: with
the same steps at the same times and a crash at the same place, is there a
prefix of the journal and a choice for the data that leaves those files?
One the model cannot give is a loss that a program can meet on a real
machine and never in simulation.

Fifty-one campaigns of ext4, half of them with blocks of 1 KiB and half
of 4 KiB: 3,040 programs of 4 to 12 steps (create, write, shorten,
lengthen, rename, link, unlink, `fsync`, `fdatasync`, a directory's
`fsync`, waiting; in the later ones often a file written anew in place)
and 31,727 outcomes. The kernel and e2fsprogs are those above. Six of the
model's rules were wrong, all in the unsafe direction, and with them
corrected it gives every one of the outcomes:

- **A length on the way.** A file whose length changed more than once
  since its last sync was found with a length in between. The model knew
  only the synced one and the last.
- **A rename over a file keeps the length, not the data.** ext4's
  `auto_da_alloc` was taken to make the renamed file's data durable with
  the rename. It starts to write the data and does not wait. The journal
  can commit the rename and the new length first, and the file is then
  found with its length and full of zeros, also after the directory's
  `fsync` has returned. So the well-known way to replace a file (write
  a new one, rename it over the old) needs its `fsync` on ext4 as well,
  where the model had let it pass without.
- **Written to again before the rename**, the file was not even covered by
  what the old rule said.
- **An `fsync` that may have committed.** An `fsync` that writes data out
  can commit the journal or not (rows 4f and 4p). The model took the case
  that loses more at that call, no commit. But when it did commit, the next
  `fsync` of the file has nothing left to commit, and a change made between
  the two stays lost. Now neither call can be relied on by itself. What is
  certain is that one of the two committed what waited before the first.
- **A version in between.** The rename over a file, and the closing of one
  that was opened with `O_TRUNC`, start to write the data and do not wait.
  Written again after that and before any sync, the file can be found with
  the data of the version in between, or of any such version, and no
  longer only with the synced or the newest.
- **What a truncation cut off.** With the new length committed and the data
  not, what the last sync had kept past the shorter length is zeros. The
  model could bring it back.

The first and third came from the first five campaigns; the other two from
three outcomes among 12,367 of twenty more. A reviewer then read the model
against how ext4 works and named two outcomes it refused and no program had
met. Fifteen campaigns that write files anew in place met one of them
115 times in 9,445 outcomes; the other follows from the same reading and
was not seen. Eleven more campaigns, run after the last correction,
are the check on it: 6,950 outcomes, none refused.

The file of outcomes the tests run on (`src/tests/powercut_ext4.txt`) has
eleven of the campaigns, among them each in which a rule was found wrong.
The rest is made again by

```sh
python3 scripts/powercut/vm.py --kernel IMAGE --guest PROGRAM --fs ext4 --out FILE random:60:SEED
```

with seeds 11 to 30 and `replace:60:SEED` with 41 to 56 (45 did not finish
in its time), and `--mkfs-args="-b 4096"` for the even ones. Two
runs are not equal to the microsecond, so their outcomes are not all the
same.

What the model gives and ext4 did not show is not a mistake found: the
model means to lose more (rows 4h, 4p and 4q).

What it still does not give: more than eight lengths, or twelve versions in
all files together, since the last sync (the oldest are forgotten); and a
version in between that the kernel wrote out by its own timer (after 30
seconds or so) or for want of memory, on any filesystem.

## XFS and btrfs (revision 238)

Run on 2026-12-28 with `vm.py` on the same kernel, xfsprogs 6.13.0 and
btrfs-progs 6.14. `scripts/powercut/rules.txt` has the rows above as
programs, with some more; what each left once all its steps were done:

| Row | ext4 | XFS | btrfs |
|---|---|---|---|
| 1: unlink, no sync | back | back | back |
| 2: `fsync` of the directory | gone | gone | gone |
| 3: `fsync` of an unchanged file | back | back | back |
| 4, 4a: another file written, and its `fsync` | gone | gone | gone |
| 4b: `fsync` of an unchanged directory | gone | **back** | back |
| 4c, 4m: a create, unlink, `fsync` or `fdatasync` of the created file | gone | gone | gone |
| 4d: a rename, `fsync` | kept | kept | kept |
| 4l: a rename, `fdatasync` | undone | **kept** | kept |
| 4e: an overwrite, a commit, unlink, the file's `fsync` | back | back | gone |
| 4f: an append, a commit, unlink, the file's `fsync` | back | **gone** | gone |
| 4i, 4q, 4r: `fdatasync` after an append, into a hole, after shortening | gone | gone | gone |
| 4j: `fdatasync` after an overwrite | back | back | gone |
| 4k, 4n: `fsync` after an overwrite | gone | gone | gone |
| 4g: a create, a pause, unlink, `fsync` of the created file | back after 7 s | gone after 7 s, back after 35 | not run |
| 4h: unlink, a pause, no sync | gone after 7 s | back after 7 s, gone after 35 | not run |
| a new file renamed over another, `fsync` of the directory | its length, zeros or data | **empty** | empty |

The ext4 column is from the earlier runs. Three rules of `linux_xfs` that
came from memory are what XFS does: 4b, the thirty seconds (4g and 4h),
and that a rename writes nothing out. In 4f and 4l XFS keeps more than
the model promises. The rows with a pause were run once, for 7, 35 and 65
seconds.

**Two rules were wrong, both in the unsafe direction**, and random
programs found both:

- **XFS too writes a file's data out by itself**: at every change of its
  length, and when a file that was cut short is closed. Written again
  after that and before any sync, such a file can be found with the
  version in between, which `linux_xfs` refused in 5 of the first 4,175
  outcomes. Now it can give it (`Persona.resizeStartsWrite`). The programs
  of `rules.txt` from 22 on show when it happens, on XFS and on ext4,
  which does so only for a file that was emptied, and for one renamed over
  another.
- **An `fdatasync` that has committed.** That XFS commits in row 4l was
  known and left out, because the model then loses more. But what was
  committed there no longer waits: a file created, another file's
  `fdatasync` that takes it along, a third file made, and the `fsync` of
  the first finds nothing to commit and loses the third, which the model
  promised to keep. 2 of the next 6,595 outcomes were so. Now such an
  `fdatasync` is one that may have committed
  (`Persona.dataSyncMayCommit`), and nobody can rely on it either way.

The check on the corrected model is another set of campaigns, run after
the last change to it: 480 programs, half of them on blocks of 1 KiB and
most made of changes to names and of syncs, with 5,040 outcomes, none
refused. In all there were 1,520 random programs and 15,810 outcomes on
XFS: `random` with seeds 1 to 4 and 11 to 18, `replace` with 41 to 46, 51
to 58, 71 and 72, `names` with 61 to 70, 40 programs each; from 11 on the
even ones have `--mkfs-args=-bsize=1024`.

**btrfs has no persona, and `posix_strict` covers it.** An `fsync` there
writes a log of that one file, and changes to names made earlier are lost
while later ones are kept. No persona with an ordered journal gives that:
`linux_ext4` and `linux_xfs` each refuse some of the outcomes.
`posix_strict` gives them all (480 random programs, 5,093 outcomes). It also loses what btrfs never
does. A program meant for btrfs is tested with `posix_strict`.

The tests hold the model to a part of these outcomes
(`src/tests/powercut_xfs.txt`, `src/tests/powercut_btrfs.txt`). To hold it
to others:

```sh
python3 scripts/powercut/vm.py --kernel IMAGE --guest PROGRAM --fs xfs --out FILE random:40:SEED
TARDIS_POWERCUT=linux_xfs=FILE zig build test
```

btrfs is a module of many kernels: `--module` with its `raid6_pq.ko`,
`xor.ko` and `btrfs.ko`.

## Rule by rule

| Rule (`Persona`) | ext4 | XFS | NTFS, APFS, ZFS |
|---|---|---|---|
| a crash keeps a prefix of the changes to names (`journalPrefixOnCrash`) | measured, at every write | measured, at every write | none |
| a file's `fsync` commits them (`fileSyncCommitsJournal`) | measured | measured | none |
| only with a change of its own (`syncNeedsOwnChange`, `dirSyncNeedsOwnChange`) | measured | measured | the model says it always does; none |
| the commit by time (`commitIntervalNs`) | measured at 7 s, not its edge | measured: later than 7 s, sooner than 35 | none in the model |
| the clock's tick (`clockTickNs`) | inferred | inferred | none in the model |
| what a rename over a file keeps, and what it or a close starts to write (`renameFlushesLength`, `renameFlushesData`) | measured: the length | measured: nothing is kept | ZFS: the data, by its design as documented. NTFS, APFS: nothing is kept; none |
| an `fdatasync` commits a change to the file's names (`dataSyncMayCommit`) | measured: no | measured: yes; the model says perhaps | the model says it always does; none |
| what a change of length, or the close after one, starts to write (`resizeStartsWrite`) | measured: only a file that was emptied, at its close | measured | none in the model |
| unsynced data by sectors, or whole (`atomicWrites`) | by sectors: measured that no outcome is outside it | by sectors: the same | ZFS: whole, by its design as documented; none |

"None" is no measurement. `posix_strict` is no filesystem: it loses what
POSIX lets it.

btrfs has no persona ("XFS and btrfs", above). NTFS, APFS and ZFS need
another system in the virtual machine.

## What this does not show

- **Three filesystems, one kernel, one set of mount options.** NTFS, APFS
  and ZFS have not been run.
- **One transaction.** Wherever a file's `fsync` carried the unlink out,
  the file's change and the unlink were made within moments of each other,
  inside one of ext4's commit intervals. Row 4g is the one case across
  two, and only at seven seconds: the interval's edge was not looked for.
- **One point in time, and by timing** (the rows; not the random
  programs). The cut comes after every call has
  returned and before ext4's next periodic commit (every five seconds by
  default), so everything waiting is lost at once. A commit that fell
  between the unlink and the cut would print "gone" in the first row, and
  would contradict nothing.
- **Little about torn data.** The rows had no write in flight at the cut.
  The random programs did, but of the writes a disk may lose since its last
  flush only a few choices were made each time, and no write was cut in
  the middle.
- **Small files, one program, one directory.** No random program has more
  than one directory, a file above 32 KiB, or a second program that syncs.
- **Not a disk.** `dm-flakey` drops writes above the loop device. A drive
  that lies about its cache flush is another matter and is outside the
  model too.
- **`OFF` is not compared.** The simulated test fails for `OFF` as well,
  but which failure it reports was not set beside the kernel's.

The script leaves the `dm-flakey` kernel module loaded. It removes
everything else it made, and if an unmount or a removal fails it stops
there and says what is left.
