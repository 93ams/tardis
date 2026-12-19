//! The Zig-native taint helpers and the typed checked locks (revision
//! 187): each planted bug is found and fails the run; each fixed version
//! passes.

const std = @import("std");
const tardis = @import("tardis");
const sec = @import("tardis_sec");
const Io = std.Io;
const Env = tardis.Env;
const gpa = std.testing.allocator;
const testing = std.testing;

fn options(report: ?*sec.engine.Report) tardis.Options {
    return sec.withSecurity(.{ .report = report, .base = .{ .iterations = 8, .report = false } });
}

// ---------------------------------------------------------------------------
// Labels follow the bytes

const api_key = "k3y:Zq9!pX27/vW5#mT0&hR4~bN8^cL$";
const user_input = "../../etc/passwd; rm -rf /tmp/x";

fn labels(env: *Env) !void {
    const key = try env.allocator.dupe(u8, api_key);
    defer env.allocator.free(key);
    defer std.crypto.secureZero(u8, key);
    try env.always("nothing is marked yet", !sec.labelsOf(key).any());
    sec.markSecret(key);
    try env.always("the marked bytes are secret", sec.isSecret(key));
    try env.always("and not untrusted", !sec.isTainted(key));

    // A copy in the middle of other text carries the label; so does a part.
    var line: [96]u8 = undefined;
    const text = try std.fmt.bufPrint(&line, "Authorization: Bearer {s}\r\n", .{key});
    try env.always("a formatted copy is secret", sec.isSecret(text));
    try env.always("a 12-byte part is secret", sec.isSecret(key[10..22]));
    try env.always("other text is not", !sec.labelsOf("Authorization: Bearer ").any());
    // Fewer than 8 bytes cannot be followed.
    try env.always("7 bytes are too few to follow", !sec.isSecret(key[0..7]));

    const input = try env.allocator.dupe(u8, user_input);
    defer env.allocator.free(input);
    sec.markTainted(input);
    try env.always("markTainted taints", sec.isTainted(input));
    try env.always("tainted is not secret", !sec.isSecret(input));
    var both: [128]u8 = undefined;
    const mixed = try std.fmt.bufPrint(&both, "{s}|{s}", .{ input, key });
    const l = sec.labelsOf(mixed);
    try env.always("a buffer can carry both", l.secret and l.untrusted and !l.tenant_data);
    sec.markSanitized(input);
    try env.always("markSanitized clears the taint", !sec.isTainted(input));
    try env.always("and leaves the secret", sec.isSecret(mixed));
}

test "taint: labels follow copies, parts and formatted text" {
    try tardis.check(gpa, labels, options(null));
}

test "taint: without the engine every helper is inert" {
    try testing.expect(!sec.labelsOf(api_key).any());
    sec.markTainted(user_input);
    try testing.expect(!sec.isTainted(user_input));
    try testing.expect(sec.checkSink(.log, api_key));
    // In a simulation without the security layer, too (a build with
    // `-Dsec` has no such simulation: every check has the layer).
    if (tardis.security_by_default) return;
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            sec.markSecret(api_key);
            sec.markTainted(user_input);
            try env.always("no engine, no labels", !sec.labelsOf(api_key).any() and !sec.isTainted(user_input));
            try env.always("no engine, every sink is clean", sec.checkSink(.manifest, api_key));
        }
    }.run, .{ .iterations = 2, .report = false, .security = null });
}

// ---------------------------------------------------------------------------
// Declared sinks: a manifest, a log, a payload

const Manifest = struct {
    name: []const u8,
    token: []const u8,
    origin: []const u8,

    /// The bug (`leak`): the token is written out with the rest.
    fn serialize(m: Manifest, w: *Io.Writer, leak: bool) !void {
        try w.print("name = {s}\n", .{m.name});
        if (leak) try w.print("token = {s}\n", .{m.token}) else try w.writeAll("token = <redacted>\n");
        try w.print("origin = {s}\n", .{m.origin});
    }
};

fn writeManifest(env: *Env, leak: bool, raw_origin: bool) !void {
    const token = try env.allocator.dupe(u8, api_key);
    defer env.allocator.free(token);
    defer std.crypto.secureZero(u8, token);
    sec.markSecret(token);
    const origin = try env.allocator.dupe(u8, user_input);
    defer env.allocator.free(origin);
    sec.markTainted(origin);
    // The fixed program validates the origin before it stores it.
    if (!raw_origin) sec.markSanitized(origin);

    // Serialized into memory: core's own scan of file and network writes
    // never sees these bytes. Only the declared sink does.
    var out: [512]u8 = undefined;
    var fixed: Io.Writer = .fixed(&out);
    var small: [16]u8 = undefined;
    var sink: sec.SinkWriter = .init(&fixed, .manifest, &small);
    const m: Manifest = .{ .name = "pkg", .token = token, .origin = origin };
    try m.serialize(&sink.writer, leak);
    try sink.writer.flush();
    try env.always("the writer passed everything on", std.mem.indexOf(u8, fixed.buffered(), "origin = ") != null);
    try env.always("the writer says whether it was clean", sink.clean == !(leak or raw_origin));
}

fn manifestClean(env: *Env) !void {
    return writeManifest(env, false, false);
}

fn manifestLeaksToken(env: *Env) !void {
    return writeManifest(env, true, false);
}

fn manifestKeepsRawInput(env: *Env) !void {
    return writeManifest(env, false, true);
}

test "sinks: a secret serialized into a manifest is CWE-312, through a 16-byte buffer" {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, manifestLeaksToken, options(&report)));
    try testing.expectEqual(@as(u16, 312), report.findings[0].cwe);
    try testing.expectEqual(sec.engine.Kind.secret_in_sink, report.findings[0].kind);
    try testing.expectEqual(@as(u16, @backingInt(sec.DeclaredSink.manifest)), report.findings[0].detail[0]);
    try tardis.check(gpa, manifestClean, options(null));
}

test "sinks: untrusted bytes stored unvalidated are CWE-74" {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, manifestKeepsRawInput, options(&report)));
    try testing.expectEqual(@as(u16, 74), report.findings[0].cwe);
    try testing.expectEqual(sec.engine.Kind.tainted_in_sink, report.findings[0].kind);
}

fn logLine(env: *Env, comptime what: enum { clean, secret, injected, tenant }) !void {
    const token = try env.allocator.dupe(u8, api_key);
    defer env.allocator.free(token);
    defer std.crypto.secureZero(u8, token);
    sec.markSecret(token);
    const input = try env.allocator.dupe(u8, user_input);
    defer env.allocator.free(input);
    sec.markTainted(input);
    const row = try env.allocator.dupe(u8, "tenant-7:order=4411;card=visa-9921");
    defer env.allocator.free(row);
    sec.markTenant(row, 7);

    var buf: [160]u8 = undefined;
    const line = switch (what) {
        .clean => try std.fmt.bufPrint(&buf, "login ok for user {d}", .{42}),
        .secret => try std.fmt.bufPrint(&buf, "login ok, token={s}", .{token}),
        .injected => try std.fmt.bufPrint(&buf, "bad path: {s}", .{input}),
        .tenant => try std.fmt.bufPrint(&buf, "row: {s}", .{row}),
    };
    const refused = if (what == .tenant)
        // Tenant data is refused only where the caller says so.
        sec.checkSink(.log, line) and !sec.checkSinkFor(.log, line, .{ .tenant_data = true })
    else
        !sec.checkSink(.log, line);
    try env.always("checkSink says whether the line was clean", refused == (what != .clean));
}

test "sinks: a secret in a log line is CWE-532, untrusted bytes CWE-117, tenant data CWE-668 on request" {
    const cases = .{
        .{ .secret, 532, sec.engine.Kind.secret_in_sink },
        .{ .injected, 117, sec.engine.Kind.tainted_in_sink },
        .{ .tenant, 668, sec.engine.Kind.secret_in_sink },
    };
    inline for (cases) |c| {
        var report: sec.engine.Report = .{};
        const body = struct {
            fn run(env: *Env) !void {
                return logLine(env, c[0]);
            }
        }.run;
        try testing.expectError(error.SecurityViolation, tardis.check(gpa, body, options(&report)));
        try testing.expectEqual(@as(u16, c[1]), report.findings[0].cwe);
        try testing.expectEqual(c[2], report.findings[0].kind);
        try testing.expectEqual(@as(u16, @backingInt(sec.DeclaredSink.log)), report.findings[0].detail[0]);
    }
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return logLine(env, .clean);
        }
    }.run, options(null));
}

fn payload(env: *Env, leak: bool) !void {
    const token = try env.allocator.dupe(u8, api_key);
    defer env.allocator.free(token);
    defer std.crypto.secureZero(u8, token);
    sec.markSecret(token);
    var buf: [200]u8 = undefined;
    const body = if (leak)
        try std.fmt.bufPrint(&buf, "{{\"event\":\"sync\",\"debug\":\"{s}\"}}", .{token})
    else
        try std.fmt.bufPrint(&buf, "{{\"event\":\"sync\",\"debug\":null}}", .{});
    // The secret is 16 bytes into a window the check sees whole, and the
    // offset in the report is where it starts.
    _ = sec.checkSink(.payload, body);
}

test "sinks: a secret in a request body is CWE-201, with its offset" {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return payload(env, true);
        }
    }.run, options(&report)));
    try testing.expectEqual(@as(u16, 201), report.findings[0].cwe);
    try testing.expectEqual(@as(u32, "{\"event\":\"sync\",\"debug\":\"".len), report.findings[0].offset);
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            return payload(env, false);
        }
    }.run, options(null));
}

// ---------------------------------------------------------------------------
// CheckedMutex(class) and CheckedRwLock(class)

const Class = enum(u8) { table = 1, index = 2, journal = 3 };

const Store = struct {
    table: sec.CheckedRwLock(Class.table) = .init,
    index: sec.CheckedMutex(Class.index) = .init,
    journal: sec.CheckedMutex(Class.journal) = .init,
    rows: u32 = 0,
    indexed: u32 = 0,
};

comptime {
    std.debug.assert(sec.CheckedMutex(Class.index).lock_class == 2);
    std.debug.assert(sec.CheckedRwLock(Class.table).lock_class == 1);
    std.debug.assert(sec.CheckedMutex(7).lock_class == 7);
    // One class, one type: two classes cannot be mixed up by assignment.
    std.debug.assert(sec.CheckedMutex(Class.index) != sec.CheckedMutex(Class.journal));
    std.debug.assert(sec.CheckedMutex(Class.index) == sec.CheckedMutex(Class.index));
}

fn insert(io: Io, s: *Store) Io.Cancelable!void {
    try s.table.lock(io);
    defer s.table.unlock(io);
    try s.index.lock(io);
    defer s.index.unlock(io);
    s.rows += 1;
    s.indexed += 1;
}

/// Reads under the shared lock. The bug (`inverted`): the index first.
fn lookup(io: Io, s: *Store, inverted: bool) Io.Cancelable!void {
    if (inverted) {
        try s.index.lock(io);
        defer s.index.unlock(io);
        try s.table.lockShared(io);
        defer s.table.unlockShared(io);
        std.debug.assert(s.rows == s.indexed);
    } else {
        try s.table.lockShared(io);
        defer s.table.unlockShared(io);
        try s.index.lock(io);
        defer s.index.unlock(io);
        std.debug.assert(s.rows == s.indexed);
    }
}

fn storeRun(env: *Env, inverted: bool) !void {
    var s: Store = .{};
    // One after the other in virtual time: no schedule deadlocks, and
    // only the lock order shows the bug.
    try insert(env.io, &s);
    try env.io.sleep(.fromMilliseconds(1), .awake);
    try lookup(env.io, &s, inverted);
}

fn storeInverted(env: *Env) !void {
    return storeRun(env, true);
}

fn storeOrdered(env: *Env) !void {
    return storeRun(env, false);
}

test "checked locks: a shared lock taken in the other order is CWE-833 with no deadlock" {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, storeInverted, options(&report)));
    try testing.expectEqual(@as(u16, 833), report.findings[0].cwe);
    // Held `index`, took `table`, after `table -> index` was seen.
    try testing.expectEqual([2]u16{ @backingInt(Class.index), @backingInt(Class.table) }, report.findings[0].detail);
    try tardis.check(gpa, storeOrdered, options(null));
}

fn tryOrder(env: *Env) !void {
    var s: Store = .{};
    const io = env.io;
    // journal, then index.
    try s.journal.lock(io);
    try s.index.lock(io);
    s.index.unlock(io);
    s.journal.unlock(io);
    // index held, journal only tried: nothing waits, so no inversion.
    try s.index.lock(io);
    try env.always("the journal is free", s.journal.tryLock());
    s.journal.unlock(io);
    s.index.unlock(io);
    // A lock taken with tryLock still orders what is taken under it:
    // table (tried) then journal, and now journal then table.
    try env.always("the table is free", s.table.tryLock(io));
    try s.journal.lock(io);
    s.journal.unlock(io);
    s.table.unlock(io);
    if (env.iteration % 2 == 1) {
        try s.journal.lock(io);
        defer s.journal.unlock(io);
        try s.table.lockShared(io); // CWE-833
        s.table.unlockShared(io);
    }
}

test "checked locks: tryLock is ordered after nothing, and orders what follows" {
    var report: sec.engine.Report = .{};
    try testing.expectError(error.SecurityViolation, tardis.check(gpa, tryOrder, options(&report)));
    try testing.expectEqual([2]u16{ @backingInt(Class.journal), @backingInt(Class.table) }, report.findings[0].detail);
    var one = options(null);
    one.iterations = 1; // iteration 0 never inverts
    try tardis.check(gpa, tryOrder, one);
}

fn slowReader(io: Io, s: *Store, seen: *u32) Io.Cancelable!void {
    try s.table.lockShared(io);
    defer s.table.unlockShared(io);
    const rows = s.rows;
    try io.sleep(.fromMicroseconds(5), .awake);
    if (rows != s.rows) seen.* += 1;
}

fn writerTask(io: Io, s: *Store) Io.Cancelable!void {
    var i: u32 = 0;
    while (i < 3) : (i += 1) try insert(io, s);
}

/// The upgrade bug through the checked lock: its scheduling points let a
/// second task in between the shared read and the exclusive write.
fn upgrade(io: Io, s: *Store) Io.Cancelable!void {
    try s.table.lockShared(io);
    const rows = s.rows;
    s.table.unlockShared(io);
    try s.table.lock(io);
    defer s.table.unlock(io);
    s.rows = rows + 1;
}

test "checked locks: they exclude as the plain locks do, and their scheduling points find an upgrade bug" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var s: Store = .{};
            var torn: u32 = 0;
            var group: Io.Group = .init;
            try group.concurrent(env.io, writerTask, .{ env.io, &s });
            try group.concurrent(env.io, writerTask, .{ env.io, &s });
            try group.concurrent(env.io, slowReader, .{ env.io, &s, &torn });
            try group.concurrent(env.io, slowReader, .{ env.io, &s, &torn });
            try group.await(env.io);
            try env.always("no reader saw a write under its shared lock", torn == 0);
            try env.always("every insert landed", s.rows == 6 and s.indexed == 6);
        }
    }.run, sec.withSecurity(.{ .base = .{ .iterations = 100, .report = false } }));

    try testing.expectError(error.AssertionFailed, tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            var s: Store = .{};
            var group: Io.Group = .init;
            try group.concurrent(env.io, upgrade, .{ env.io, &s });
            try group.concurrent(env.io, upgrade, .{ env.io, &s });
            try group.await(env.io);
            try env.always("no lost update", s.rows == 2);
        }
    }.run, sec.withSecurity(.{ .base = .{ .iterations = 200, .report = false } })));
}

fn waitTurn(io: Io, m: *sec.CheckedMutex(Class.index), cond: *Io.Condition, ready: *bool) Io.Cancelable!void {
    try m.lock(io);
    defer m.unlock(io);
    while (!ready.*) try cond.wait(io, m.raw());
}

test "checked locks: a condition waits on the mutex inside, and a canceled lock is not held" {
    try tardis.check(gpa, struct {
        fn run(env: *Env) !void {
            const io = env.io;
            var m: sec.CheckedMutex(Class.index) = .init;
            var j: sec.CheckedMutex(Class.journal) = .init;
            var cond: Io.Condition = .init;
            var ready = false;
            var group: Io.Group = .init;
            try group.concurrent(io, waitTurn, .{ io, &m, &cond, &ready });
            try io.sleep(.fromMilliseconds(1), .awake);
            try m.lock(io);
            ready = true;
            cond.signal(io);
            m.unlock(io);
            try group.await(io);

            // A task canceled while it waits for the lock does not hold
            // its class: index then journal here is no inversion of the
            // journal -> index it never completed.
            try m.lock(io);
            var waiters: Io.Group = .init;
            try waiters.concurrent(io, struct {
                fn f(io2: Io, jm: *sec.CheckedMutex(Class.journal), im: *sec.CheckedMutex(Class.index)) Io.Cancelable!void {
                    try jm.lock(io2);
                    defer jm.unlock(io2);
                    try im.lock(io2);
                    im.unlock(io2);
                }
            }.f, .{ io, &j, &m });
            try io.sleep(.fromMilliseconds(1), .awake);
            waiters.cancel(io);
            m.unlock(io);
            try env.always("both locks are free again", m.tryLock() and j.tryLock());
            j.unlock(io);
            m.unlock(io);
        }
    }.run, sec.withSecurity(.{ .base = .{ .iterations = 50, .report = false } }));
}
