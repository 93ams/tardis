//! A Rust program for `test/rust.zig`: the standard library's threads,
//! locks, channels, clock, files and sockets, and tokio's two runtimes.
//! Each function returns 0, or the number of the step that went wrong.

use std::io::{Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

/// Four threads add to a counter under a mutex and report on a channel.
#[no_mangle]
pub extern "C" fn rust_threads() -> i32 {
    let counter = Arc::new(Mutex::new(0u64));
    let (tx, rx) = mpsc::channel::<u64>();
    let mut handles = Vec::new();
    for id in 0..4u64 {
        let counter = counter.clone();
        let tx = tx.clone();
        handles.push(std::thread::spawn(move || {
            for _ in 0..50 {
                let mut held = counter.lock().unwrap();
                let seen = *held;
                std::thread::yield_now();
                *held = seen + 1;
            }
            tx.send(id).unwrap();
        }));
    }
    drop(tx);
    let mut sum = 0;
    for id in rx {
        sum += id;
    }
    for h in handles {
        if h.join().is_err() {
            return 1;
        }
    }
    if sum != 6 {
        return 2;
    }
    if *counter.lock().unwrap() != 200 {
        return 3;
    }
    0
}

/// A sleep and a condition variable's timed wait pass in virtual time.
/// Returns the nanoseconds the clock moved, or a negative step number.
#[no_mangle]
pub extern "C" fn rust_time() -> i64 {
    let before = Instant::now();
    let pair = Arc::new((Mutex::new(false), Condvar::new()));
    let waker = pair.clone();
    let t = std::thread::spawn(move || {
        std::thread::sleep(Duration::from_secs(3600));
        *waker.0.lock().unwrap() = true;
        waker.1.notify_one();
    });
    let mut ready = pair.0.lock().unwrap();
    let mut timeouts = 0;
    while !*ready {
        let (guard, result) = pair.1.wait_timeout(ready, Duration::from_secs(1000)).unwrap();
        ready = guard;
        if result.timed_out() {
            timeouts += 1;
        }
    }
    drop(ready);
    if t.join().is_err() {
        return -1;
    }
    if timeouts != 3 {
        return -2;
    }
    before.elapsed().as_nanos() as i64
}

/// A file written, synced, renamed and read back; a directory listed.
#[no_mangle]
pub extern "C" fn rust_files() -> i32 {
    if std::fs::create_dir_all("data/sub").is_err() {
        return 1;
    }
    let Ok(mut f) = std::fs::File::create("data/sub/new.tmp") else { return 2 };
    if f.write_all(b"hello from rust").is_err() || f.sync_all().is_err() {
        return 3;
    }
    drop(f);
    if std::fs::rename("data/sub/new.tmp", "data/sub/kept").is_err() {
        return 4;
    }
    let Ok(dir) = std::fs::File::open("data/sub") else { return 5 };
    if dir.sync_all().is_err() {
        return 6;
    }
    let Ok(text) = std::fs::read_to_string("data/sub/kept") else { return 7 };
    if text != "hello from rust" {
        return 8;
    }
    let Ok(entries) = std::fs::read_dir("data/sub") else { return 9 };
    let names: Vec<_> = entries.filter_map(|e| e.ok()).map(|e| e.file_name()).collect();
    if names.len() != 1 || names[0] != "kept" {
        return 10;
    }
    match std::fs::metadata("data/sub/kept") {
        Ok(m) if m.len() == 15 && m.is_file() => 0,
        _ => 11,
    }
}

/// Reads what `rust_files` kept, after a crash. 0 when it is whole.
#[no_mangle]
pub extern "C" fn rust_files_kept() -> i32 {
    match std::fs::read_to_string("data/sub/kept") {
        Ok(text) if text == "hello from rust" => 0,
        Ok(_) => 1,
        Err(_) => 2,
    }
}

/// A pair of connected Unix-domain sockets (`socketpair`): a thread
/// echoes on one end what the caller writes to the other, more than the
/// pair holds, and stops when the caller shuts its writing down.
#[no_mangle]
pub extern "C" fn rust_unix_pair() -> i32 {
    use std::os::unix::net::UnixStream;
    let Ok((mut mine, mut theirs)) = UnixStream::pair() else { return 1 };
    let echo = std::thread::spawn(move || -> usize {
        let mut total = 0;
        let mut buf = [0u8; 1000];
        loop {
            match theirs.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => {
                    if theirs.write_all(&buf[..n]).is_err() {
                        break;
                    }
                    total += n;
                }
            }
        }
        total
    });
    let Ok(mut reader) = mine.try_clone() else { return 2 };
    let read = std::thread::spawn(move || -> Option<Vec<u8>> {
        let mut all = Vec::new();
        reader.read_to_end(&mut all).ok()?;
        Some(all)
    });
    let sent: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
    if mine.write_all(&sent).is_err() {
        return 3;
    }
    if mine.shutdown(std::net::Shutdown::Write).is_err() {
        return 4;
    }
    if echo.join().unwrap_or(0) != sent.len() {
        return 5;
    }
    match read.join() {
        Ok(Some(all)) if all == sent => {}
        _ => return 6,
    }
    // Timeouts are `rust_timeouts`'s.
    if mine.peer_addr().map(|a| a.is_unnamed()).unwrap_or(false) { 0 } else { 7 }
}

/// `try_clone` (a `dup`): one connection read by a thread and written by
/// another, and one file under two handles that share a position.
#[no_mangle]
pub extern "C" fn rust_try_clone() -> i32 {
    use std::io::{Seek, SeekFrom};
    let Ok(listener) = std::net::TcpListener::bind("127.0.0.1:7010") else { return 1 };
    let server = std::thread::spawn(move || {
        let (mut conn, _) = listener.accept().unwrap();
        let mut buf = [0u8; 64];
        loop {
            let n = conn.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            conn.write_all(&buf[..n]).unwrap();
        }
    });
    let Ok(mut writer) = std::net::TcpStream::connect("127.0.0.1:7010") else { return 2 };
    let Ok(mut reader) = writer.try_clone() else { return 3 };
    let read = std::thread::spawn(move || -> usize {
        let mut total = 0;
        let mut buf = [0u8; 64];
        while total < 200 {
            match reader.read(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(n) => total += n,
            }
        }
        total
    });
    for _ in 0..5 {
        if writer.write_all(&[7u8; 40]).is_err() {
            return 4;
        }
    }
    if read.join().unwrap_or(0) != 200 {
        return 5;
    }
    // The reader's handle went with its thread; this is the last one, and
    // the server reads the end only now.
    drop(writer);
    if server.join().is_err() {
        return 6;
    }
    let Ok(mut f) = std::fs::OpenOptions::new().read(true).write(true).create(true).truncate(true).open("clone.txt") else {
        return 7;
    };
    let Ok(mut g) = f.try_clone() else { return 8 };
    if f.write_all(b"abcdef").is_err() {
        return 9;
    }
    if g.seek(SeekFrom::Start(2)).is_err() {
        return 10;
    }
    drop(g);
    let mut two = [0u8; 2];
    if f.read_exact(&mut two).is_err() || &two != b"cd" {
        return 11;
    }
    0
}

/// A blocking TCP echo: a thread serves, three threads are clients.
#[no_mangle]
pub extern "C" fn rust_tcp() -> i32 {
    let Ok(listener) = std::net::TcpListener::bind("127.0.0.1:7000") else { return 1 };
    let served = Arc::new(AtomicU64::new(0));
    let count = served.clone();
    let server = std::thread::spawn(move || {
        let mut workers = Vec::new();
        for _ in 0..3 {
            let (mut conn, _) = listener.accept().unwrap();
            let count = count.clone();
            workers.push(std::thread::spawn(move || {
                let mut buf = [0u8; 64];
                loop {
                    let n = conn.read(&mut buf).unwrap();
                    if n == 0 {
                        break;
                    }
                    conn.write_all(&buf[..n]).unwrap();
                    count.fetch_add(n as u64, Ordering::SeqCst);
                }
            }));
        }
        for w in workers {
            w.join().unwrap();
        }
    });
    let mut clients = Vec::new();
    for id in 0..3u8 {
        clients.push(std::thread::spawn(move || -> bool {
            let Ok(mut conn) = std::net::TcpStream::connect("127.0.0.1:7000") else { return false };
            let msg = [b'a' + id; 40];
            for _ in 0..5 {
                if conn.write_all(&msg).is_err() {
                    return false;
                }
                let mut back = [0u8; 40];
                if conn.read_exact(&mut back).is_err() || back != msg {
                    return false;
                }
            }
            true
        }));
    }
    for c in clients {
        if !c.join().unwrap_or(false) {
            return 2;
        }
    }
    if server.join().is_err() {
        return 3;
    }
    if served.load(Ordering::SeqCst) != 600 {
        return 4;
    }
    0
}

/// `TcpStream::peek` and `UdpSocket::peek_from`: a look leaves the bytes
/// to be read.
#[no_mangle]
pub extern "C" fn rust_peek() -> i32 {
    let Ok(listener) = std::net::TcpListener::bind("127.0.0.1:7600") else { return 1 };
    let server = std::thread::spawn(move || {
        let Ok((mut c, _)) = listener.accept() else { return false };
        c.write_all(b"abc").is_ok()
    });
    let Ok(mut c) = std::net::TcpStream::connect("127.0.0.1:7600") else { return 2 };
    let mut buf = [0u8; 8];
    let Ok(n) = c.peek(&mut buf) else { return 3 };
    if n == 0 || buf[..n] != b"abc"[..n] {
        return 4;
    }
    let mut all = [0u8; 3];
    if c.read_exact(&mut all).is_err() || &all != b"abc" || !server.join().unwrap_or(false) {
        return 5;
    }
    let Ok(rx) = std::net::UdpSocket::bind("127.0.0.1:7601") else { return 6 };
    let Ok(tx) = std::net::UdpSocket::bind("127.0.0.1:0") else { return 7 };
    if tx.send_to(b"dgram", "127.0.0.1:7601").is_err() {
        return 8;
    }
    let (Ok((n, from)), Ok(here)) = (rx.peek_from(&mut buf), tx.local_addr()) else { return 9 };
    if &buf[..n] != b"dgram" || from != here {
        return 10;
    }
    match rx.recv_from(&mut buf) {
        Ok((5, _)) if &buf[..5] == b"dgram" => 0,
        _ => 11,
    }
}

/// A server on a Unix-domain socket and its clients, each in a thread:
/// `UnixListener` on a path and on an abstract name, `UnixStream::connect`,
/// and the names each end sees.
#[no_mangle]
pub extern "C" fn rust_unix_listener() -> i32 {
    use std::os::linux::net::SocketAddrExt;
    use std::os::unix::net::{SocketAddr, UnixListener, UnixStream};
    fn serve(listener: UnixListener, clients: usize) -> std::thread::JoinHandle<bool> {
        std::thread::spawn(move || {
            for _ in 0..clients {
                let Ok((mut conn, _)) = listener.accept() else { return false };
                let mut buf = [0u8; 5];
                if conn.read_exact(&mut buf).is_err() || conn.write_all(&buf).is_err() {
                    return false;
                }
            }
            true
        })
    }
    fn echoes(mut c: UnixStream, msg: &[u8; 5]) -> bool {
        let mut back = [0u8; 5];
        c.write_all(msg).is_ok() && c.read_exact(&mut back).is_ok() && &back == msg
    }
    let Ok(listener) = UnixListener::bind("/echo.sock") else { return 1 };
    match listener.local_addr() {
        Ok(a) if a.as_pathname() == Some(std::path::Path::new("/echo.sock")) => {}
        _ => return 2,
    }
    let server = serve(listener, 3);
    let mut clients = Vec::new();
    for id in 0..3u8 {
        clients.push(std::thread::spawn(move || -> bool {
            let Ok(c) = UnixStream::connect("/echo.sock") else { return false };
            echoes(c, &[b'a' + id; 5])
        }));
    }
    for c in clients {
        if !c.join().unwrap_or(false) {
            return 3;
        }
    }
    if !server.join().unwrap_or(false) {
        return 4;
    }
    // The file stays after the listener is gone, and a bind there fails.
    if UnixListener::bind("/echo.sock").is_ok() {
        return 5;
    }
    let Ok(abs) = SocketAddr::from_abstract_name(b"tardis-rust") else { return 6 };
    let Ok(listener) = UnixListener::bind_addr(&abs) else { return 7 };
    let server = serve(listener, 1);
    let Ok(c) = UnixStream::connect_addr(&abs) else { return 8 };
    match c.peer_addr() {
        Ok(a) if a.as_abstract_name() == Some(&b"tardis-rust"[..]) => {}
        _ => return 9,
    }
    if !echoes(c, b"hello") || !server.join().unwrap_or(false) {
        return 10;
    }
    0
}

/// `set_read_timeout` and `set_write_timeout` on a TCP stream and on a
/// Unix-domain pair: a read with nothing coming, or a write to a peer
/// that reads nothing, gives up after the timeout in virtual time.
#[no_mangle]
pub extern "C" fn rust_timeouts() -> i32 {
    use std::io::ErrorKind;
    use std::time::{Duration, Instant};
    let timed_out = |e: &std::io::Error| matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut);
    let Ok(listener) = std::net::TcpListener::bind("127.0.0.1:7400") else { return 1 };
    let Ok(mut client) = std::net::TcpStream::connect("127.0.0.1:7400") else { return 2 };
    let Ok((_conn, _)) = listener.accept() else { return 3 };
    let wait = Duration::from_millis(40);
    if client.set_read_timeout(Some(wait)).is_err() || client.read_timeout().ok() != Some(Some(wait)) {
        return 4;
    }
    let start = Instant::now();
    let mut buf = [0u8; 16];
    match client.read(&mut buf) {
        Err(e) if timed_out(&e) => {}
        _ => return 5,
    }
    if start.elapsed() != wait {
        return 6;
    }
    // A write to a peer that reads nothing: what fits, then the timeout.
    if client.set_write_timeout(Some(Duration::from_millis(10))).is_err() {
        return 7;
    }
    let block = vec![7u8; 64 * 1024];
    let mut sent = 0usize;
    loop {
        match client.write(&block) {
            Ok(n) => sent += n,
            Err(e) if timed_out(&e) => break,
            Err(_) => return 8,
        }
        if sent > 1 << 24 {
            return 9;
        }
    }
    if sent == 0 {
        return 10;
    }
    let Ok((mut a, _b)) = std::os::unix::net::UnixStream::pair() else { return 11 };
    if a.set_read_timeout(Some(Duration::from_millis(15))).is_err() {
        return 12;
    }
    let start = Instant::now();
    match a.read(&mut buf) {
        Err(e) if timed_out(&e) => {}
        _ => return 13,
    }
    if start.elapsed() != Duration::from_millis(15) {
        return 14;
    }
    0
}

/// A `HashMap`'s keys come from `getrandom`: the order of its entries
/// follows the seed. Returns a digest of the order.
#[no_mangle]
pub extern "C" fn rust_hash_order() -> u64 {
    let t = std::thread::spawn(|| {
        let mut map = std::collections::HashMap::new();
        for i in 0..64u64 {
            map.insert(i, ());
        }
        map.keys().fold(0u64, |acc, k| acc.wrapping_mul(1099511628211).wrapping_add(*k))
    });
    t.join().unwrap_or(0)
}

/// How many threads the standard library says are worth starting.
#[no_mangle]
pub extern "C" fn rust_parallelism() -> usize {
    std::thread::available_parallelism().map(|n| n.get()).unwrap_or(0)
}

#[cfg(feature = "tokio")]
mod with_tokio {
    use std::time::Duration;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    async fn echo(clients: u8) -> i32 {
        let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:7100").await else { return 1 };
        let server = tokio::spawn(async move {
            let mut tasks = Vec::new();
            for _ in 0..clients {
                let (mut conn, _) = listener.accept().await.unwrap();
                tasks.push(tokio::spawn(async move {
                    let mut buf = [0u8; 64];
                    loop {
                        let n = conn.read(&mut buf).await.unwrap();
                        if n == 0 {
                            break;
                        }
                        conn.write_all(&buf[..n]).await.unwrap();
                    }
                }));
            }
            for t in tasks {
                t.await.unwrap();
            }
        });
        let mut tasks = Vec::new();
        for id in 0..clients {
            tasks.push(tokio::spawn(async move {
                let Ok(mut conn) = tokio::net::TcpStream::connect("127.0.0.1:7100").await else { return false };
                let msg = [b'a' + id; 40];
                for _ in 0..5 {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                    if conn.write_all(&msg).await.is_err() {
                        return false;
                    }
                    let mut back = [0u8; 40];
                    if conn.read_exact(&mut back).await.is_err() || back != msg {
                        return false;
                    }
                }
                true
            }));
        }
        for t in tasks {
            if !t.await.unwrap_or(false) {
                return 2;
            }
        }
        // A channel between tasks, and a timeout that expires.
        let (tx, mut rx) = tokio::sync::mpsc::channel::<u32>(1);
        tokio::spawn(async move {
            for i in 0..10 {
                tx.send(i).await.unwrap();
            }
        });
        let mut sum = 0;
        while let Some(v) = rx.recv().await {
            sum += v;
        }
        if sum != 45 {
            return 3;
        }
        if tokio::time::timeout(Duration::from_secs(60), std::future::pending::<()>()).await.is_ok() {
            return 4;
        }
        if server.await.is_err() {
            return 5;
        }
        0
    }

    /// A seed for tokio's scheduler from this run's `getrandom` (a new
    /// thread's hash keys are drawn from it). Left to itself tokio seeds
    /// each runtime from a counter the process keeps, so the second run
    /// of a seed would not be the first. `rng_seed` needs
    /// `--cfg tokio_unstable` (`.cargo/config.toml`).
    pub(crate) fn seed() -> tokio::runtime::RngSeed {
        use std::hash::BuildHasher;
        let n = std::collections::hash_map::RandomState::new().hash_one(0u8);
        tokio::runtime::RngSeed::from_bytes(&n.to_le_bytes())
    }

    /// tokio's single-threaded runtime: epoll, an eventfd, timers.
    ///
    /// On a thread of its own. The standard library keeps thread-local
    /// state that is seeded once (hash keys): on the caller's thread it
    /// would outlive the run, and the next run of the same seed would
    /// differ. A new thread's is seeded from this run's `getrandom`.
    #[no_mangle]
    pub extern "C" fn rust_tokio_current() -> i32 {
        std::thread::spawn(|| {
            let Ok(rt) = tokio::runtime::Builder::new_current_thread().enable_all().rng_seed(seed()).build() else { return 100 };
            rt.block_on(echo(3))
        })
        .join()
        .unwrap_or(101)
    }

    /// tokio's work-stealing runtime as most programs build it: as many
    /// workers as the machine has processors, which tokio asks for.
    /// `expected`: how many the test told the simulation to say.
    #[no_mangle]
    pub extern "C" fn rust_tokio_default(expected: usize) -> i32 {
        std::thread::spawn(move || {
            let Ok(rt) = tokio::runtime::Builder::new_multi_thread().enable_all().rng_seed(seed()).build() else { return 100 };
            // (tokio reads `TOKIO_WORKER_THREADS` from the environment
            // before it asks the machine.)
            if rt.metrics().num_workers() != expected {
                return 102;
            }
            rt.block_on(echo(3))
        })
        .join()
        .unwrap_or(101)
    }

    /// Two tasks talk over tokio's `UnixStream::pair`: a question and an
    /// answer forty times, then more than the pair holds, one way.
    async fn pair_talk() -> i32 {
        let Ok((mut a, mut b)) = tokio::net::UnixStream::pair() else { return 1 };
        let other = tokio::spawn(async move {
            let mut buf = [0u8; 32];
            for i in 0..40u8 {
                b.read_exact(&mut buf).await.ok()?;
                if buf != [i; 32] {
                    return None;
                }
                b.write_all(&[i.wrapping_mul(3); 8]).await.ok()?;
            }
            let mut all = Vec::new();
            b.read_to_end(&mut all).await.ok()?;
            Some(all.len())
        });
        for i in 0..40u8 {
            if a.write_all(&[i; 32]).await.is_err() {
                return 2;
            }
            let mut back = [0u8; 8];
            if a.read_exact(&mut back).await.is_err() || back != [i.wrapping_mul(3); 8] {
                return 3;
            }
            if i % 8 == 0 {
                tokio::time::sleep(Duration::from_millis(3)).await;
            }
        }
        if a.write_all(&vec![9u8; 250_000]).await.is_err() {
            return 4;
        }
        if a.shutdown().await.is_err() {
            return 5;
        }
        match other.await {
            Ok(Some(250_000)) => 0,
            _ => 6,
        }
    }

    /// `pair_talk` on tokio's single-threaded runtime (`workers` 0) or
    /// its work-stealing one.
    #[no_mangle]
    pub extern "C" fn rust_tokio_unix_pair(workers: usize) -> i32 {
        std::thread::spawn(move || {
            let mut builder = if workers == 0 { tokio::runtime::Builder::new_current_thread() } else { tokio::runtime::Builder::new_multi_thread() };
            if workers > 0 {
                builder.worker_threads(workers);
            }
            let Ok(rt) = builder.enable_all().rng_seed(seed()).build() else { return 100 };
            rt.block_on(pair_talk())
        })
        .join()
        .unwrap_or(101)
    }

    /// tokio's work-stealing runtime with `workers` worker threads.
    #[no_mangle]
    pub extern "C" fn rust_tokio_workers(workers: usize) -> i32 {
        std::thread::spawn(move || {
            let Ok(rt) = tokio::runtime::Builder::new_multi_thread().worker_threads(workers).enable_all().rng_seed(seed()).build() else { return 100 };
            rt.block_on(echo(3))
        })
        .join()
        .unwrap_or(101)
    }
}

/// `sendmsg` and `recvmsg`, as the `socket2` crate's vectored calls make
/// them: a datagram sent in two pieces and received in two with its
/// sender, one cut short and marked so, and 60,000 bytes echoed through
/// a TCP connection and through a pair of Unix-domain sockets.
#[cfg(feature = "messages")]
#[no_mangle]
pub extern "C" fn rust_messages() -> i32 {
    use socket2::{Domain, MaybeUninitSlice, Socket, Type};
    use std::io::IoSlice;
    use std::mem::MaybeUninit;
    use std::net::{SocketAddr, TcpListener, TcpStream};

    fn bytes(b: &[MaybeUninit<u8>]) -> Vec<u8> {
        // Every buffer here starts out written.
        b.iter().map(|x| unsafe { x.assume_init() }).collect()
    }
    fn send_all(s: &Socket, data: &[u8]) -> bool {
        let mut at = 0;
        while at < data.len() {
            let (x, y) = data[at..].split_at((data.len() - at) / 3);
            match s.send_vectored(&[IoSlice::new(x), IoSlice::new(y)]) {
                Ok(0) | Err(_) => return false,
                Ok(n) => at += n,
            }
        }
        true
    }
    fn recv_some(s: &Socket, out: &mut Vec<u8>) -> Option<usize> {
        let mut x = [MaybeUninit::new(0u8); 700];
        let mut y = [MaybeUninit::new(0u8); 1300];
        let n = {
            let mut into = [MaybeUninitSlice::new(&mut x), MaybeUninitSlice::new(&mut y)];
            s.recv_vectored(&mut into).ok()?.0
        };
        let k = n.min(x.len());
        out.extend(bytes(&x[..k]));
        out.extend(bytes(&y[..n - k]));
        Some(n)
    }
    /// `theirs` echoes what `mine` sends, in a thread; another reads it.
    fn echoed(mine: Socket, theirs: Socket) -> bool {
        let echo = std::thread::spawn(move || {
            let mut part = Vec::new();
            while let Some(n) = recv_some(&theirs, &mut part) {
                if n == 0 || !send_all(&theirs, &part) {
                    break;
                }
                part.clear();
            }
        });
        let Ok(reader) = mine.try_clone() else { return false };
        let read = std::thread::spawn(move || {
            let mut all = Vec::new();
            while let Some(n) = recv_some(&reader, &mut all) {
                if n == 0 {
                    break;
                }
            }
            all
        });
        let sent: Vec<u8> = (0..60_000u32).map(|i| (i % 241) as u8).collect();
        if !send_all(&mine, &sent) || mine.shutdown(std::net::Shutdown::Write).is_err() {
            return false;
        }
        echo.join().is_ok() && read.join().map(|all| all == sent).unwrap_or(false)
    }

    // Datagrams.
    let any: SocketAddr = ([127, 0, 0, 1], 0).into();
    let Ok(a) = Socket::new(Domain::IPV4, Type::DGRAM, None) else { return 1 };
    let Ok(b) = Socket::new(Domain::IPV4, Type::DGRAM, None) else { return 2 };
    if a.bind(&any.into()).is_err() || b.bind(&any.into()).is_err() {
        return 3;
    }
    let (Ok(a_at), Ok(b_at)) = (a.local_addr(), b.local_addr()) else { return 4 };
    let pieces = [IoSlice::new(b"head"), IoSlice::new(b"-and-body")];
    if !matches!(a.send_to_vectored(&pieces, &b_at), Ok(13)) {
        return 5;
    }
    let mut head = [MaybeUninit::new(0u8); 4];
    let mut body = [MaybeUninit::new(0u8); 32];
    {
        let mut into = [MaybeUninitSlice::new(&mut head), MaybeUninitSlice::new(&mut body)];
        match b.recv_from_vectored(&mut into) {
            Ok((13, flags, from)) if !flags.is_truncated() && from.as_socket() == a_at.as_socket() => {}
            _ => return 6,
        }
    }
    if bytes(&head) != b"head" || bytes(&body[..9]) != b"-and-body" {
        return 7;
    }
    if !matches!(a.send_to_vectored(&pieces, &b_at), Ok(13)) {
        return 8;
    }
    let mut tail = [MaybeUninit::new(0u8); 3];
    {
        let mut into = [MaybeUninitSlice::new(&mut head), MaybeUninitSlice::new(&mut tail)];
        match b.recv_vectored(&mut into) {
            Ok((7, flags)) if flags.is_truncated() => {}
            _ => return 9,
        }
    }
    if bytes(&tail) != b"-an" {
        return 10;
    }

    // A TCP connection.
    let Ok(listener) = TcpListener::bind("127.0.0.1:0") else { return 11 };
    let Ok(at) = listener.local_addr() else { return 12 };
    let accept = std::thread::spawn(move || listener.accept().map(|(s, _)| s).ok());
    let Ok(client) = TcpStream::connect(at) else { return 13 };
    let Ok(Some(server)) = accept.join() else { return 14 };
    if !echoed(Socket::from(client), Socket::from(server)) {
        return 15;
    }

    // A pair of Unix-domain sockets.
    let Ok((mine, theirs)) = Socket::pair(Domain::UNIX, Type::STREAM, None) else { return 16 };
    if !echoed(mine, theirs) {
        return 17;
    }
    0
}

/// A host name looked up through the C library (`getaddrinfo`), as
/// `connect("localhost:80")` does: how many addresses, or a negative
/// number when the lookup fails or gives one that is not the loopback.
#[no_mangle]
pub extern "C" fn rust_resolve() -> i32 {
    use std::net::ToSocketAddrs;
    let Ok(addrs) = "localhost:7200".to_socket_addrs() else { return -1 };
    let mut count = 0;
    for addr in addrs {
        if !addr.ip().is_loopback() || addr.port() != 7200 {
            return -2;
        }
        count += 1;
    }
    count
}

/// An HTTP/1.1 server and its clients on hyper, over tokio's sockets: what
/// a web service in Rust is made of.
#[cfg(feature = "http")]
mod with_http {
    use http_body_util::{BodyExt, Full};
    use hyper::body::{Bytes, Incoming};
    use hyper::{Request, Response};
    use hyper_util::rt::TokioIo;
    use std::convert::Infallible;

    /// Answers with the request's path and body. `/slow` takes a minute.
    async fn answer(req: Request<Incoming>) -> Result<Response<Full<Bytes>>, Infallible> {
        if req.uri().path() == "/slow" {
            tokio::time::sleep(std::time::Duration::from_secs(60)).await;
        }
        let mut text = req.uri().path().as_bytes().to_vec();
        let body = req.into_body().collect().await.map(|b| b.to_bytes()).unwrap_or_default();
        text.push(b':');
        text.extend_from_slice(&body);
        Ok(Response::new(Full::new(Bytes::from(text))))
    }

    async fn serve(listener: tokio::net::TcpListener, connections: usize) {
        let mut tasks = Vec::new();
        for _ in 0..connections {
            let Ok((stream, _)) = listener.accept().await else { return };
            tasks.push(tokio::spawn(async move {
                let service = hyper::service::service_fn(answer);
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(stream), service).await;
            }));
        }
        for task in tasks {
            let _ = task.await;
        }
    }

    /// One connection kept alive for `requests` requests.
    async fn client(id: u8, requests: u8) -> i32 {
        let Ok(stream) = tokio::net::TcpStream::connect("127.0.0.1:7200").await else { return 10 };
        let Ok((mut sender, connection)) = hyper::client::conn::http1::handshake(TokioIo::new(stream)).await else { return 11 };
        let driver = tokio::spawn(connection);
        for n in 0..requests {
            let path = format!("/echo/{id}/{n}");
            // The last request of each client carries 200 KiB: more than
            // a socket takes at once, in either direction.
            let mut body = format!("client {id} request {n}");
            if n + 1 == requests {
                body.push_str(&"x".repeat(200 * 1024));
            }
            let Ok(req) = Request::post(path.as_str()).header("host", "sim").body(Full::new(Bytes::from(body.clone()))) else { return 12 };
            let Ok(resp) = sender.send_request(req).await else { return 13 };
            if resp.status() != hyper::StatusCode::OK {
                return 14;
            }
            let Ok(got) = resp.into_body().collect().await else { return 15 };
            if got.to_bytes().as_ref() != format!("{path}:{body}").as_bytes() {
                return 16;
            }
        }
        // A request the server is slow to answer, given up on after five
        // seconds. Hours on a real clock would be a hang; here it is
        // virtual time.
        let Ok(req) = Request::get("/slow").header("host", "sim").body(Full::new(Bytes::new())) else { return 17 };
        let started = tokio::time::Instant::now();
        if tokio::time::timeout(std::time::Duration::from_secs(5), sender.send_request(req)).await.is_ok() {
            return 18;
        }
        let waited = started.elapsed();
        if waited < std::time::Duration::from_secs(5) || waited > std::time::Duration::from_secs(6) {
            return 19;
        }
        drop(sender);
        driver.abort();
        let _ = driver.await;
        0
    }

    async fn exchange() -> i32 {
        let Ok(listener) = tokio::net::TcpListener::bind("127.0.0.1:7200").await else { return 1 };
        let server = tokio::spawn(serve(listener, 3));
        let mut clients = Vec::new();
        for id in 0..3u8 {
            clients.push(tokio::spawn(client(id, 4)));
        }
        for c in clients {
            match c.await {
                Ok(0) => {}
                Ok(code) => return code,
                Err(_) => return 2,
            }
        }
        if server.await.is_err() {
            return 3;
        }
        0
    }

    /// Three clients, four requests each, against one server: on tokio's
    /// single-threaded runtime (`workers` 0) or its work-stealing one.
    #[no_mangle]
    pub extern "C" fn rust_http(workers: usize) -> i32 {
        std::thread::spawn(move || {
            let mut builder = if workers == 0 {
                tokio::runtime::Builder::new_current_thread()
            } else {
                let mut b = tokio::runtime::Builder::new_multi_thread();
                b.worker_threads(workers);
                b
            };
            let Ok(rt) = builder.enable_all().rng_seed(crate::with_tokio::seed()).build() else { return 100 };
            rt.block_on(exchange())
        })
        .join()
        .unwrap_or(101)
    }
}
