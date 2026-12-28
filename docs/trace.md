# Reading a run as a timeline

## A page for each failure

```
TARDIS_TRACE_DIR=traces zig build test
```

A failing check then leaves `<test>-<persona>-<seed>.html` in `traces`
(`Options.trace_dir` does the same from code): one file that needs no
script and loads nothing, so it opens from a mail or a build's files
without a network. It shows

- the error, the test, the persona, the seed, and the line that runs it
  again;
- what the failure needs: the few decisions the shrunk run keeps, each a
  link to where it was made, and the one that told it from the nearest run
  that passes;
- the run: a row for each event, with a column for each task under its
  node, faults and crashes marked, and the failing step in red (a link at
  the top goes there). When the run does not say where it went wrong, as
  when the body returns an error of its own, that is the last step before,
  and the row says so. Who ran when, and every single decision, are hidden
  until their box is ticked;
- the run beside the nearest one that passes, from where they part.

There is one page for a failure. It is written when the failure is found,
and again when it has been shrunk, for the shrunk run. It holds the last
4,096 events of the run, or `limits.trace_ring_len` if that is more. The
VS Code extension ([editor.md](editor.md)) opens it beside the code. The
labels are the program's own (paths, names of properties), so a page says
as much about the program as the printed report does. With a trace directory
every run's events are kept for the page, also of runs that pass: a campaign
of very short runs (20 µs each) took almost twice as long with one.

## As a Chrome trace

A failure report ends with the last 16 events of the run, as text.
`tardis.traceJson` writes a run's events as a Chrome trace instead, which
Perfetto shows as one track per task, in virtual time.

## Getting the file

```zig
pub fn traceJson(
    gpa: Allocator,
    comptime body: fn (*Env) anyerror!void,
    seed: u64,
    persona: Persona,
    options: Options,
    w: *std.Io.Writer,
) !void
```

It runs `body` once and writes the trace to `w`. The run is the token in
`options.replay` if there is one, and `seed` and `persona` otherwise. If
the run fails, the trace is written first and the run's error is returned
after, so a failing run is traced like any other.

A failing check writes the same file by itself, beside the page, when it
has a directory for it: `Options.trace_dir`, or `TARDIS_TRACE_DIR=<dir>` in tests.

```
TARDIS_TRACE_DIR=traces zig build test
```

The report names the files. There are two traces for a failure that was
shrunk:
`<test>-<persona>-<seed>.trace.json` for the run as it was found and
`<test>-<persona>-<seed>.shrunk.trace.json` for the shrunk one. A replay
(`TARDIS_SEED`, `TARDIS_REPLAY`) that fails writes its run as well.
`<test>` is the name of the function that called `check` or `sim` when
the program has debug info (its last 64 bytes), and `run` otherwise.
Seeds follow from the campaign seed and the iteration, so two checks in
one test can fail on the same one: when a name is taken the file gets a
number before the extension (`...-<seed>-1.trace.json`), and the shrunk
run takes the number of the run it came from. Each file holds the last
4,096 events of its run (more if `limits.trace_ring_len` says so), so a
long run is cut at its start; raise the limit in the check's options for
all of it. With the variable, only a failure that is reported leaves files: a
test that expects a failure and sets `report = false` leaves none. With
the option, every failure of that check does.

To trace a run that did not fail, or to choose where the bytes go, call
`traceJson` from code, usually from a test written for the purpose. Take
the token from the failure report ([reproducing.md](reproducing.md)):

```zig
test "trace the failure" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();

    var limits: tardis.Limits = .{};
    limits.trace_ring_len = 4096;

    // The run fails; the trace is complete all the same.
    tardis.traceJson(gpa, scenario, 0, .linux_ext4, .{
        .replay = "linux_ext4:0x953a…:…:…",
        .limits = limits,
    }, &out.writer) catch {};

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = "run.json",
        .data = out.written(),
    });
}
```

Give it the options the failing `check` had (`nodes`, `faults`, `net`,
`mode` and the rest): they are part of what a seed means. `setup` is
applied. `traceJson` does not read `TARDIS_REPLAY` or `TARDIS_SEED`: the
run is the one its arguments name.

Then open <https://ui.perfetto.dev>, choose "Open trace file", and pick
`run.json`. `chrome://tracing` reads the same file.

## What the file holds

A JSON array with one object per simulator event, oldest first, and,
after them, the security layer's findings when it is attached (below):

```json
{"name":"write","ph":"i","s":"t","pid":0,"tid":3,"ts":2000.250,
 "args":{"a":7,"b":8,"c":9,"label":"wal"}}
```

| Field | Meaning |
|---|---|
| `name` | the kind of event (the list is `Kind` in `src/sim/trace.zig`) |
| `ph`, `s` | always `"i"` and `"t"`: an instant event on its task's track |
| `pid` | always 0 |
| `tid` | the id of the task that was running: one track per task |
| `ts` | virtual time in microseconds, with the nanoseconds as three decimals |
| `args.a`, `args.b`, `args.c` | three integers whose meaning depends on the kind |
| `args.label` | a short text: a path, a property's name, an error's name. Cut at 40 bytes. |

When `tardis_sec` found something in the run, the simulator's events are
followed by objects of the security layer's own track, `tid` 65535 (the
simulator refuses `limits.tasks_max` that high, so no task has it): one
`thread_name` metadata object (`"ph":"M"`, no `ts`) that names the track
`security layer`, then one `security_finding` instant per finding with
`args.cwe`, `args.kind` and `args.text` in place of `a`, `b`, `c` and
`label`, and, when findings were dropped past the layer's limit, one
`security_findings_dropped` instant with `args.count`. A reader that
expects `args.a` on every object should skip that track.

Time is the simulation's, not the host's. It moves only when the
simulator moves it (a sleep, a latency, a `clock_advance` when nothing can
run), so many events share one timestamp and the gaps between groups are
the waits.

Some kinds, and what their arguments are. These come from the calls in
`src/sim/Sim.zig` and `src/root.zig`; read the `record` call for a kind
that is not here.

| Kind | Arguments |
|---|---|
| `spawn` | `a`: the new task's id. When the task was run at once in its caller there is no new task: `a` is 0 and the label is `inline`. |
| `finish` | `a`: the task's id |
| `switch_to` | `a`: the task that ran before, `b`: the one that runs now |
| `sleep` | `a`: how long, in nanoseconds |
| `clock_advance` | `a`: how far the clock jumped, in nanoseconds |
| `open`, `create` | `a`: the handle, label: the path |
| `read`, `write` | `a`: the inode, `b`: the offset, `c`: the byte count |
| `sync` | `a`: the inode |
| `rename` | label: the old path |
| `fault` | an injected I/O error. Label: the error's name. `b` is 1 for one asked for with `injectIoErrorAfter`. |
| `net_fault` | a network fault; label: its name |
| `crash`, `node_crash` | `b`: journal operations kept, `c`: inodes torn, label: the crash mode |
| `link` | `a`, `b`: the two nodes, label: `cut` or `heal` |
| `clock_step` | `a`: the node |
| `decision` | one keyed draw. `b`: its key (a replay token lists the same keys, in hexadecimal), `c`: 1 if a token or the shrinker forced it, label: its stream. |
| `assertion` | an `always` that failed; label: its name |
| `deadlock` | every task was blocked |
| `note` | anything else; the label says what (`livelock`, `heal`, a daemon task's error) |

The event names are not part of the public API and may change in any
release ([stability.md](stability.md)).

## Limits

- **It holds the end of the run, not all of it.** Events go into a ring of
  `options.limits.trace_ring_len` entries (64 by default, and at least
  4,096 with `trace_dir`), and the file is
  what is in the ring when the run ends. Raise the limit, as above, to see
  a whole run. The memory is taken when the simulator is created.
- **Instants only.** There are no spans, so a track does not show for how
  long a task ran or was blocked. Read it from the `switch_to`, `sleep`,
  `futex_wait` and `futex_wake` events.
- **One process, tasks as threads.** Nodes are not separate rows. Some
  events carry the node in an argument.
- **Integers without names.** `a`, `b` and `c` are raw: an inode number, a
  handle, an enum's value. The table above and the source say which.
- **Labels are cut at 40 bytes**, so a long path loses its end.
- **Security findings: what the layer says, not what it holds.** When
  `tardis_sec` fails a run, the trace gets one `note` event on the task
  that was running: the node in `a`, the CWE number in `b`, and a label
  that starts with `security:` and names the kind of finding where the
  engine knows it (`security: data_race`, `security: lock_order`) or else
  where it was seen (`security: in a path`,
  `security: in bytes leaving the node`). Each finding of the run is also
  an event of its own, `security_finding`, on a track named
  `security layer` (thread id 65535), at the virtual time the layer saw
  it. Its arguments are `cwe`, `kind` (the engine's name for the kind of
  finding) and `text`, the sentence the SARIF carries (the sink, the nodes,
  the offset, the two tasks of a race). When the layer dropped findings
  past its limit, a last `security_findings_dropped` event counts them.
  The bytes themselves and the addresses are not there; the layer's report
  (`Report`) and a `certify` campaign's evidence bundle keep what the layer
  keeps. Another layer through the same seam writes its findings only if
  it implements `trace_findings`.
- **Only what the simulator saw.** Code that left the simulation
  ([threads.md](threads.md)) leaves no events.
- **A run of its own.** `traceJson` runs the body again; it does not dump
  a run that `check` made. If the token no longer fails, the trace is of a
  passing run. Reports are off inside it, so nothing is printed.
- The example above has not been compiled as written. It follows the test
  `traceJson: a run, or a replay token, as a Chrome trace that parses` in
  `src/tests/shrink_test.zig`, which is run and checks that the output
  parses as JSON. Nobody has recorded opening a trace in Perfetto in the
  repository's documents; if a file does not load, report it.
