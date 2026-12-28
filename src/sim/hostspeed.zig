//! `Options.full_speed`: a campaign that Windows does not slow down.
//!
//! Windows runs a program whose window is not in front, or that has none,
//! at a lower clock and on the smaller cores ("EcoQoS"), unless the program
//! says that it wants its speed. Tests started by an editor, a script or a
//! build in the background are such programs: on the machine measured
//! (docs/measurements.md) a campaign took twice the time on one worker and
//! four times on twenty.

const std = @import("std");
const builtin = @import("builtin");

pub const supported = builtin.os.tag == .windows;

const windows = struct {
    const process_power_throttling = 4;
    const execution_speed: u32 = 1;
    const State = extern struct { version: u32 = 1, control_mask: u32, state_mask: u32 };

    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
    extern "kernel32" fn SetProcessInformation(process: *anyopaque, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn GetProcessInformation(process: *anyopaque, class: c_int, info: *anyopaque, len: u32) callconv(.winapi) c_int;
};

var asked: std.atomic.Value(bool) = .init(false);

/// For the rest of the process's life. False where there is nothing to
/// ask, or Windows is too old to be asked.
pub fn ask() bool {
    if (comptime !supported) return false;
    if (asked.swap(true, .monotonic)) return true;
    // The rest is as the program set it: what is not in the mask is reset.
    var state: windows.State = .{ .control_mask = 0, .state_mask = 0 };
    _ = windows.GetProcessInformation(windows.GetCurrentProcess(), windows.process_power_throttling, &state, @sizeOf(windows.State));
    state.version = 1;
    state.control_mask |= windows.execution_speed;
    state.state_mask &= ~windows.execution_speed;
    return windows.SetProcessInformation(windows.GetCurrentProcess(), windows.process_power_throttling, &state, @sizeOf(windows.State)) != 0;
}

test "full speed: Windows is told once, and has it" {
    if (comptime !supported) return error.SkipZigTest;
    if (!ask()) return error.SkipZigTest;
    var state: windows.State = .{ .control_mask = 0, .state_mask = 9 };
    if (windows.GetProcessInformation(windows.GetCurrentProcess(), windows.process_power_throttling, &state, @sizeOf(windows.State)) == 0) return error.SkipZigTest;
    try std.testing.expectEqual(windows.execution_speed, state.control_mask & windows.execution_speed);
    try std.testing.expectEqual(@as(u32, 0), state.state_mask & windows.execution_speed);
}
