//! Network-fault tests: numbered messages from A to B while the link breaks,
//! with zero lost messages as the pass mark.
//!
//! They need the throwaway ejabberd from `tests/fault/` (never the shared
//! dev server: one scenario restarts the server) and run only when asked:
//!
//! ```bash
//! tests/fault/start.sh
//! SKYLAR_FAULT_TESTS=1 cargo test -p skylar-xmpp-core --test fault_tests \
//!     -- --ignored --test-threads=1 --nocapture
//! tests/fault/stop.sh
//! ```
//!
//! See `tests/fault/README.md`. Both clients connect through their own
//! fault proxy (`tests/fault/proxy.rs`), so a fault can hit one side or both.
//! The test plays the app: it deduplicates by origin id, catches up from
//! the archive (MAM) after every fresh session, and checks that every
//! message arrives exactly once and every delivery receipt comes back.

#[path = "fault/proxy.rs"]
mod proxy;

use std::collections::{HashMap, HashSet};
use std::net::SocketAddr;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use proxy::FaultProxy;
use skylar_xmpp_core::{XmppConfig, XmppEvent, XmppEventKind, XmppSession};
use tokio::sync::mpsc;

// ---------------------------------------------------------------------------
// Rig

struct Rig {
    host: String,
    port: u16,
    container: String,
    a: (String, String),
    b: (String, String),
}

/// Reads `tests/fault/.state/accounts` written by `start.sh`. `None` (test
/// skipped) unless `SKYLAR_FAULT_TESTS` is set.
fn rig() -> Option<Rig> {
    if std::env::var("SKYLAR_FAULT_TESTS").is_err() {
        println!("skipped: set SKYLAR_FAULT_TESTS=1 and start tests/fault/start.sh");
        return None;
    }
    init_log();
    let path = std::env::var("SKYLAR_FAULT_STATE").map(PathBuf::from).unwrap_or_else(|_| {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fault/.state/accounts")
    });
    let text = std::fs::read_to_string(&path)
        .unwrap_or_else(|e| panic!("{}: {e} (run tests/fault/start.sh first)", path.display()));
    let vars: HashMap<&str, &str> = text.lines().filter_map(|l| l.split_once('=')).collect();
    let get = |k: &str| vars.get(k).unwrap_or_else(|| panic!("{k} missing in {}", path.display())).to_string();
    let container = get("CONTAINER");
    // The fault tests restart this container: never let them touch another.
    assert!(
        container.starts_with("skylar-xmpp-fault"),
        "refusing to use container {container}: not the throwaway fault server"
    );
    Some(Rig {
        host: get("HOST"),
        port: get("PORT").parse().unwrap(),
        container,
        a: (get("FAULT_A_JID"), get("FAULT_A_PASSWORD")),
        b: (get("FAULT_B_JID"), get("FAULT_B_PASSWORD")),
    })
}

/// `SKYLAR_FAULT_LOG=debug` (or `info`, `trace`) prints the core's and
/// tokio-xmpp's logs to stderr.
struct StderrLog;

impl log::Log for StderrLog {
    fn enabled(&self, m: &log::Metadata) -> bool {
        m.target().starts_with("skylar_xmpp_core") || m.target().starts_with("tokio_xmpp")
    }
    fn log(&self, r: &log::Record) {
        if self.enabled(r.metadata()) {
            eprintln!("{:?} {} {}: {}", std::time::SystemTime::now(), r.level(), r.target(), r.args());
        }
    }
    fn flush(&self) {}
}

fn init_log() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        if let Ok(level) = std::env::var("SKYLAR_FAULT_LOG") {
            let _ = log::set_logger(&StderrLog);
            log::set_max_level(level.parse().unwrap_or(log::LevelFilter::Info));
        }
    });
}

/// One fault test at a time, whatever `--test-threads` says.
static SERIAL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

impl Rig {
    fn upstream(&self) -> SocketAddr {
        format!("{}:{}", self.host, self.port).parse().unwrap()
    }

    fn config(&self, (jid, password): &(String, String), proxy: &FaultProxy, resource: &str) -> XmppConfig {
        XmppConfig {
            jid: jid.clone(),
            password: password.clone(),
            resource: Some(resource.into()),
            host: proxy.addr.ip().to_string(),
            port: proxy.addr.port(),
            allow_plaintext: true,
            connect_timeout_secs: 30,
            ..XmppConfig::default()
        }
    }
}

// ---------------------------------------------------------------------------
// A peer, played the way the app should play it

#[derive(Default)]
struct State {
    /// Every Message event from the other side, in arrival order:
    /// (dedup key, body, via the archive).
    arrivals: Vec<(String, String, bool)>,
    /// First copies only, in arrival order.
    unique: Vec<String>,
    seen: HashSet<String>,
    /// Highest archive id seen (the catch-up point).
    last_stanza_id: Option<String>,
    acked: HashSet<String>,
    delivered: HashSet<String>,
    send_failed: Vec<String>,
    online: Vec<bool>,
    connecting: usize,
    /// Why reconnect attempts failed (Connecting texts).
    retry_reasons: Vec<String>,
    unstable: Vec<String>,
    replaced: Vec<String>,
    closed: bool,
    catch_ups: usize,
}

impl State {
    fn record(&mut self, e: &XmppEvent, via_archive: bool) {
        if let Some(id) = &e.stanza_id {
            self.last_stanza_id = Some(id.clone());
        }
        let key = e.origin_id.clone().or_else(|| e.id.clone()).unwrap_or_default();
        let body = e.text.clone().unwrap_or_default();
        self.arrivals.push((key.clone(), body, via_archive));
        if self.seen.insert(key.clone()) {
            self.unique.push(key);
        }
    }
}

struct Peer {
    name: &'static str,
    session: Arc<XmppSession>,
    state: Arc<Mutex<State>>,
}

impl Peer {
    fn start(name: &'static str, config: XmppConfig, other_bare: String) -> Peer {
        let session = Arc::new(XmppSession::new(config));
        let state = Arc::new(Mutex::new(State::default()));
        let (tx, mut rx) = mpsc::unbounded_channel::<XmppEvent>();
        session
            .start(move |e| {
                let _ = tx.send(e);
            })
            .unwrap();
        let (s, st) = (session.clone(), state.clone());
        tokio::spawn(async move {
            while let Some(e) = rx.recv().await {
                let from_other = e.jid.as_deref().is_some_and(|j| j.starts_with(&other_bare));
                let mut catch_up = false;
                {
                    let mut st = st.lock().unwrap();
                    match e.kind {
                        XmppEventKind::Message if from_other => st.record(&e, false),
                        XmppEventKind::Acked => {
                            st.acked.insert(e.id.clone().unwrap_or_default());
                        }
                        XmppEventKind::Delivered => {
                            st.delivered.insert(e.id.clone().unwrap_or_default());
                        }
                        XmppEventKind::SendFailed => st.send_failed.push(e.id.clone().unwrap_or_default()),
                        XmppEventKind::Online => {
                            // After a fresh session (not the first), the app
                            // catches up from the archive.
                            catch_up = !e.resumed && !st.online.is_empty();
                            st.online.push(e.resumed);
                        }
                        XmppEventKind::Connecting => {
                            st.connecting += 1;
                            if let Some(t) = &e.text {
                                st.retry_reasons.push(t.clone());
                            }
                        }
                        XmppEventKind::Unstable => st.unstable.push(e.text.clone().unwrap_or_default()),
                        XmppEventKind::Replaced => st.replaced.push(e.text.clone().unwrap_or_default()),
                        XmppEventKind::Closed => st.closed = true,
                        _ => {}
                    }
                }
                if catch_up {
                    let (s, st) = (s.clone(), st.clone());
                    let other = other_bare.clone();
                    tokio::spawn(async move { catch_up_from_archive(&s, &st, &other).await });
                }
            }
        });
        Peer { name, session, state }
    }

    fn st(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }

    async fn wait(&self, what: &str, within: Duration, done: impl Fn(&State) -> bool) {
        let started = Instant::now();
        while !done(&self.st()) {
            assert!(started.elapsed() < within, "{}: timed out waiting for {what}", self.name);
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    }

    /// Like `wait`, but returns false on timeout.
    async fn wait_until(&self, within: Duration, done: impl Fn(&State) -> bool) -> bool {
        let started = Instant::now();
        while !done(&self.st()) {
            if started.elapsed() >= within {
                return false;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        true
    }

    async fn online(&self, times: usize) {
        self.wait("Online", Duration::from_secs(60), |s| s.online.len() >= times).await;
    }
}

async fn catch_up_from_archive(session: &XmppSession, state: &Mutex<State>, other: &str) {
    let mut after = state.lock().unwrap().last_stanza_id.clone();
    for _ in 0..50 {
        let page = match session.catch_up(after.as_deref(), 100).await {
            Ok(page) => page,
            Err(e) => {
                println!("catch-up failed: {e}");
                return;
            }
        };
        let mut st = state.lock().unwrap();
        st.catch_ups += 1;
        for e in &page.messages {
            if e.kind == XmppEventKind::Message && !e.outgoing && e.jid.as_deref().is_some_and(|j| j.starts_with(other)) {
                st.record(e, true);
            }
        }
        after = page.last.clone().or(after);
        if page.complete || page.messages.is_empty() {
            return;
        }
    }
}

// ---------------------------------------------------------------------------
// Scenario runner

struct Outcome {
    sent: usize,
    received_unique: usize,
    duplicates_live: usize,
    duplicates_archive: usize,
    in_order: bool,
    acked: usize,
    delivered: usize,
    send_failed: usize,
    elapsed: Duration,
}

impl std::fmt::Display for Outcome {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "sent {}, received {} unique, duplicates dropped {} live + {} archive, in order {}, acked {}, delivered {}, send failed {}, {:.1} s",
            self.sent,
            self.received_unique,
            self.duplicates_live,
            self.duplicates_archive,
            self.in_order,
            self.acked,
            self.delivered,
            self.send_failed,
            self.elapsed.as_secs_f32()
        )
    }
}

struct Run {
    rig: Rig,
    proxy_a: FaultProxy,
    proxy_b: FaultProxy,
    a: Peer,
    b: Peer,
    b_bare: String,
    tag: String,
}

impl Run {
    async fn new(rig: Rig, tag: &str) -> Run {
        let proxy_a = FaultProxy::start(rig.upstream()).await;
        let proxy_b = FaultProxy::start(rig.upstream()).await;
        let a_bare = rig.a.0.clone();
        let b_bare = rig.b.0.clone();
        let a = Peer::start("A", rig.config(&rig.a, &proxy_a, &format!("fault-{tag}")), b_bare.clone());
        let b = Peer::start("B", rig.config(&rig.b, &proxy_b, &format!("fault-{tag}")), a_bare);
        a.online(1).await;
        b.online(1).await;
        // Let the first session settle (roster, carbons, offline messages
        // from earlier runs).
        tokio::time::sleep(Duration::from_millis(500)).await;
        b.st().arrivals.clear();
        b.st().unique.clear();
        b.st().seen.clear();
        Run {
            rig,
            proxy_a,
            proxy_b,
            a,
            b,
            b_bare,
            tag: format!("{tag}-{}", std::process::id()),
        }
    }

    /// Sends messages `range` (numbered) A → B, one every [`GAP`].
    async fn send(&self, range: std::ops::Range<usize>, ids: &mut Vec<String>) {
        for i in range {
            let body = format!("{} #{i:04}", self.tag);
            ids.push(self.a.session.send_message(&self.b_bare, &body).unwrap());
            tokio::time::sleep(GAP).await;
        }
    }

    /// Waits until B has every message in `ids` and A every receipt, and
    /// counts what happened.
    async fn finish(&self, ids: &[String], started: Instant) -> Outcome {
        let want: HashSet<String> = ids.iter().cloned().collect();
        let index = |id: &String| ids.iter().position(|i| i == id).unwrap();
        let all_here = |s: &State| want.iter().all(|id| s.seen.contains(id));
        if !self.b.wait_until(Duration::from_secs(90), all_here).await {
            let b = self.b.st();
            let missing: Vec<usize> = ids.iter().filter(|id| !b.seen.contains(*id)).map(index).collect();
            drop(b);
            self.report("FAILED", &self.count(ids, started));
            panic!("B is missing messages {missing:?}");
        }
        let all_receipts = |s: &State| want.iter().all(|id| s.delivered.contains(id));
        if !self.a.wait_until(Duration::from_secs(90), all_receipts).await {
            let a = self.a.st();
            let missing: Vec<usize> = ids.iter().filter(|id| !a.delivered.contains(*id)).map(index).collect();
            drop(a);
            self.report("FAILED", &self.count(ids, started));
            panic!("A is missing receipts for {missing:?}");
        }
        self.a
            .wait("an empty outbox", Duration::from_secs(60), |_| self.a.session.outbox().is_empty())
            .await;
        // Late duplicates would show up here.
        tokio::time::sleep(Duration::from_secs(2)).await;
        let o = self.count(ids, started);
        let b = self.b.st();
        let unexpected: Vec<&(String, String, bool)> = b.arrivals.iter().filter(|(k, _, _)| !want.contains(k)).collect();
        assert!(unexpected.is_empty(), "B got messages nobody sent in this run: {unexpected:?}");
        drop(b);
        o
    }

    fn count(&self, ids: &[String], started: Instant) -> Outcome {
        let n = ids.len();
        let want: HashSet<String> = ids.iter().cloned().collect();
        let outcome = {
            let b = self.b.st();
            let a = self.a.st();
            let ours: Vec<&String> = b.unique.iter().filter(|k| want.contains(*k)).collect();
            let in_order = ours.iter().map(|k| ids.iter().position(|i| i == *k).unwrap()).collect::<Vec<_>>().windows(2).all(|w| w[0] < w[1]);
            let live = b.arrivals.iter().filter(|(_, _, archive)| !archive).count();
            let archive = b.arrivals.len() - live;
            let unique_live = {
                let mut seen = HashSet::new();
                b.arrivals.iter().filter(|(k, _, archive)| !archive && seen.insert(k.clone())).count()
            };
            Outcome {
                sent: n,
                received_unique: ours.len(),
                duplicates_live: live - unique_live,
                duplicates_archive: archive.saturating_sub(ours.len().saturating_sub(unique_live)),
                in_order,
                acked: ids.iter().filter(|i| a.acked.contains(*i)).count(),
                delivered: ids.iter().filter(|i| a.delivered.contains(*i)).count(),
                send_failed: a.send_failed.len(),
                elapsed: started.elapsed(),
            }
        };
        outcome
    }

    fn report(&self, scenario: &str, o: &Outcome) {
        let (a, b) = (self.a.st(), self.b.st());
        println!("[{scenario}] {o}");
        for (name, st) in [("A", &a), ("B", &b)] {
            if !st.retry_reasons.is_empty() {
                println!("[{scenario}] {name} retries: {:?}", st.retry_reasons);
            }
        }
        println!(
            "[{scenario}] A: online {:?}, connecting {}, unstable {:?}; B: online {:?}, connecting {}, catch-ups {}; proxy connections A {} B {}",
            a.online,
            a.connecting,
            a.unstable,
            b.online,
            b.connecting,
            b.catch_ups,
            self.proxy_a.accepted(),
            self.proxy_b.accepted()
        );
    }

    fn check(&self, o: &Outcome) {
        assert_eq!(o.received_unique, o.sent, "every message arrives");
        assert_eq!(o.delivered, o.sent, "every receipt comes back");
        assert_eq!(o.send_failed, 0, "nothing reported as failed");
    }

    async fn close(self) {
        self.a.session.close();
        self.b.session.close();
        self.a.wait("Closed", Duration::from_secs(10), |s| s.closed).await;
        self.b.wait("Closed", Duration::from_secs(10), |s| s.closed).await;
        drop(self.rig);
    }
}

const N: usize = 60;
const GAP: Duration = Duration::from_millis(50);


// ---------------------------------------------------------------------------
// Scenarios

/// (a) The TCP connection is cut mid-stream, twice, on a link with 100 ms
/// latency: the stream resumes (XEP-0198) and unacked messages are re-sent.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn a_cut_mid_stream_resumes_without_loss() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let run = Run::new(rig, "cut").await;
    run.proxy_a.set_latency(Duration::from_millis(100));
    let (started, mut ids) = (Instant::now(), Vec::new());
    run.send(0..N / 3, &mut ids).await;
    println!("cutting A's link ({} connection)", run.proxy_a.cut());
    run.send(N / 3..2 * N / 3, &mut ids).await;
    println!("cutting A's link ({} connection)", run.proxy_a.cut());
    run.send(2 * N / 3..N, &mut ids).await;
    let o = run.finish(&ids, started).await;
    run.report("a: cut", &o);
    run.check(&o);
    assert!(o.in_order, "a resumed stream keeps the order");
    assert!(run.a.st().online.iter().skip(1).all(|resumed| *resumed), "every reconnect resumed");
    run.close().await;
}

/// (b) The link blackholes (nothing moves, nothing is lost) for longer than
/// the ack timeout, then the old connection turns out dead: Unstable, then
/// a reconnect, and nothing is lost.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn b_blackhole_goes_unstable_then_reconnects_without_loss() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let run = Run::new(rig, "blackhole").await;
    let (started, mut ids) = (Instant::now(), Vec::new());
    run.send(0..N / 2, &mut ids).await;
    println!("blackholing A's link");
    run.proxy_a.stall();
    let stalled = Instant::now();
    // Keep sending into the void until A notices.
    let mut i = N / 2;
    while run.a.st().unstable.is_empty() {
        assert!(stalled.elapsed() < Duration::from_secs(30), "no Unstable within 30 s");
        run.send(i..i + 1, &mut ids).await;
        i += 1;
        tokio::time::sleep(Duration::from_millis(250)).await;
    }
    println!("A unstable after {:?} ({} messages sent into the blackhole)", stalled.elapsed(), i - N / 2);
    // A probes the link and cuts it itself; the blackhole stays for the
    // first reconnect attempt, then ends with the old route gone for good.
    let a_online = run.a.st().online.len();
    tokio::time::sleep(Duration::from_secs(8)).await;
    run.proxy_a.drop_silently();
    run.proxy_a.unstall();
    run.a.wait("a reconnect", Duration::from_secs(60), |s| s.online.len() > a_online).await;
    println!("A back online {:?} after the blackhole started", stalled.elapsed());
    run.send(i..N + (i - N / 2), &mut ids).await;
    let o = run.finish(&ids, started).await;
    run.report("b: blackhole", &o);
    run.check(&o);
    run.close().await;
}

/// (c) The server restarts mid-stream: both sides get fresh sessions, A's
/// outbox re-sends what was not acked, B catches up from the archive.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn c_server_restart_loses_nothing() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let run = Run::new(rig, "restart").await;
    let (started, mut ids) = (Instant::now(), Vec::new());
    run.send(0..N / 2, &mut ids).await;
    println!("restarting the server");
    // Sends continue while the server is down (from another task).
    let restart = {
        let container = run.rig.container.clone();
        tokio::task::spawn_blocking(move || {
            let status = std::process::Command::new("docker")
                .args(["restart", "-t", "2", &container])
                .stdout(std::process::Stdio::null())
                .status()
                .expect("docker runs");
            assert!(status.success(), "docker restart {container}");
        })
    };
    run.send(N / 2..N, &mut ids).await;
    restart.await.unwrap();
    let o = run.finish(&ids, started).await;
    run.report("c: server restart", &o);
    run.check(&o);
    let online = run.a.st().online.clone();
    assert!(online.len() >= 2 && !online[1], "A got a fresh session");
    run.close().await;
}

/// (d) The OS reports a network change: `reconnect_now` on a healthy link
/// leaves it alone; on a link whose route vanished it reconnects at once
/// (well before the read timeout would notice) and resumes.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn d_network_change_reconnects_now_without_loss() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let run = Run::new(rig, "netchange").await;
    let (started, mut ids) = (Instant::now(), Vec::new());
    run.send(0..N / 4, &mut ids).await;
    println!("network change on a healthy link");
    run.a.session.reconnect_now().unwrap();
    run.send(N / 4..N / 2, &mut ids).await;
    println!("route gone + network change");
    run.proxy_a.drop_silently();
    run.a.session.reconnect_now().unwrap();
    run.send(N / 2..N, &mut ids).await;
    let o = run.finish(&ids, started).await;
    run.report("d: network change", &o);
    run.check(&o);
    assert!(o.in_order, "a resumed stream keeps the order");
    let online = run.a.st().online.clone();
    assert_eq!(online.len(), 2, "one reconnect (the healthy link was left alone)");
    assert!(online[1], "resumed");
    run.close().await;
}

/// (e) Both sides lose their link at the same moment, twice.
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn e_both_sides_reconnect_at_once_without_loss() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let run = Run::new(rig, "both").await;
    let (started, mut ids) = (Instant::now(), Vec::new());
    run.send(0..N / 3, &mut ids).await;
    println!("cutting both links");
    run.proxy_a.cut();
    run.proxy_b.cut();
    run.send(N / 3..2 * N / 3, &mut ids).await;
    println!("both routes gone + network change on both");
    run.proxy_a.drop_silently();
    run.proxy_b.drop_silently();
    run.a.session.reconnect_now().unwrap();
    run.b.session.reconnect_now().unwrap();
    run.send(2 * N / 3..N, &mut ids).await;
    let o = run.finish(&ids, started).await;
    run.report("e: both sides", &o);
    run.check(&o);
    run.close().await;
}

/// Two sessions with the same account and resource: the second takes over,
/// the first gets `<conflict/>`, reports `Replaced` and stops instead of
/// taking the resource back (which would make them replace each other
/// forever).
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault) and SKYLAR_FAULT_TESTS=1"]
async fn conflict_stops_the_replaced_session() {
    let Some(rig) = rig() else { return };
    let _serial = SERIAL.lock().await;
    let proxy = FaultProxy::start(rig.upstream()).await;
    let b_bare = rig.b.0.clone();
    let resource = format!("same-device-{}", std::process::id());
    let first = Peer::start("first", rig.config(&rig.a, &proxy, &resource), b_bare.clone());
    first.online(1).await;
    let second = Peer::start("second", rig.config(&rig.a, &proxy, &resource), b_bare);
    second.online(1).await;
    first
        .wait("Replaced", Duration::from_secs(10), |s| !s.replaced.is_empty())
        .await;
    first.wait("Closed", Duration::from_secs(10), |s| s.closed).await;
    println!("first session: {:?}", first.st().replaced);
    // The second keeps the resource: no takeover back and forth.
    tokio::time::sleep(Duration::from_secs(5)).await;
    {
        let s = second.st();
        assert_eq!(s.online.len(), 1, "the second session was never replaced");
        assert!(s.replaced.is_empty());
        assert!(!s.closed);
    }
    assert_eq!(first.st().online.len(), 1, "the first session did not come back");
    second.session.ping().await.unwrap();
    second.session.close();
    second.wait("Closed", Duration::from_secs(10), |s| s.closed).await;
}

// ---------------------------------------------------------------------------
// Stanza fixtures

/// Records real stanzas from ejabberd into `tests/fixtures/stanzas/` for the
/// unit tests (`src/fixture_tests.rs`). Run only when the fixtures should be
/// refreshed or extended (see `tests/fixtures/stanzas/README.md`):
///
/// ```bash
/// SKYLAR_FAULT_TESTS=1 SKYLAR_CAPTURE_FIXTURES=1 cargo test -p skylar-xmpp-core \
///     --test fault_tests capture_stanza_fixtures -- --ignored --nocapture
/// ```
#[tokio::test(flavor = "multi_thread")]
#[ignore = "needs the fault ejabberd (tests/fault), SKYLAR_FAULT_TESTS=1 and SKYLAR_CAPTURE_FIXTURES=1"]
async fn capture_stanza_fixtures() {
    use tokio_xmpp::minidom::Element;
    let Some(rig) = rig() else { return };
    if std::env::var("SKYLAR_CAPTURE_FIXTURES").is_err() {
        println!("skipped: set SKYLAR_CAPTURE_FIXTURES=1 to rewrite the fixtures");
        return;
    }
    let _serial = SERIAL.lock().await;
    let proxy_a = FaultProxy::start(rig.upstream()).await;
    let proxy_other = FaultProxy::start(rig.upstream()).await;
    let (a_bare, b_bare) = (rig.a.0.clone(), rig.b.0.clone());
    // A is recorded; A2 (A's other device) and B act.
    let a = Peer::start("A", rig.config(&rig.a, &proxy_a, "phone"), b_bare.clone());
    let b = Peer::start("B", rig.config(&rig.b, &proxy_other, "desk"), a_bare.clone());
    a.online(1).await;
    b.online(1).await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    proxy_a.start_recording();
    // A2 comes online: our own device's presence.
    let a2 = Peer::start("A2", rig.config(&rig.a, &proxy_other, "laptop"), b_bare.clone());
    a2.online(1).await;
    let pause = || tokio::time::sleep(Duration::from_millis(700));
    pause().await;
    // A → B: B's client answers with a receipt; then B marks it displayed.
    let id = a.session.send_message(&b_bare, "fixture: hello B").unwrap();
    a.wait("receipt", Duration::from_secs(10), |s| s.delivered.contains(&id)).await;
    b.session.send_displayed(&a_bare, &id).unwrap();
    b.session.send_chat_state(&a_bare, "composing").unwrap();
    pause().await;
    // B → A (bare): a live message with the server's stanza id.
    b.session.send_message(&a_bare, "fixture: hello A").unwrap();
    pause().await;
    // B → A2 only: A gets a received carbon. A2 → B: A gets a sent carbon.
    b.session.send_message(&format!("{a_bare}/laptop"), "fixture: to the laptop").unwrap();
    a2.session.send_message(&b_bare, "fixture: from the laptop").unwrap();
    pause().await;
    // Roster push.
    a.session.set_roster_item(&b_bare, Some("Fixture B"), &["Fixtures".into()]).await.unwrap();
    // Archive results.
    let page = a.session.catch_up(None, 3).await.unwrap();
    assert!(!page.messages.is_empty());
    // A bounce and an IQ error.
    a.session.send_message("nobody@localhost", "fixture: to nobody").unwrap();
    let _ = a.session.last_activity("nobody@localhost/none").await;
    pause().await;
    let recorded = String::from_utf8(proxy_a.take_recording()).unwrap();
    a.session.close();
    a2.session.close();
    b.session.close();

    // The recording is the middle of a stream: wrap it to parse it.
    let wrapped = format!(
        "<stream xmlns='jabber:client' xmlns:stream='http://etherx.jabber.org/streams'>{recorded}</stream>"
    );
    let root: Element = wrapped.parse().expect("recorded stream parses");
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/stanzas");
    std::fs::create_dir_all(&dir).unwrap();
    let has = |el: &Element, name: &str, ns: &str| el.children().any(|c| c.is(name, ns));
    let mut written = HashSet::new();
    for el in root.children() {
        let name = if el.is("presence", "jabber:client") && el.attr("from").is_some_and(|f| f.ends_with("/laptop")) {
            "presence_own_device"
        } else if el.is("message", "jabber:client") {
            if el.attr("type") == Some("error") {
                "message_error_bounce"
            } else if has(el, "result", "urn:xmpp:mam:2") {
                "mam_result"
            } else if has(el, "received", "urn:xmpp:carbons:2") || has(el, "sent", "urn:xmpp:carbons:2") {
                // Copies of chat messages only (not of receipts).
                if !String::from(el).contains("<body") {
                    continue;
                }
                if has(el, "sent", "urn:xmpp:carbons:2") {
                    "carbon_sent"
                } else {
                    "carbon_received"
                }
            } else if has(el, "received", "urn:xmpp:receipts") {
                "message_receipt"
            } else if has(el, "displayed", "urn:xmpp:chat-markers:0") {
                "message_displayed"
            } else if has(el, "body", "jabber:client") {
                "message_chat"
            } else if has(el, "composing", "http://jabber.org/protocol/chatstates") {
                "message_chat_state"
            } else {
                continue;
            }
        } else if el.is("iq", "jabber:client") {
            if el.attr("type") == Some("set") && has(el, "query", "jabber:iq:roster") {
                "iq_roster_push"
            } else if el.attr("type") == Some("error") {
                "iq_error"
            } else if el.attr("type") == Some("result") && has(el, "fin", "urn:xmpp:mam:2") {
                "iq_mam_fin"
            } else {
                continue;
            }
        } else {
            continue;
        };
        if written.insert(name) {
            std::fs::write(dir.join(format!("{name}.xml")), format!("{}\n", String::from(el))).unwrap();
            println!("wrote {name}.xml");
        }
    }
    for want in [
        "presence_own_device",
        "message_chat",
        "message_receipt",
        "message_displayed",
        "message_chat_state",
        "carbon_received",
        "carbon_sent",
        "iq_roster_push",
        "mam_result",
        "iq_mam_fin",
        "message_error_bounce",
        "iq_error",
    ] {
        assert!(written.contains(want), "no {want} captured");
    }
}
