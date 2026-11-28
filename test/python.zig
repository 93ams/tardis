//! CPython under system-call mode (revision 165): `zig build test-python
//! -Dpython=<libpython3.X.so>` links the system's libpython into the test
//! (Linux x86_64, glibc). Python starts before the run, and imports there
//! what the body uses: its standard library is on the host's disk, which a
//! run cannot see (an `import` inside the run finds nothing). The body
//! then runs Python code whose files, clock, sleeps, randomness, sockets
//! and threads are the simulation's. A module's state carried from one
//! run to the next is the program's own (`random`'s generator, seeded
//! once from the host): the body seeds it from the run's randomness. So
//! is a Python object a failed run left (a socket whose descriptor number
//! the next run gives to something else), which is why a first failure is
//! the one to read.

const std = @import("std");
const tardis = @import("tardis");
const testing = std.testing;

extern fn Py_InitializeEx(initsigs: c_int) void;
extern fn PyRun_SimpleString(command: [*:0]const u8) c_int;
extern fn Py_IsInitialized() c_int;

var started = false;

fn start() void {
    if (started) return;
    Py_InitializeEx(0);
    // What the body uses, imported while the host's disk is still there.
    _ = PyRun_SimpleString("import os, time, random, json, io, sys, hashlib, struct, socket, select, errno, threading, encodings.idna\n");
    started = true;
}

var result: c_int = -1;

fn pythonBody(env: *tardis.Env) !void {
    _ = env;
    result = PyRun_SimpleString(
        \\random.seed(os.urandom(16))  # the run's randomness, not the state from before it
        \\data = {"n": random.random(), "t": time.time()}
        \\with open("state.json", "w") as f:
        \\    json.dump(data, f)
        \\    f.flush()
        \\    os.fsync(f.fileno())
        \\time.sleep(0.25)
        \\with open("state.json") as f:
        \\    back = json.load(f)
        \\assert back == data, (back, data)
        \\assert os.path.getsize("state.json") > 0
        \\assert len(os.urandom(16)) == 16
        \\t0 = time.monotonic(); time.sleep(1.5); t1 = time.monotonic()
        \\assert 1.49 < t1 - t0 < 1.6, t1 - t0
        \\
    );
    try testing.expectEqual(@as(c_int, 0), result);
}

fn pythonNetwork(env: *tardis.Env) !void {
    _ = env;
    result = PyRun_SimpleString(
        \\import threading
        \\srv = socket.socket(); srv.bind(("127.0.0.1", 7400)); srv.listen()
        \\def serve():
        \\    c, _ = srv.accept()
        \\    while True:
        \\        b = c.recv(64)
        \\        if not b: break
        \\        c.sendall(b.upper())
        \\    c.close()
        \\t = threading.Thread(target=serve); t.start()
        \\cl = socket.create_connection(("127.0.0.1", 7400))
        \\cl.sendall(b"hello"); got = b""
        \\while len(got) < 5: got += cl.recv(64)
        \\cl.close(); t.join(); srv.close()
        \\assert got == b"HELLO", got
        \\
    );
    try testing.expectEqual(@as(c_int, 0), result);
}

var lost: u32 = 0;
var kept: u32 = 0;

fn pythonCrash(env: *tardis.Env) !void {
    result = PyRun_SimpleString(
        \\with open("d", "w") as f: f.write("x"); f.flush(); os.fsync(f.fileno())
        \\fd = os.open(".", os.O_RDONLY); os.fsync(fd); os.close(fd)
        \\with open("d", "w") as f: f.write("unsynced")
        \\
    );
    try testing.expectEqual(@as(c_int, 0), result);
    try env.crashAndReboot(.power_loss);
    // Python reads what the crash left: the unsynced bytes, or anything
    // else ext4 may leave (a run showed the new length with the old byte
    // and zeros, which a program assuming "old or new" would get wrong).
    result = PyRun_SimpleString(
        \\back = open("d", "rb").read()
        \\
    );
    try testing.expectEqual(@as(c_int, 0), result);
    var buf: [16]u8 = undefined;
    const got = env.dir.readFile(env.io, "d", &buf) catch &.{};
    if (std.mem.eql(u8, got, "unsynced")) kept += 1 else lost += 1;
}

test "python: threads and a TCP echo, and a crash that loses an unsynced write" {
    if (!tardis.syscallModeAvailable() or !tardis.syscallThreadsAvailable()) return error.SkipZigTest;
    start();
    try tardis.check(testing.allocator, pythonNetwork, .{ .iterations = 10, .mode = .syscalls });
    lost = 0;
    kept = 0;
    try tardis.check(testing.allocator, pythonCrash, .{ .iterations = 30, .mode = .syscalls, .personas = &.{.linux_ext4} });
    try testing.expect(lost > 0 and kept > 0);
}

test "python: CPython's files, clock and sleeps inside a run in system-call mode" {
    if (!tardis.syscallModeAvailable()) return error.SkipZigTest;
    start();
    try tardis.check(testing.allocator, pythonBody, .{ .iterations = 5, .mode = .syscalls });
}
