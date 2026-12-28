//! The program around an instrumented test's object (`runner.zig`).

extern fn tardis_race_tests() c_int;

pub fn main() u8 {
    return if (tardis_race_tests() == 0) 0 else 1;
}
