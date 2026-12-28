//! Example: a key-value store checked by random operations.
//!
//! The bug class: **a deletion that is not written down.** The store keeps
//! its values in memory and appends each change to a log, from which it is
//! read back after a crash. The buggy store deletes a key from memory only,
//! so the next restart brings the key back.
//!
//! The test writes no sequence of operations. It says what the operations
//! are (`Model`), how the store makes one (`apply`) and how it comes back
//! after a crash (`restart`); `tardis.workload` draws the rest and shrinks
//! a failure to the operations it needs: a put, a delete, a crash, a get.

const std = @import("std");
const tardis = @import("tardis");
const Io = std.Io;
const Env = tardis.Env;

const Variant = enum { buggy, fixed };
const keys = 4;

pub const options: tardis.Options = .{ .iterations = 200 };

/// What the store promises: every change it acknowledged survives a crash.
const Model = struct {
    pub const State = [keys]?u8;
    pub const Input = union(enum) {
        put: struct { key: u2, value: u8 },
        delete: u2,
        get: u2,
    };
    pub const Output = union(enum) { done, value: ?u8 };

    pub fn init() State {
        return @splat(null);
    }
    pub fn hash(s: State) u64 {
        var h: std.hash.Wyhash = .init(0);
        std.hash.autoHash(&h, s);
        return h.final();
    }
    pub fn step(s: State, input: Input, output: ?Output) ?State {
        var n = s;
        switch (input) {
            .put => |p| n[p.key] = p.value,
            .delete => |k| n[k] = null,
            .get => |k| if (output) |o| {
                if (!std.meta.eql(o.value, s[k])) return null;
            },
        }
        return n;
    }
    /// A crash leaves one state: the one it found.
    pub fn crash(s: State, _: u32, i: u32) ?State {
        return if (i == 0) s else null;
    }
};

const Store = struct {
    values: Model.State = Model.init(),
    len: u64 = 0,
    log: Io.File,
    variant: Variant,

    const Record = extern struct { key: u8, live: u8, value: u8, sum: u8 };

    fn open(io: Io, variant: Variant) !Store {
        var s: Store = .{ .log = try Io.Dir.cwd().createFile(io, "log", .{ .read = true, .truncate = false }), .variant = variant };
        errdefer s.log.close(io);
        // The log's name is as durable as what is acknowledged in it.
        const root = try Io.Dir.cwd().openFile(io, ".", .{ .allow_directory = true });
        defer root.close(io);
        try root.sync(io);
        var r: Record = undefined;
        while (try s.log.readPositionalAll(io, std.mem.asBytes(&r), s.len) == @sizeOf(Record)) : (s.len += @sizeOf(Record)) {
            // Torn by a crash: never acknowledged, and written over next.
            if (r.sum != sum(r)) break;
            s.values[r.key] = if (r.live != 0) r.value else null;
        }
        return s;
    }

    fn sum(r: Record) u8 {
        return 1 +% r.key +% r.live *% 7 +% r.value *% 31;
    }

    fn append(s: *Store, io: Io, key: u2, value: ?u8) !void {
        var r: Record = .{ .key = key, .live = @intFromBool(value != null), .value = value orelse 0, .sum = 0 };
        r.sum = sum(r);
        try s.log.writePositionalAll(io, std.mem.asBytes(&r), s.len);
        try s.log.sync(io);
        s.len += @sizeOf(Record);
    }

    pub fn apply(s: *Store, io: Io, input: Model.Input) !Model.Output {
        switch (input) {
            .put => |p| {
                try s.append(io, p.key, p.value);
                s.values[p.key] = p.value;
            },
            .delete => |k| {
                // The whole difference.
                if (s.variant == .fixed) try s.append(io, k, null);
                s.values[k] = null;
            },
            .get => |k| return .{ .value = s.values[k] },
        }
        return .done;
    }

    pub fn restart(s: *Store, env: *Env) !void {
        s.* = try open(env.io, s.variant);
    }
};

fn scenario(env: *Env, variant: Variant) !void {
    var store = try Store.open(env.io, variant);
    defer store.log.close(env.io);
    try tardis.workload.run(env, Model, &store, .{ .crashes_max = 2 });
}

pub fn buggy(env: *Env) !void {
    return scenario(env, .buggy);
}

pub fn fixed(env: *Env) !void {
    return scenario(env, .fixed);
}

test "workload_kv: a deletion not written down comes back after a crash" {
    try std.testing.expectError(error.NotLinearizable, tardis.check(std.testing.allocator, buggy, .{ .iterations = 200, .report = false }));
}

test "workload_kv: the fixed store keeps every change" {
    try tardis.check(std.testing.allocator, fixed, options);
}
