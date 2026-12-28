//! Signals between simulated processes (revision 218, plan5.md item 15).
//!
//! A signal goes to a process: one `Env.spawnProcess` started, a program
//! `std.process.spawn` started, or a node's own (0). What it does there is
//! what the process asked for:
//!
//! - nothing said: `TERM` and most others end it where it is, as `KILL`
//!   does always; `CHLD` and `WINCH` do nothing; `STOP` and `TSTP` stop it
//!   and `CONT` lets it go on;
//! - `ignore`: nothing (`KILL` and `STOP` cannot be ignored or caught);
//! - `catches`: the signal is noted, and `wait` or `take` give it to
//!   whichever task of the process asks, the lowest number first. Two of
//!   one kind before it is taken are one, as on Linux.
//!
//! A stopped process does not run: its tasks stay where they are, its
//! sleeps come to their end without it going on. Only `KILL` and `CONT`
//! reach it; the others wait for the `CONT`.
//!
//! There are no handlers here that break into a running program: a program
//! that has one and does more in it than note the signal has to say so in
//! a task that waits. In system-call mode the program's own handlers run
//! (`syssignal.zig`).

const std = @import("std");
const Sim = @import("Sim.zig");
const syssignal = @import("syssignal.zig");
const NodeId = @import("../model/net.zig").NodeId;

/// By Linux's names and numbers, on every host.
pub const Signal = enum(u8) {
    HUP = 1,
    INT = 2,
    QUIT = 3,
    ABRT = 6,
    KILL = 9,
    USR1 = 10,
    USR2 = 12,
    PIPE = 13,
    ALRM = 14,
    TERM = 15,
    CHLD = 17,
    CONT = 18,
    STOP = 19,
    TSTP = 20,
    WINCH = 28,

    /// How a process it ended ended, for its parent's `wait`. A host whose
    /// `std` has no name for the signal (Windows has few) says `.unknown`
    /// with 128 and its number.
    pub fn term(s: Signal) std.process.Child.Term {
        switch (s) {
            inline else => |c| {
                if (@TypeOf(@as(std.process.Child.Term, undefined).signal) != void) {
                    if (@hasField(std.posix.SIG, @tagName(c))) return .{ .signal = @field(std.posix.SIG, @tagName(c)) };
                }
                return .{ .unknown = 128 + @as(u32, @backingInt(c)) };
            },
        }
    }

    fn bit(s: Signal) u32 {
        return @as(u32, 1) << @intCast(@backingInt(s));
    }

    /// What it does to a process that has said nothing of it.
    fn default(s: Signal) enum { end, stop, go_on, nothing } {
        return switch (s) {
            .STOP, .TSTP => .stop,
            .CONT => .go_on,
            .CHLD, .WINCH => .nothing,
            else => .end,
        };
    }
};

/// What a process has said of signals, and what waits for it.
pub const State = struct {
    caught: u32 = 0,
    ignored: u32 = 0,
    /// Caught and not taken yet; or come while the process was stopped.
    pending: u32 = 0,
    stopped: bool = false,
};

/// `sig` is sent to process `proc` of `node`. False if there is no such
/// process (any more). Does not return to a process that ends itself.
pub fn send(s: *Sim, node: NodeId, proc: u8, sig: Signal) bool {
    if (!s.processRuns(node, proc)) return false;
    // It has its own handlers and masks: system-call mode.
    if (syssignal.asked(node, proc)) {
        syssignal.sendOuter(s, node, proc, sig);
        return true;
    }
    s.record(.note, node, proc, @backingInt(sig), "signal");
    given(s, node, proc, sig);
    return true;
}

/// It is there: what the process has said of it is done, once it runs.
fn given(s: *Sim, node: NodeId, proc: u8, sig: Signal) void {
    const st = s.signalsOf(node, proc);
    // As on Linux: one that stops and one that goes on undo each other
    // while they wait, whatever the process says of them.
    switch (sig) {
        .CONT => st.pending &= ~Signal.TSTP.bit(),
        .STOP, .TSTP => st.pending &= ~Signal.CONT.bit(),
        else => {},
    }
    if (st.stopped and sig != .KILL and sig != .CONT) {
        if (sig != .STOP and st.ignored & sig.bit() == 0) st.pending |= sig.bit();
        return;
    }
    if (sig == .CONT and st.stopped) {
        st.stopped = false;
        s.goOn(node, proc);
        // What came in the meantime, in the order of the numbers.
        const waiting = st.pending;
        st.pending &= st.caught;
        if (st.pending != 0) s.wakeSignaled(node, proc);
        for (std.enums.values(Signal)) |w| {
            if (waiting & ~st.caught & w.bit() == 0) continue;
            act(s, node, proc, w);
            // One end: what is started in its place has not been sent them.
            if (w.default() == .end) return;
        }
    }
    act(s, node, proc, sig);
}

/// System-call mode (`syssignal.zig`): number `sig` came to a process whose
/// program left it to its default.
pub fn fallBack(s: *Sim, node: NodeId, proc: u8, sig: u8) void {
    if (std.enums.fromInt(Signal, sig)) |known| return given(s, node, proc, known);
    switch (sig) {
        21, 22 => given(s, node, proc, .TSTP), // TTIN, TTOU
        23 => {}, // URG
        else => s.endBySignal(node, proc, .{ .signal = @fromBackingInt(sig) }),
    }
}

/// ... and a `CONT`, whatever it left it to: it runs again.
pub fn goesOn(s: *Sim, node: NodeId, proc: u8) void {
    if (s.signalsOf(node, proc).stopped) given(s, node, proc, .CONT);
}

fn act(s: *Sim, node: NodeId, proc: u8, sig: Signal) void {
    const st = s.signalsOf(node, proc);
    if (sig != .KILL and sig != .STOP) {
        if (st.ignored & sig.bit() != 0) return;
        if (st.caught & sig.bit() != 0) {
            st.pending |= sig.bit();
            s.wakeSignaled(node, proc);
            return;
        }
    }
    switch (sig.default()) {
        .nothing, .go_on => {},
        .stop => {
            st.stopped = true;
            s.stopProcess(node, proc);
        },
        .end => {
            // `s` goes on without the process: nothing is left to stop.
            st.* = .{};
            s.endBySignal(node, proc, sig.term());
        },
    }
}

/// A program that process `proc` of `node` started has ended. Only one
/// that asked for `CHLD` is told.
pub fn childEnded(s: *Sim, node: NodeId, proc: u8, child: u8, term: std.process.Child.Term) void {
    if (syssignal.asked(node, proc)) return if (s.processRuns(node, proc)) syssignal.childEnded(s, node, proc, child, term);
    if (!s.signals_used or !s.processRuns(node, proc)) return;
    if (s.signalsOf(node, proc).caught & Signal.CHLD.bit() != 0) given(s, node, proc, .CHLD);
}

/// The running task's process notes `sig` from now on instead of ending.
pub fn catches(s: *Sim, sig: Signal) void {
    if (sig == .KILL or sig == .STOP) @panic("tardis: no process catches or ignores KILL or STOP");
    const st = s.signalsHere();
    st.caught |= sig.bit();
    st.ignored &= ~sig.bit();
}

pub fn ignores(s: *Sim, sig: Signal) void {
    if (sig == .KILL or sig == .STOP) @panic("tardis: no process catches or ignores KILL or STOP");
    const st = s.signalsHere();
    st.ignored |= sig.bit();
    st.caught &= ~sig.bit();
    st.pending &= ~sig.bit();
}

/// A signal the running task's process has caught, if there is one.
pub fn take(s: *Sim) ?Signal {
    const st = s.signalsHere();
    const ready = st.pending & st.caught;
    if (ready == 0) return null;
    const low = ready & (~ready + 1);
    st.pending &= ~low;
    return @fromBackingInt(@as(u8, @ctz(low)));
}

/// The same, waiting for one.
pub fn wait(s: *Sim) std.Io.Cancelable!Signal {
    while (true) {
        try s.cancelPoint();
        if (take(s)) |sig| return sig;
        s.block(.signal, null, true);
    }
}
