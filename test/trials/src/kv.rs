//! `redis`: the blocking client, against a server that may be slow.
//!
//! The server answers `GET k` with `v:k`, and `SET k v` with `OK` after it
//! has looked at the value: any answer to another question shows.

use crate::Rng;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::Arc;
use std::time::Duration;

fn line(r: &mut BufReader<TcpStream>) -> Option<String> {
    let mut s = String::new();
    match r.read_line(&mut s) {
        Ok(n) if n > 0 && s.ends_with("\r\n") => Some(s.trim_end().to_string()),
        _ => None,
    }
}

/// `Err` is what no client may send; `Ok(None)` the end of the connection.
fn command(r: &mut BufReader<TcpStream>) -> Result<Option<Vec<Vec<u8>>>, ()> {
    let Some(head) = line(r) else { return Ok(None) };
    let n: usize = head.strip_prefix('*').and_then(|s| s.parse().ok()).ok_or(())?;
    let mut args = Vec::new();
    for _ in 0..n {
        let Some(len) = line(r) else { return Ok(None) };
        let len: usize = len.strip_prefix('$').and_then(|s| s.parse().ok()).ok_or(())?;
        let mut arg = vec![0; len + 2];
        if r.read_exact(&mut arg).is_err() {
            return Ok(None);
        }
        if &arg[len..] != b"\r\n" {
            return Err(());
        }
        arg.truncate(len);
        args.push(arg);
    }
    Ok(Some(args))
}

pub(crate) fn value(key: &str, len: usize) -> Vec<u8> {
    key.bytes().cycle().take(len).collect()
}

/// True if the client sent something that is no command, or a value that
/// was not the caller's.
fn serve(stream: TcpStream, mut rng: Rng, slow: u64) -> bool {
    let mut out = stream.try_clone().unwrap();
    let mut r = BufReader::new(stream);
    loop {
        let args = match command(&mut r) {
            Ok(Some(a)) => a,
            Ok(None) => return false,
            Err(()) => return true,
        };
        if slow != 0 && rng.one_in(slow) {
            std::thread::sleep(Duration::from_millis(20 + rng.below(200)));
        }
        let answer = match args[0].to_ascii_uppercase().as_slice() {
            b"GET" if args.len() == 2 => {
                let mut v = format!("${}\r\nv:", args[1].len() + 2).into_bytes();
                v.extend(&args[1]);
                v.extend(b"\r\n");
                v
            }
            b"SET" if args.len() == 3 => {
                let key = String::from_utf8_lossy(&args[1]).to_string();
                if args[2] != value(&key, args[2].len()) {
                    return true;
                }
                b"+OK\r\n".to_vec()
            }
            b"CLIENT" => b"+OK\r\n".to_vec(),
            _ => return true,
        };
        // In two parts at times: the client may give up between them.
        let cut = if rng.one_in(3) { rng.below(answer.len() as u64) as usize } else { 0 };
        if out.write_all(&answer[..cut]).is_err() {
            return false;
        }
        if cut != 0 && slow != 0 && rng.one_in(slow) {
            std::thread::sleep(Duration::from_millis(20 + rng.below(100)));
        }
        if out.write_all(&answer[cut..]).is_err() {
            return false;
        }
    }
}

/// `steps` commands on one connection, opened again when `is_open` says it
/// is closed. An answer must be the one to its command: 1 if it is not, 2 if
/// a pipeline's are not, 3 if the server got what nobody sent, 4 if no
/// connection could be made. `writes`: with values of `writes` bytes, whose
/// writing may time out. `careful`: the caller opens a new connection after
/// every timeout, whatever `is_open` says.
#[no_mangle]
pub extern "C" fn trial_kv(seed: u64, steps: u32, slow: u64, writes: usize, careful: bool) -> i32 {
    crate::fresh(move || kv(seed, steps, slow, writes, careful))
}

fn kv(seed: u64, steps: u32, slow: u64, writes: usize, careful: bool) -> i32 {
    let Ok(listener) = TcpListener::bind("127.0.0.1:7000") else { return 4 };
    let done = Arc::new(AtomicBool::new(false));
    let bad = Arc::new(AtomicI32::new(0));
    let server = {
        let (done, bad) = (done.clone(), bad.clone());
        std::thread::spawn(move || {
            let mut rng = Rng::new(seed ^ 0x5555);
            let mut all = Vec::new();
            for stream in listener.incoming() {
                if done.load(Ordering::Acquire) {
                    break;
                }
                let Ok(stream) = stream else { continue };
                let (rng, bad) = (Rng::new(rng.next()), bad.clone());
                all.push(std::thread::spawn(move || {
                    if serve(stream, rng, slow) {
                        bad.store(3, Ordering::Release);
                    }
                }));
            }
            for t in all {
                let _ = t.join();
            }
        })
    };
    let result = client(&mut Rng::new(seed), steps, writes, careful);
    done.store(true, Ordering::Release);
    // One more connection, to end `accept`.
    drop(TcpStream::connect("127.0.0.1:7000"));
    let _ = server.join();
    if result != 0 { result } else { bad.load(Ordering::Acquire) }
}

/// One command whose write times out, and the next on the same connection.
/// What the server got of the first: 0 if it is what was sent, or was cut
/// short with the connection; 1 if the second command is inside it. 2: the
/// first did not fail as it was to, or the connection says it is closed.
#[no_mangle]
pub extern "C" fn trial_kv_half() -> i32 {
    crate::fresh(|| {
        let listener = TcpListener::bind("127.0.0.1:7000").unwrap();
        let server = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut out = stream.try_clone().unwrap();
            let mut r = BufReader::new(stream);
            for _ in 0..2 {
                // `CLIENT SETINFO`, twice, as the connection is made.
                let _ = command(&mut r);
                let _ = out.write_all(b"+OK\r\n");
            }
            std::thread::sleep(Duration::from_millis(400));
            let mut all = Vec::new();
            let _ = r.read_to_end(&mut all);
            all
        });
        let Some(mut con) = open() else { return 4 };
        let first = redis::cmd("SET").arg("big").arg(vec![b'x'; 5_000_000]).query::<()>(&mut con);
        if first.is_ok() || !redis::ConnectionLike::is_open(&con) {
            return 2;
        }
        con.set_write_timeout(None).unwrap();
        let _ = redis::cmd("GET").arg("other").query::<String>(&mut con);
        drop(con);
        let all = server.join().unwrap();
        let next = b"*2\r\n$3\r\nGET\r\n$5\r\nother\r\n";
        (all.len() < 5_000_000 && all.ends_with(next)) as i32
    })
}

fn open() -> Option<redis::Connection> {
    let client = redis::Client::open("redis://127.0.0.1:7000").ok()?;
    for _ in 0..20 {
        if let Ok(c) = client.get_connection() {
            c.set_read_timeout(Some(Duration::from_millis(50))).ok()?;
            c.set_write_timeout(Some(Duration::from_millis(50))).ok()?;
            return Some(c);
        }
    }
    None
}

fn client(rng: &mut Rng, steps: u32, writes: usize, careful: bool) -> i32 {
    use redis::ConnectionLike;
    let Some(mut con) = open() else { return 4 };
    let mut late = false;
    for i in 0..steps {
        if !con.is_open() || (careful && std::mem::take(&mut late)) {
            match open() {
                Some(c) => con = c,
                None => return 4,
            }
        }
        let key = format!("k{i}");
        if writes != 0 && rng.one_in(2) {
            if let Err(e) = redis::cmd("SET").arg(&key).arg(value(&key, writes)).query::<()>(&mut con) {
                late = e.is_timeout();
            }
        } else if rng.one_in(3) {
            let mut p = redis::pipe();
            for n in 0..3 {
                p.cmd("GET").arg(format!("{key}.{n}"));
            }
            if let Ok(v) = p.query::<Vec<String>>(&mut con) {
                if v != (0..3).map(|n| format!("v:{key}.{n}")).collect::<Vec<_>>() {
                    return 2;
                }
            }
        } else if let Ok(v) = redis::cmd("GET").arg(&key).query::<String>(&mut con) {
            if v != format!("v:{key}") {
                return 1;
            }
        }
    }
    0
}
