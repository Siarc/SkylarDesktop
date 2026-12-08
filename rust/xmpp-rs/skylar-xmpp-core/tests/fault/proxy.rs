//! A small TCP fault proxy for the fault tests: the client connects to the
//! proxy, the proxy to the server. The test drives it to break the link in
//! the ways real networks do:
//!
//! - [`FaultProxy::cut`]: every open connection is reset at once (both
//!   sides see the link drop), like a NAT reboot or a Wi-Fi switch the OS
//!   reports.
//! - [`FaultProxy::stall`]: nothing moves in either direction, on open and
//!   new connections, but no byte is lost: a blackhole (packets dropped,
//!   TCP retransmitting). [`FaultProxy::unstall`] lets the held bytes flow
//!   again.
//! - [`FaultProxy::drop_silently`]: open connections die without telling
//!   the client (the server side is closed, the client side kept open and
//!   mute), like a route that vanished after a network change. New
//!   connections work.
//! - [`FaultProxy::refuse`]: new connections are closed at once (server
//!   unreachable).
//! - [`FaultProxy::set_latency`]: every chunk is delayed in both directions.
//!
//! Everything runs inside the test process; no extra container.

// `set_linger(0)` resets the connection on drop; with a zero timeout it
// never blocks, which is what the deprecation warns about.
#![allow(deprecated)]

use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

/// What an open connection should do.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Ctl {
    Run,
    /// Reset both sides.
    Cut,
    /// Close the server side, keep the client side open and silent.
    Silent,
}

struct Shared {
    upstream: SocketAddr,
    /// Watchers of the open connections.
    conns: Mutex<Vec<watch::Sender<Ctl>>>,
    /// Held while stalled; pumps wait for it to turn false.
    stalled: watch::Sender<bool>,
    refuse: AtomicBool,
    latency_ms: AtomicU64,
    accepted: AtomicU64,
    /// Server-to-client bytes, while recording (stanza fixtures).
    recording: Mutex<Option<Vec<u8>>>,
}

pub struct FaultProxy {
    pub addr: SocketAddr,
    shared: Arc<Shared>,
    task: tokio::task::JoinHandle<()>,
}

impl FaultProxy {
    /// Listens on a free loopback port and forwards to `upstream`.
    pub async fn start(upstream: SocketAddr) -> FaultProxy {
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind proxy");
        let addr = listener.local_addr().unwrap();
        let shared = Arc::new(Shared {
            upstream,
            conns: Mutex::new(Vec::new()),
            stalled: watch::channel(false).0,
            refuse: AtomicBool::new(false),
            latency_ms: AtomicU64::new(0),
            accepted: AtomicU64::new(0),
            recording: Mutex::new(None),
        });
        let s = shared.clone();
        let task = tokio::spawn(async move {
            loop {
                let Ok((client, _)) = listener.accept().await else { return };
                s.accepted.fetch_add(1, Ordering::Relaxed);
                if s.refuse.load(Ordering::Relaxed) {
                    let _ = client.set_linger(Some(Duration::ZERO));
                    drop(client);
                    continue;
                }
                let s = s.clone();
                tokio::spawn(async move { s.serve(client).await });
            }
        });
        FaultProxy { addr, shared, task }
    }

    fn signal(&self, ctl: Ctl) -> usize {
        let mut conns = self.shared.conns.lock().unwrap();
        let n = conns.len();
        for c in conns.drain(..) {
            let _ = c.send(ctl);
        }
        n
    }

    /// Resets every open connection. Returns how many there were.
    pub fn cut(&self) -> usize {
        self.signal(Ctl::Cut)
    }

    /// Kills open connections without the client noticing.
    pub fn drop_silently(&self) -> usize {
        self.signal(Ctl::Silent)
    }

    pub fn stall(&self) {
        self.shared.stalled.send_replace(true);
    }

    pub fn unstall(&self) {
        self.shared.stalled.send_replace(false);
    }

    #[allow(dead_code)] // not used by the current scenarios
    pub fn refuse(&self, on: bool) {
        self.shared.refuse.store(on, Ordering::Relaxed);
    }

    pub fn set_latency(&self, latency: Duration) {
        self.shared.latency_ms.store(latency.as_millis() as u64, Ordering::Relaxed);
    }

    /// Starts keeping everything the server sends to the client.
    #[allow(dead_code)] // only the fixture capture uses it
    pub fn start_recording(&self) {
        *self.shared.recording.lock().unwrap() = Some(Vec::new());
    }

    /// What the server sent since `start_recording`.
    #[allow(dead_code)]
    pub fn take_recording(&self) -> Vec<u8> {
        self.shared.recording.lock().unwrap().take().unwrap_or_default()
    }

    /// Connections accepted so far (each reconnect attempt is one).
    pub fn accepted(&self) -> u64 {
        self.shared.accepted.load(Ordering::Relaxed)
    }
}

impl Drop for FaultProxy {
    fn drop(&mut self) {
        self.task.abort();
        self.cut();
    }
}

impl Shared {
    async fn serve(self: Arc<Self>, mut client: TcpStream) {
        let (ctl_tx, mut ctl) = watch::channel(Ctl::Run);
        self.conns.lock().unwrap().push(ctl_tx);
        // A stalled link also stalls new connections before they reach the
        // server.
        let mut stalled = self.stalled.subscribe();
        tokio::select! {
            _ = stalled.wait_for(|s| !*s) => {}
            _ = ctl.changed() => {}
        }
        if *ctl.borrow() != Ctl::Run {
            let _ = client.set_linger(Some(Duration::ZERO));
            return;
        }
        let Ok(mut server) = TcpStream::connect(self.upstream).await else {
            let _ = client.set_linger(Some(Duration::ZERO));
            return;
        };
        let _ = client.set_nodelay(true);
        let _ = server.set_nodelay(true);
        let mut cbuf = vec![0u8; 16 * 1024];
        let mut sbuf = vec![0u8; 16 * 1024];
        loop {
            // Read one chunk from either side.
            let (n, upstream) = tokio::select! {
                r = client.read(&mut cbuf) => match r {
                    Ok(0) | Err(_) => return, // client closed: drop both
                    Ok(n) => (n, true),
                },
                r = server.read(&mut sbuf) => match r {
                    Ok(0) | Err(_) => return,
                    Ok(n) => (n, false),
                },
                _ = ctl.changed() => break,
            };
            // Hold it while stalled (no byte is lost), then delay it.
            tokio::select! {
                _ = stalled.wait_for(|s| !*s) => {}
                _ = ctl.changed() => break,
            }
            let latency = self.latency_ms.load(Ordering::Relaxed);
            if latency > 0 {
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_millis(latency)) => {}
                    _ = ctl.changed() => break,
                }
            }
            let written = if upstream {
                server.write_all(&cbuf[..n]).await
            } else {
                if let Some(rec) = self.recording.lock().unwrap().as_mut() {
                    rec.extend_from_slice(&sbuf[..n]);
                }
                client.write_all(&sbuf[..n]).await
            };
            if written.is_err() {
                return;
            }
        }
        let how = *ctl.borrow();
        match how {
            Ctl::Cut | Ctl::Run => {
                // RST rather than FIN: both peers learn at once.
                let _ = client.set_linger(Some(Duration::ZERO));
                let _ = server.set_linger(Some(Duration::ZERO));
            }
            Ctl::Silent => {
                // The server side goes away; the client keeps its socket and
                // hears nothing, ever, until it gives up and closes it.
                drop(server);
                while let Ok(n) = client.read(&mut cbuf).await {
                    if n == 0 {
                        break;
                    }
                }
            }
        }
    }
}
