# Trials on public code

Three crates from crates.io were run under system-call mode as they were
published, each held to what a caller would expect of it (`plan5.md` item
23, revision 237). One hazard was found in one of them. Nothing has been
reported to anyone.

The programs that drive them are in [`test/trials`](../test/trials), the
properties in [`test/trials.zig`](../test/trials.zig). Each property is
tried on 400 seeds or more:

```
cd test/trials && cargo build --target x86_64-unknown-linux-musl
zig build test-trials -Dtarget=x86_64-linux-musl \
  -Dtrials=test/trials/target/x86_64-unknown-linux-musl/debug/libtardis_trials.a
```

## `redis` 1.7.1: half a command, and the next one after it

The blocking client has a write timeout. When it passes in the middle of a
command, `query` returns an error for which `is_timeout()` is true, and
`is_open()` still says that the connection is open. The next command is
then sent on it, and the server reads it as the rest of the one before.

The smallest case (`trial_kv_half`): a `SET` with a value larger than the
sockets' buffers, to a server that is not reading; the write times out;
then `GET other` on the same connection. The bytes of the `GET` are at the
end of the value's. A server goes on reading until the value has the length
it was announced with, so what is stored, or what is answered to which
command, is then wrong.

It fails on the first seed and needs nothing to go wrong but a slow server.
The same function run on Linux without TARDIS gives the same result.

The crate's text for `is_open` says that a connection is open "until any
`read` call received an invalid response", so a write timeout is not
promised to close it; that the connection is of no use after one is not
said. The crate's own support for connection pools asks `is_open` whether a
connection is broken, so a pool hands such a one out again.

**What a caller can do:** after an error with `is_timeout()` from a command
that was being written, open a new connection, whatever `is_open()` says.
With that, 400 seeds pass.

**Timeouts while reading** are handled: the client counts the answers it no
longer waits for and skips them, also when an answer is cut in two by the
timeout, and in a pipeline. This held.

## `tempfile` 3.27.0: held

- A file put in place with `persist` is whole for every reader, and after a
  power cut when it was synced first, on three file systems' rules.
- When the disk is full or there are no more file descriptors, no temporary
  file is left.
- Of four threads that want one name with `persist_noclobber`, one gets it,
  and the file is that one's.

Not tried: file systems without `RENAME_NOREPLACE`, where `tempfile` takes
two steps; its source says that the temporary name may then be left.

## `hickory-resolver` 0.26.3: held

Three lookups at once, over a network that loses a tenth of the datagrams
and repeats some, from a server that is slow at times, fails, or says that
its answer does not fit so that it is asked again over TCP. Every address
was that of the name asked for and no older than its TTL, and every lookup
ended in the time that its timeout and attempts allow.

## Whether the trials could have failed

Six faults were planted in the peers or the harness, one at a time: a DNS
answer with another name's address, one kept three seconds too long, a file
put in place without its sync, one written where it stands, the name taken
with `persist`, and a wrong answer from the key-value server. Each was
found, by the sixth seed at the latest.

## What it showed of TARDIS

- **What a crate keeps for the life of the process** was in the way three
  times. `tempfile` takes its names from a generator seeded by the thread's
  number, which counts through the process; Rust's hash maps keep a key per
  thread; `futures-util` seeds the order in which it asks futures from a
  counter. The first two were cured in the harness (a seed, a thread of its
  own for each run). The third has no cure from outside: a run of the
  resolver is not the same twice in one process, so that trial runs with
  `determinism_check_every = 0`, and a failure of it might not come again
  when it is replayed. A process of its own for each run would solve all
  three; TARDIS has none in system-call mode.
- The report named the first event that differed each time, which was enough
  to find each cause.
- No system call was missing.
