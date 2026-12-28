# Running and replaying from VS Code

`editors/vscode/` is an extension that runs one test, reads TARDIS's
report and runs the failure again. It is experimental
([stability.md](stability.md)).

## Installing it

It is not in the marketplace. Pack it (this needs Node 22.2 or later, and
nothing else) and install the file:

```sh
node editors/vscode/pack.js tardis.vsix
code --install-extension tardis.vsix
```

It runs your workspace's build, so it does nothing until the workspace is
trusted.

## Using it

Above each `test` in a Zig file is a line, **Run**. It runs that test alone
and shows the build's output in the panel "TARDIS". When the test fails
with a report of TARDIS's:

- the failure is a problem at the test's line, with its persona and seed,
  also when the test ended the process;
- **Replay the failure** runs it again, by the token of the shrunk run;
- **Show it** opens the failure's page ([trace.md](trace.md)) beside the
  code: tasks, nodes, faults, what the failure needs and the failing step.

The same is in the command palette, for the test at the cursor, with one
more: **TARDIS: Replay a Token…** takes a token from anywhere, such as a
build's log. The item in the status bar stops a run.

## Settings

| Setting | Default | Meaning |
|---|---|---|
| `tardis.command` | `["zig", "build", "test", "-Dtest-filter={name}", "--summary", "all"]` | The program and its arguments; `{name}` is the test's name. Your build needs an option for the filter: see below. |
| `tardis.folder` | empty | Where to run it. Empty: the nearest folder above the file with a `build.zig`. |
| `tardis.environment` | `{}` | More environment variables, such as `TARDIS_ITERATIONS_SCALE`. The pages go to `.zig-cache/tardis` in the folder it runs in, unless `TARDIS_TRACE_DIR` is said here or was set when the editor started. |

A `build.zig` that has no filter yet gets one with

```zig
const filter = b.option([]const u8, "test-filter", "Run only tests whose name has this in it");
const tests = b.addTest(.{
    .root_module = mod,
    .filters = if (filter) |f| &.{f} else &.{},
});
```

## Limits

- **A test that passed is not run again** by `zig build` when nothing it is
  built from has changed, and the build does not see that a replay's
  variable has. The extension then says that nothing was run (it needs
  `--summary all` for that). Any change to the test runs it.
- A test is found by its line, `test "name" {`, not by a parser. The filter
  finds every test whose name contains the one asked for. When it finds
  none, the extension says that no test ran; it cannot tell when a file
  that is tested has a `test {` without a name, which every filter lets run.
- When several checks of a test fail, the last report is the one shown.
- One run at a time.

## Testing the extension

```sh
node --test "editors/vscode/test/*.test.js"
node editors/vscode/test/editor/run.js <VS Code's program>
```

The second starts a VS Code with a profile of its own, which opens a
window for some seconds.
