//! Three public crates under TARDIS (`test/trials.zig`): each function runs
//! one of them against a property its own documentation gives, and returns 0
//! or the number of what went wrong. The crates are as they were published,
//! and know nothing of TARDIS.

mod dns;
mod files;
mod kv;

/// Runs `f` on a thread of its own: what the standard library and the crates
/// keep for a thread (a hash map's keys) is then this run's and not one
/// that an earlier run in the same process left.
pub(crate) fn fresh(f: impl FnOnce() -> i32 + Send + 'static) -> i32 {
    std::thread::spawn(f).join().unwrap()
}

/// The peers' and callers' choices follow the run's seed through `seed`.
pub(crate) struct Rng(u64);

impl Rng {
    pub(crate) fn new(seed: u64) -> Self {
        Rng(seed | 1)
    }
    pub(crate) fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 16
    }
    pub(crate) fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
    pub(crate) fn one_in(&mut self, n: u64) -> bool {
        self.below(n) == 0
    }
}
