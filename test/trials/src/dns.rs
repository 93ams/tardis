//! `hickory-resolver`: lookups over a network that loses, repeats and
//! delays, from a server that is at times slow, fails, or cuts its answer
//! short so that it is asked again over TCP.
//!
//! A name `n<k>.test` has the address `10.<k>.<s>`, where `s` (two bytes)
//! is the time of the answer in tenths of a second, and a TTL of
//! two seconds: an answer to another question shows, and so does one kept
//! for too long.

use crate::Rng;
use hickory_resolver::config::{ConnectionConfig, NameServerConfig, ResolverConfig, ResolverOpts};
use hickory_resolver::net::runtime::TokioRuntimeProvider;
use hickory_resolver::Resolver;
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, TcpListener, TcpStream, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

const PORT: u16 = 5300;
const TTL: u64 = 2;

fn tenths(start: Instant) -> u64 {
    start.elapsed().as_millis() as u64 / 100
}

/// The answer to `q`, or nothing for what is no question.
fn answer(q: &[u8], start: Instant, rng: &mut Rng, udp: bool) -> Option<Vec<u8>> {
    let label = *q.get(12)? as usize;
    let name = q.get(13..13 + label)?;
    let k: u8 = std::str::from_utf8(&name[1..]).ok()?.parse().ok()?;
    let mut end = 12;
    while *q.get(end)? != 0 {
        end += *q.get(end)? as usize + 1;
    }
    end += 5;
    let a = q.get(end - 4..end - 2)? == [0, 1];
    let mut r = q[..end].to_vec();
    let what = rng.below(12);
    let cut = udp && what == 0;
    let fails = what == 1;
    let found = a && !cut && !fails;
    r[2] = 0x84 | (q[2] & 1) | if cut { 2 } else { 0 };
    r[3] = 0x80 | if fails { 2 } else { 0 };
    r[4..12].copy_from_slice(&[0, 1, 0, found as u8, 0, 0, 0, 0]);
    if found {
        let s = tenths(start) as u16;
        r.extend([0xc0, 12, 0, 1, 0, 1, 0, 0, 0, TTL as u8, 0, 4, 10, k, (s >> 8) as u8, s as u8]);
    }
    Some(r)
}

fn serve_udp(socket: UdpSocket, start: Instant, mut rng: Rng, done: Arc<AtomicBool>) {
    let mut buf = [0; 1500];
    while !done.load(Ordering::Acquire) {
        let Ok((n, from)) = socket.recv_from(&mut buf) else { continue };
        if rng.one_in(6) {
            std::thread::sleep(Duration::from_millis(rng.below(900)));
        }
        if let Some(r) = answer(&buf[..n], start, &mut rng, true) {
            let _ = socket.send_to(&r, from);
        }
    }
}

fn serve_tcp(mut stream: TcpStream, start: Instant, mut rng: Rng) -> Option<()> {
    loop {
        let mut len = [0; 2];
        stream.read_exact(&mut len).ok()?;
        let mut q = vec![0; u16::from_be_bytes(len) as usize];
        stream.read_exact(&mut q).ok()?;
        let r = answer(&q, start, &mut rng, false)?;
        stream.write_all(&(r.len() as u16).to_be_bytes()).ok()?;
        stream.write_all(&r).ok()?;
    }
}

/// `steps` rounds of three lookups at once. 1: an address of another name,
/// or none; 2: an answer older than its TTL; 3: a lookup that took longer
/// than all its attempts may; 4: no server; 5: no resolver.
#[no_mangle]
pub extern "C" fn trial_dns(seed: u64, steps: u32) -> i32 {
    crate::fresh(move || dns(seed, steps))
}

fn dns(seed: u64, steps: u32) -> i32 {
    let start = Instant::now();
    let Ok(udp) = UdpSocket::bind(("127.0.0.1", PORT)) else { return 4 };
    let Ok(tcp) = TcpListener::bind(("127.0.0.1", PORT)) else { return 4 };
    let _ = udp.set_read_timeout(Some(Duration::from_millis(300)));
    let done = Arc::new(AtomicBool::new(false));
    let mut rng = Rng::new(seed);
    let servers = [
        {
            let (rng, done) = (Rng::new(rng.next()), done.clone());
            std::thread::spawn(move || serve_udp(udp, start, rng, done))
        },
        {
            let (mut rng, done) = (Rng::new(rng.next()), done.clone());
            std::thread::spawn(move || {
                let mut all = Vec::new();
                for stream in tcp.incoming() {
                    if done.load(Ordering::Acquire) {
                        break;
                    }
                    let Ok(stream) = stream else { continue };
                    let rng = Rng::new(rng.next());
                    all.push(std::thread::spawn(move || {
                        serve_tcp(stream, start, rng);
                    }));
                }
                for t in all {
                    let _ = t.join();
                }
            })
        },
    ];
    let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
    let result = runtime.block_on(client(&mut rng, start, steps));
    drop(runtime);
    done.store(true, Ordering::Release);
    drop(TcpStream::connect(("127.0.0.1", PORT)));
    for s in servers {
        let _ = s.join();
    }
    result
}

async fn client(rng: &mut Rng, start: Instant, steps: u32) -> i32 {
    let mut server = NameServerConfig::udp_and_tcp(IpAddr::V4(Ipv4Addr::LOCALHOST));
    for c in &mut server.connections {
        let c: &mut ConnectionConfig = c;
        c.port = PORT;
    }
    let mut opts = ResolverOpts::default();
    opts.timeout = Duration::from_millis(500);
    opts.attempts = 2;
    // Names are asked for in full, and only of the server.
    opts.ndots = 1;
    opts.use_hosts_file = hickory_resolver::config::ResolveHosts::Never;
    let config = ResolverConfig::from_name_servers(vec![server]);
    let Ok(resolver) = Resolver::builder_with_config(config, TokioRuntimeProvider::default()).with_options(opts).build() else { return 5 };
    for _ in 0..steps {
        let (a, b, c) = (rng.below(4) as u8, rng.below(4) as u8, rng.below(4) as u8);
        let one = |k: u8| {
            let resolver = &resolver;
            async move {
                let asked = Instant::now();
                let before = tenths(start);
                let got = resolver.ipv4_lookup(format!("n{k}.test.")).await;
                // An attempt is a query over UDP and one over TCP.
                if asked.elapsed() > Duration::from_millis(500 * 2 * 3 + 200) {
                    return 3;
                }
                let Ok(got) = got else { return 0 };
                let mut any = false;
                for r in got.answers() {
                    let hickory_resolver::proto::rr::RData::A(a) = &r.data else { return 1 };
                    let [ten, of, hi, lo] = a.0.octets();
                    if ten != 10 || of != k {
                        return 1;
                    }
                    any = true;
                    let made = (hi as u64) << 8 | lo as u64;
                    if made + TTL * 10 + 1 < before {
                        return 2;
                    }
                }
                if any { 0 } else { 1 }
            }
        };
        let (a, b, c) = tokio::join!(one(a), one(b), one(c));
        if a + b + c != 0 {
            return a.max(b).max(c);
        }
        tokio::time::sleep(Duration::from_millis(rng.below(900))).await;
    }
    0
}
