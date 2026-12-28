//! `tempfile`: a file written aside and put in its place.

use std::io::{Read, Write};
use tempfile::NamedTempFile;

fn whole(path: &str) -> Option<Vec<u8>> {
    let mut v = Vec::new();
    match std::fs::File::open(path) {
        Ok(mut f) => f.read_to_end(&mut v).ok()?,
        Err(_) => return None,
    };
    Some(v)
}

fn version(n: u8) -> Vec<u8> {
    vec![b'a' + n; 9000 + n as usize]
}

/// Which version a file holds, if it holds one whole.
fn which(v: &[u8]) -> Option<u8> {
    let first = *v.first()?;
    let n = first.checked_sub(b'a')?;
    (v == version(n)).then_some(n)
}

fn write_aside(seed: u64, n: u8, sync: bool) -> std::io::Result<NamedTempFile> {
    fastrand::seed(seed ^ n as u64);
    let mut f = NamedTempFile::new_in("/d")?;
    f.write_all(&version(n))?;
    if sync {
        f.as_file().sync_all()?;
    }
    Ok(f)
}

/// Versions 1 to 3 replace each other while another thread reads. With
/// `sync` each is synced before it is put in its place.
#[no_mangle]
pub extern "C" fn trial_replace(seed: u64, sync: bool) -> i32 {
    let reader = std::thread::spawn(|| {
        let mut last = 0;
        for _ in 0..12 {
            if let Some(v) = whole("/d/config") {
                match which(&v) {
                    Some(n) if n >= last => last = n,
                    _ => return 1,
                }
            }
            std::thread::yield_now();
        }
        0
    });
    for n in 1..=3 {
        if let Ok(f) = write_aside(seed, n, sync) {
            // An error gives the file back, and it is removed with it.
            let _ = f.persist("/d/config");
        }
    }
    reader.join().unwrap()
}

/// The version `config` holds: -1 if there is none, -2 if it is not whole.
#[no_mangle]
pub extern "C" fn trial_config() -> i32 {
    match whole("/d/config") {
        None => -1,
        Some(v) => which(&v).map_or(-2, |n| n as i32),
    }
}

/// Four threads want one name: `persist_noclobber` lets one of them have
/// it, and says so to that one only.
#[no_mangle]
pub extern "C" fn trial_noclobber(seed: u64) -> i32 {
    let threads: Vec<_> = (1..=4u8)
        .map(|n| {
            std::thread::spawn(move || {
                let f = match write_aside(seed, n, false) {
                    Ok(f) => f,
                    Err(_) => return None,
                };
                f.persist_noclobber("/d/lock").ok().map(|_| n)
            })
        })
        .collect();
    let won: Vec<u8> = threads.into_iter().filter_map(|t| t.join().unwrap()).collect();
    let there = whole("/d/lock").and_then(|v| which(&v));
    match (won.as_slice(), there) {
        ([n], Some(m)) if *n == m => 0,
        ([], None) => 4,
        ([], Some(_)) => 1,
        ([_], _) => 2,
        _ => 3,
    }
}

/// How many files with a temporary name are left.
#[no_mangle]
pub extern "C" fn trial_leftovers() -> i32 {
    let Ok(dir) = std::fs::read_dir("/d") else { return -1 };
    dir.filter_map(|e| e.ok()).filter(|e| e.file_name().to_string_lossy().starts_with(".tmp")).count() as i32
}
