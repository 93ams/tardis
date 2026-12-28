//! Histories of runs held to a TLA+ specification (plan5.md item 27,
//! revision 236): each run records what it did as events, and TLC, the
//! TLA+ model checker, says whether the specification allows it.
//!
//! The specification stays as it is. A module beside it, written once,
//! says which of its actions an event may be:
//!
//! ```tla
//! ---- MODULE LockEvents ----
//! EXTENDS Lock
//! TardisStep(e) ==
//!   \/ e.event = "acquire" /\ Acquire(e.who)
//!   \/ e.event = "release" /\ Release(e.who)
//! ====
//! ```
//!
//! ```zig
//! var traces: tardis.tla.Traces = .init(gpa);
//! defer traces.deinit();
//! // in the body of the check:
//! var t = traces.begin(env);
//! t.event("acquire", .{ .who = 1 });
//! // after it:
//! try traces.expectAllowed(std.testing.io, .{ .module = "LockEvents", .spec_dir = "spec" });
//! ```
//!
//! A run is allowed if some behaviour of the specification has all its
//! events in their order: each step is one `TardisStep` gives, and one of
//! `Next` or one that changes nothing (`Options.next`). Steps nobody recorded can come between them if
//! the module defines `TardisHidden` and `Options.hidden` is set. A run that
//! stopped early is a run with fewer events, and is held to those.
//!
//! What it does not say: that the program can do all the specification
//! allows, or that events were recorded at the right moment.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sim = @import("../sim/Sim.zig");
const Env = @import("../root.zig").Env;
const shrink = @import("../search/shrink.zig");

/// The most events of one run. A run that has more is refused by `check`
/// with `error.TooManyEvents`, and not held to a part of them.
pub const events_max = 4096;

/// The histories of the runs of a campaign. Equal ones are kept once, so
/// what TLC does grows with the different things the program did and not
/// with the iterations. Threads may share it (`tardis.Options.workers`);
/// worker processes, as a program that links libc has, do not.
pub const Traces = struct {
    gpa: Allocator,
    held: std.atomic.Value(bool) = .init(false),
    runs: std.StringArrayHashMapUnmanaged(Run) = .empty,
    /// What could not be recorded; `check` gives it.
    failed: ?Error = null,

    pub const Error = error{
        OutOfMemory,
        /// TLC's numbers have 32 bits.
        NumberTooLarge,
        TooManyEvents,
    };

    const Run = struct { token: []u8, times: u32, events: u32 };

    pub fn init(gpa: Allocator) Traces {
        return .{ .gpa = gpa };
    }

    pub fn deinit(ts: *Traces) void {
        for (ts.runs.keys(), ts.runs.values()) |k, run| {
            ts.gpa.free(k);
            ts.gpa.free(run.token);
        }
        ts.runs.deinit(ts.gpa);
        ts.* = undefined;
    }

    /// The trace of the run `env` is of. `end` it (or `defer` that); a run
    /// that crashes its node in the middle keeps it, since it is not in the
    /// node's memory.
    pub fn begin(ts: *Traces, env: *Env) Trace {
        const own = Sim.ownWork();
        defer own.end();
        return .{ .traces = ts, .text = .init(ts.gpa), .env = env.* };
    }

    fn lock(ts: *Traces) void {
        while (ts.held.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlock(ts: *Traces) void {
        ts.held.store(false, .release);
    }

    fn fail(ts: *Traces, e: Error) void {
        ts.lock();
        defer ts.unlock();
        if (ts.failed == null) ts.failed = e;
    }

    /// How many different histories there are.
    pub fn count(ts: *const Traces) usize {
        return ts.runs.count();
    }

    /// Has TLC hold every history to the specification. Call it after the
    /// check, not in its body: TLC is a real program, run with `io`.
    pub fn check(ts: *Traces, io: Io, options: Options) !Report {
        if (ts.failed) |e| return e;
        if (Sim.activeOrNull() != null) return error.InsideSimulation;
        if (ts.count() == 0) return error.NothingRecorded;
        if (!isName(options.module)) return error.BadModuleName;
        var arena_state: std.heap.ArenaAllocator = .init(ts.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const cwd: Io.Dir = .cwd();
        // One of its own: another check may be under way.
        var own: [8]u8 = undefined;
        io.random(&own);
        const work_path = try std.fmt.allocPrint(arena, "{s}/{x}", .{ options.work_dir, &own });
        try cwd.createDirPath(io, work_path);
        var work = try cwd.openDir(io, work_path, .{});
        var keep = false;
        defer if (!keep) cwd.deleteTree(io, work_path) catch {};
        defer work.close(io);
        var text: Io.Writer.Allocating = .init(arena);
        try ts.writeRuns(&text.writer);
        try work.writeFile(io, .{ .sub_path = "TardisRuns.tla", .data = text.written() });
        text.clearRetainingCapacity();
        try writeCheck(&text.writer, options);
        try work.writeFile(io, .{ .sub_path = "TardisCheck.tla", .data = text.written() });
        text.clearRetainingCapacity();
        try writeConfig(&text.writer, options);
        try work.writeFile(io, .{ .sub_path = "TardisCheck.cfg", .data = text.written() });

        // TLC looks for modules in the directory it runs in and in
        // `TLA-Library`; relative names are of the caller's directory.
        const spec_dir = try cwd.realPathFileAlloc(io, options.spec_dir, arena);
        const jar = try cwd.realPathFileAlloc(io, options.jar, arena);
        const library = try std.fmt.allocPrint(arena, "-DTLA-Library={s}", .{spec_dir});
        const java = if (std.mem.findAny(u8, options.java, "/\\") == null) options.java else cwd.realPathFileAlloc(io, options.java, arena) catch |e| return switch (e) {
            error.FileNotFound => error.JavaNotFound,
            else => e,
        };
        const memory = try std.fmt.allocPrint(arena, "-Xmx{d}m", .{options.memory_mib});
        const ran = std.process.run(arena, io, .{
            // One worker: how far each run came is kept in TLC's registers,
            // of which each worker has its own.
            .argv = &.{ java, memory, "-XX:+UseParallelGC", library, "-cp", jar, "tlc2.TLC", "-workers", "1", "-nowarning", "-config", "TardisCheck.cfg", "TardisCheck.tla" },
            .cwd = .{ .dir = work },
            .stdout_limit = .limited(64 << 20),
            .stderr_limit = .limited(1 << 20),
            .timeout = if (options.seconds_max) |s| .{ .duration = .{ .raw = .fromSeconds(s), .clock = .awake } } else .none,
        }) catch |e| switch (e) {
            error.FileNotFound => return error.JavaNotFound,
            error.Timeout => return error.TlcTookTooLong,
            else => return e,
        };
        keep = true;
        const result = try ts.read(ran.stdout);
        if (result == null) {
            std.debug.print("tardis: TLC did not finish. What it said (its files are in {s}):\n{s}\n{s}\n", .{ work_path, tail(ran.stdout), tail(ran.stderr) });
            return error.TlcFailed;
        }
        keep = false;
        return result.?;
    }

    /// `check`, and `error.NotAllowed` when a run is refused, after a
    /// report that says which event the specification does not allow.
    pub fn expectAllowed(ts: *Traces, io: Io, options: Options) !void {
        const r = try ts.check(io, options);
        if (r.refused == 0) return;
        var buf: [1024]u8 = undefined;
        var stderr = Io.File.stderr().writer(io, &buf);
        ts.describe(&stderr.interface, r) catch {};
        stderr.interface.flush() catch {};
        return error.NotAllowed;
    }

    /// The first refused run in words: its last allowed events and the one
    /// that is not.
    pub fn describe(ts: *const Traces, w: *Io.Writer, r: Report) Io.Writer.Error!void {
        if (r.refused == 0) return w.print("tardis: the specification allows all {d} histories\n", .{r.histories});
        const run = &ts.runs.values()[r.run];
        try w.print("tardis: the specification does not allow {d} of {d} histories\n", .{ r.refused, r.histories });
        try w.print("  replay: {s} (and {d} more runs with this history)\n", .{ if (run.token.len > 0) run.token else "(its token is too long)", run.times - 1 });
        var it = std.mem.splitScalar(u8, ts.runs.keys()[r.run], '\n');
        var n: usize = 1;
        while (it.next()) |line| : (n += 1) {
            if (n + 8 < r.event) continue;
            if (n > r.event) break;
            try w.print("  {s} {d}: {s}\n", .{ if (n == r.event) "NOT ALLOWED" else "           ", n, line });
        }
    }

    /// The module that holds the histories, as TLC gets it.
    pub fn writeRuns(ts: *const Traces, w: *Io.Writer) !void {
        try w.writeAll("---- MODULE TardisRuns ----\nEXTENDS Integers, Sequences\nTardisRuns == <<\n");
        for (ts.runs.keys(), 0..) |events, i| {
            if (i > 0) try w.writeAll(",\n");
            try w.writeAll("<<\n");
            var it = std.mem.splitScalar(u8, events, '\n');
            var first = true;
            while (it.next()) |line| {
                if (line.len == 0) continue;
                if (!first) try w.writeAll(",\n");
                first = false;
                try w.writeAll(line);
            }
            try w.writeAll("\n>>");
        }
        try w.writeAll("\n>>\n====\n");
    }

    /// What TLC printed; null if it did not come to its end.
    pub fn read(ts: *const Traces, out: []const u8) !?Report {
        if (std.mem.indexOf(u8, out, "Model checking completed. No error has been found.") == null) return null;
        const far = try ts.gpa.alloc(u32, ts.count());
        defer ts.gpa.free(far);
        @memset(far, 0);
        var it = std.mem.tokenizeAny(u8, out, "\r\n");
        while (it.next()) |line| {
            const mark = "<<\"tardis\", ";
            if (!std.mem.startsWith(u8, line, mark) or !std.mem.endsWith(u8, line, ">>")) continue;
            var w = std.mem.splitSequence(u8, line[mark.len .. line.len - 2], ", ");
            const run = std.fmt.parseInt(usize, w.next() orelse continue, 10) catch continue;
            const at = std.fmt.parseInt(u32, w.next() orelse continue, 10) catch continue;
            // Of no history that was handed over: not the answer to this.
            if (run == 0 or run > far.len or at > ts.runs.values()[run - 1].events + 1) return error.NotOfTheseRuns;
            far[run - 1] = @max(far[run - 1], at);
        }
        var r: Report = .{ .histories = ts.count(), .refused = 0, .run = 0, .event = 0 };
        for (far, ts.runs.values(), 0..) |at, run, i| {
            // The specification has no initial state at all: nothing was
            // held to anything.
            if (at == 0) return error.NoInitialState;
            if (at > run.events) continue;
            if (r.refused == 0) {
                r.run = i;
                r.event = at;
            }
            r.refused += 1;
        }
        return r;
    }
};

pub const Options = struct {
    /// The module that defines `TardisStep(e)`, and extends the
    /// specification: `Init` and `vars` are not asked for by name but
    /// `Options.init`.
    module: []const u8,
    /// Where that module and what it extends are.
    spec_dir: []const u8 = ".",
    /// The operator that says how the specification begins.
    init: []const u8 = "Init",
    /// What a step of the specification is, and the tuple of its variables:
    /// each step of a run is also held to `[Next]_vars`, for what stands
    /// in `Next` and not in the actions. Null: to `TardisStep` alone.
    next: ?[]const u8 = "Next",
    vars: []const u8 = "vars",
    /// The module defines `TardisHidden`: a step of the specification that
    /// no event stands for. It must not go on for ever without a repeated
    /// state, or TLC does not end.
    hidden: bool = false,
    /// Lines for TLC's configuration: the constants of the specification,
    /// such as `CONSTANT Clients = {1, 2}`.
    config: []const u8 = "",
    /// TLC, from the TLA+ project's releases. TARDIS does not bring it.
    jar: []const u8 = "tla2tools.jar",
    java: []const u8 = "java",
    memory_mib: u32 = 2048,
    seconds_max: ?u32 = 600,
    /// What is written for TLC, and its own files, go into a directory
    /// here, which stays when TLC fails.
    work_dir: []const u8 = ".zig-cache/tardis-tla",
};

/// `run` and `event` say which history is the first refused, if any, and at
/// which of its events, counted from 1.
pub const Report = struct { histories: usize, refused: usize, run: usize, event: usize };

/// What one run did, in the order it told of it.
pub const Trace = struct {
    traces: *Traces,
    text: Io.Writer.Allocating,
    events: u32 = 0,
    env: Env,
    done: bool = false,

    /// Records that something happened: `name` is the event's field `event`,
    /// and the fields of the struct `fields` are its others. Numbers,
    /// `bool`, enums and text become what they are in TLA+ (enums and text
    /// both strings), structs records, slices, arrays and tuples sequences.
    /// An optional that is null has no field: ask `"x" \in DOMAIN e`.
    pub fn event(t: *Trace, name: []const u8, fields: anytype) void {
        const own = Sim.ownWork();
        defer own.end();
        // The order of events is what the check is about: no two tasks'
        // are taken for exchangeable.
        Sim.orderOwn(t, true);
        if (t.events == events_max) return t.traces.fail(error.TooManyEvents);
        t.write(name, fields) catch |e| return t.traces.fail(switch (e) {
            error.NumberTooLarge => error.NumberTooLarge,
            error.WriteFailed => error.OutOfMemory,
        });
        t.events += 1;
    }

    fn write(t: *Trace, name: []const u8, fields: anytype) ValueError!void {
        const w = &t.text.writer;
        if (t.events > 0) try w.writeByte('\n');
        try w.writeAll("[event |-> ");
        try writeText(w, name);
        inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |f| {
            comptime if (!isName(f) or std.mem.eql(u8, f, "event")) @compileError("not a field name for TLA+: " ++ f);
            _ = try writeField(w, f, @field(fields, f), false);
        }
        try w.writeByte(']');
    }

    /// Replays the run, with the decisions a search had forced on it. Empty
    /// if it does not fit.
    fn token(t: *const Trace) ![]u8 {
        const gpa = t.traces.gpa;
        const buf = try gpa.alloc(u8, token_bytes_max);
        defer gpa.free(buf);
        const o = t.env.sim.overlay;
        const text = shrink.formatToken(buf, @tagName(t.env.persona), t.env.seed, if (o) |x| x.keep else null, if (o) |x| x.forced else &.{}) orelse "";
        return gpa.dupe(u8, text);
    }

    /// The run is over, or what is of interest in it. Twice does nothing.
    pub fn end(t: *Trace) void {
        const own = Sim.ownWork();
        defer own.end();
        if (t.done) return;
        t.done = true;
        defer t.text.deinit();
        const ts = t.traces;
        ts.lock();
        defer ts.unlock();
        const have = ts.runs.getOrPut(ts.gpa, t.text.written()) catch {
            ts.failed = ts.failed orelse error.OutOfMemory;
            return;
        };
        if (have.found_existing) {
            have.value_ptr.times +|= 1;
            return;
        }
        have.key_ptr.* = ts.gpa.dupe(u8, t.text.written()) catch {
            _ = ts.runs.pop();
            ts.failed = ts.failed orelse error.OutOfMemory;
            return;
        };
        have.value_ptr.* = .{ .token = t.token() catch &.{}, .times = 1, .events = t.events };
    }
};

const token_bytes_max = 16 * 1024;

const ValueError = error{NumberTooLarge} || Io.Writer.Error;

/// True if it wrote one: null has no field.
fn writeField(w: *Io.Writer, comptime name: []const u8, value: anytype, first: bool) ValueError!bool {
    if (@typeInfo(@TypeOf(value)) == .optional) {
        return if (value) |v| writeField(w, name, v, first) else false;
    }
    if (@TypeOf(value) == @TypeOf(null)) return false;
    if (!first) try w.writeAll(", ");
    try w.writeAll(name ++ " |-> ");
    try writeValue(w, value);
    return true;
}

fn writeValue(w: *Io.Writer, value: anytype) ValueError!void {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .int, .comptime_int => {
            // The least 32-bit number is one TLC cannot read.
            const n = std.math.cast(i32, value) orelse return error.NumberTooLarge;
            if (n == std.math.minInt(i32)) return error.NumberTooLarge;
            try w.print("{d}", .{n});
        },
        .bool => try w.writeAll(if (value) "TRUE" else "FALSE"),
        .@"enum", .enum_literal => try writeText(w, @tagName(value)),
        .@"struct" => |s| {
            if (s.is_tuple) {
                try w.writeAll("<<");
                inline for (0..s.field_names.len) |i| {
                    if (i > 0) try w.writeAll(", ");
                    try writeValue(w, value[i]);
                }
                return w.writeAll(">>");
            }
            // A record has a field in TLA+, or it is no record.
            comptime var always = false;
            inline for (s.field_names) |f| {
                if (@typeInfo(@TypeOf(@field(value, f))) != .optional and @TypeOf(@field(value, f)) != @TypeOf(null)) always = true;
                comptime if (!isName(f)) @compileError("not a field name for TLA+: " ++ f);
            }
            if (!always) @compileError("a record needs a field that is always there: " ++ @typeName(T));
            try w.writeByte('[');
            var first = true;
            inline for (s.field_names) |f| {
                if (try writeField(w, f, @field(value, f), first)) first = false;
            }
            try w.writeByte(']');
        },
        .pointer => |p| switch (p.size) {
            .one => try writeValue(w, value.*),
            .slice => if (p.child == u8) try writeText(w, value) else try writeAll(w, value),
            else => @compileError("no value of TLA+: " ++ @typeName(T)),
        },
        .array => |a| if (a.child == u8) try writeText(w, &value) else try writeAll(w, &value),
        else => @compileError("no value of TLA+: " ++ @typeName(T)),
    }
}

fn writeAll(w: *Io.Writer, values: anytype) ValueError!void {
    try w.writeAll("<<");
    for (values, 0..) |v, i| {
        if (i > 0) try w.writeAll(", ");
        try writeValue(w, v);
    }
    try w.writeAll(">>");
}

/// A string of TLA+. What is not printable ASCII is written `\xNN`, as two
/// strings that differ must differ there; so a backslash that such a
/// number could follow is `\x5c`.
fn writeText(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (text, 0..) |c, i| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll(if (i + 1 < text.len and text[i + 1] == 'x') "\\\\x5c" else "\\\\"),
        ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(c),
        else => try w.print("\\\\x{x:0>2}", .{c}),
    };
    try w.writeByte('"');
}

const reserved = [_][]const u8{ "ACTION", "ASSUME", "ASSUMPTION", "AXIOM", "BY", "CASE", "CHOOSE", "CONSTANT", "CONSTANTS", "COROLLARY", "DEF", "DEFINE", "DEFS", "DOMAIN", "ELSE", "ENABLED", "EXCEPT", "EXTENDS", "HAVE", "HIDE", "IF", "IN", "INSTANCE", "LAMBDA", "LEMMA", "LET", "LOCAL", "MODULE", "NEW", "OBVIOUS", "OMITTED", "OTHER", "PICK", "PROOF", "PROPOSITION", "PROVE", "QED", "RECURSIVE", "SF_", "STATE", "STEP", "SUBSET", "SUFFICES", "TAKE", "TEMPORAL", "THEN", "THEOREM", "UNCHANGED", "UNION", "USE", "VARIABLE", "VARIABLES", "WF_", "WITH", "WITNESS" };

/// Letters, digits and `_`, with a letter, as TLA+ has it, and none of its
/// own words.
fn isName(name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    for (reserved) |r| if (std.mem.eql(u8, name, r)) return false;
    if (std.mem.startsWith(u8, name, "WF_") or std.mem.startsWith(u8, name, "SF_")) return false;
    var letter = false;
    for (name) |c| {
        if (std.ascii.isAlphabetic(c)) letter = true else if (!std.ascii.isDigit(c) and c != '_') return false;
    }
    return letter;
}

/// The specification with a run beside it: a step of the one is the next
/// event of the other. How far each run comes is printed when it is
/// farther than before, and a run that came to its end is left alone.
fn writeCheck(w: *Io.Writer, o: Options) Io.Writer.Error!void {
    try w.print(
        \\---- MODULE TardisCheck ----
        \\EXTENDS {s}, TardisRuns, TLC
        \\VARIABLES tardis_run, tardis_at
        \\ASSUME \A tardis_r \in 1..Len(TardisRuns) : TLCSet(tardis_r, 0)
        \\TardisInit ==
        \\  /\ {s}
        \\  /\ tardis_run \in 1..Len(TardisRuns)
        \\  /\ tardis_at = 1
        \\TardisNext ==
        \\  \/ /\ tardis_at <= Len(TardisRuns[tardis_run])
        \\     /\ TardisStep(TardisRuns[tardis_run][tardis_at])
        \\     /\ tardis_at' = tardis_at + 1
        \\     /\ UNCHANGED tardis_run
        \\
    , .{ o.module, o.init });
    if (o.next) |next| try w.print("     /\\ [{s}]_{s}\n", .{ next, o.vars });
    if (o.hidden) {
        try w.writeAll(
            \\  \/ /\ TardisHidden
            \\     /\ UNCHANGED <<tardis_run, tardis_at>>
            \\
        );
        if (o.next) |next| try w.print("     /\\ [{s}]_{s}\n", .{ next, o.vars });
    }
    try w.writeAll(
        \\TardisSeen ==
        \\  /\ TLCGet(tardis_run) <= Len(TardisRuns[tardis_run])
        \\  /\ IF tardis_at > TLCGet(tardis_run)
        \\     THEN TLCSet(tardis_run, tardis_at) /\ PrintT(<<"tardis", tardis_run, tardis_at>>)
        \\     ELSE TRUE
        \\====
        \\
    );
}

fn writeConfig(w: *Io.Writer, o: Options) Io.Writer.Error!void {
    try w.writeAll("INIT TardisInit\nNEXT TardisNext\nCONSTRAINT TardisSeen\nCHECK_DEADLOCK FALSE\n");
    if (o.config.len > 0) try w.print("{s}\n", .{o.config});
}

fn tail(text: []const u8) []const u8 {
    return text[text.len -| 4000..];
}
