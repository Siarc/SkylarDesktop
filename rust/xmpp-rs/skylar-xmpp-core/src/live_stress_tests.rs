//! Stress tests against the dev server: bursts of messages in a group with
//! three members and between two accounts, with a reconnect in the middle.
//! Slow, so they run only when asked:
//!
//! ```bash
//! SKYLAR_XMPP_HOST=<dev host> SKYLAR_XMPP_PASSWORD=<dev password> SKYLAR_STRESS_TESTS=1 \
//!   cargo test -p skylar-xmpp-core live_stress -- --ignored --nocapture --test-threads=1
//! ```
//!
//! `SKYLAR_STRESS_N` changes the burst size (default: 200 per group member,
//! 500 for the direct burst). They use the dev accounts alice, bob and
//! tonmoy and clean up their room. Every message carries this run's tag, so
//! stale sessions of earlier runs can't confuse the counts.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use tokio::sync::mpsc;

use crate::live_tests::{config, connect, live_group, local, tag, Client};
use crate::{MamQuery, XmppConfig, XmppEvent, XmppEventKind};

fn enabled() -> bool {
    if std::env::var("SKYLAR_STRESS_TESTS").is_err() {
        println!("skipped: set SKYLAR_STRESS_TESTS=1");
        return false;
    }
    true
}

fn burst_size(default: usize) -> usize {
    std::env::var("SKYLAR_STRESS_N")
        .ok()
        .and_then(|n| n.parse().ok())
        .unwrap_or(default)
}

/// What one member saw of a group burst.
#[derive(Debug, Default)]
struct GroupTally {
    /// Others' messages: sender → sequence numbers in arrival order.
    received: HashMap<String, Vec<usize>>,
    /// Our own messages reflected by the room.
    echoes: usize,
    acked: HashSet<String>,
    duplicates: usize,
    /// When the last expected event arrived.
    done_after: Option<Duration>,
}

/// One group burst: what every member expects.
struct Burst {
    /// Every message's text starts with this (the run's tag).
    prefix: String,
    /// Messages per member.
    n: usize,
    /// Members besides the one collecting.
    others: usize,
    started: Instant,
    timeout: Duration,
    /// How long to keep listening for duplicates once complete.
    linger: Duration,
}

/// Collects one member's events until it has every other member's `n`
/// messages, its own `n` echoes and `n` acks, or the timeout; then drains
/// for `linger` to catch late duplicates.
async fn collect_group(
    events: &mut mpsc::UnboundedReceiver<XmppEvent>,
    burst: &Burst,
    own: &str,
    sent_ids: &HashSet<String>,
) -> GroupTally {
    let Burst {
        ref prefix,
        n,
        others,
        started,
        timeout,
        linger,
    } = *burst;
    let mut t = GroupTally::default();
    let mut seen = HashSet::new();
    let complete = |t: &GroupTally| {
        t.received.values().map(Vec::len).sum::<usize>() >= others * n && t.echoes >= n && t.acked.len() >= n
    };
    let deadline = started + timeout;
    let mut linger_until: Option<Instant> = None;
    loop {
        let until = linger_until.unwrap_or(deadline);
        let Ok(Some(e)) = tokio::time::timeout_at(until.into(), events.recv()).await else {
            break;
        };
        match e.kind {
            XmppEventKind::Acked => {
                if let Some(id) = e.id.filter(|id| sent_ids.contains(id)) {
                    t.acked.insert(id);
                }
            }
            XmppEventKind::Message if e.groupchat => {
                let Some(text) = e.text.as_deref().and_then(|x| x.strip_prefix(prefix.as_str())) else {
                    continue;
                };
                let mut parts = text.split('|');
                let (Some(sender), Some(seq)) = (parts.next(), parts.next().and_then(|s| s.parse::<usize>().ok()))
                else {
                    continue;
                };
                if !seen.insert((sender.to_owned(), seq)) {
                    t.duplicates += 1;
                    continue;
                }
                if sender == own {
                    assert!(e.outgoing, "our own message not marked outgoing: {e:?}");
                    t.echoes += 1;
                } else {
                    assert!(!e.outgoing);
                    // The sender is who the room says, by real JID.
                    assert_eq!(e.real_jid.as_deref().map(local), Some(sender), "{e:?}");
                    t.received.entry(sender.to_owned()).or_default().push(seq);
                }
            }
            _ => {}
        }
        if linger_until.is_none() && complete(&t) {
            t.done_after = Some(started.elapsed());
            linger_until = Some(Instant::now() + linger);
        }
    }
    t
}

/// Three members each send a burst of `n` messages into the group at the
/// same time: everyone gets every other member's messages exactly once and
/// in order, every message is acked, and the room's archive returns all of
/// them, page by page.
#[tokio::test]
#[ignore = "stress test: needs the dev XMPP server and SKYLAR_STRESS_TESTS=1"]
async fn live_stress_group_burst() {
    if !enabled() {
        return;
    }
    let n = burst_size(200);
    let t = tag();
    let owner_cfg = config("alice@localhost", Some(format!("stress-{t}")));
    let mut alice = connect(owner_cfg.clone()).await;
    let mut bob = connect(config("bob@localhost", Some(format!("stress-{t}")))).await;
    let mut tonmoy = connect(config("tonmoy@localhost", Some(format!("stress-{t}")))).await;
    let (room, mut guard) = live_group(&mut alice, &owner_cfg, &mut [&mut bob, &mut tonmoy], "stress").await;
    // Everyone sees everyone before the burst (real JIDs need presence).
    for c in [&mut bob, &mut tonmoy] {
        for nick in ["alice", "bob", "tonmoy"] {
            if nick == local(&c.jid) {
                continue;
            }
            if c.session.room_occupants(&room).iter().any(|o| o.nick == nick) {
                continue;
            }
            crate::live_tests::wait(&mut c.events, |e| {
                e.kind == XmppEventKind::Occupant && e.nick.as_deref() == Some(nick) && e.available
            })
            .await;
        }
    }

    // A marker: the archive is read from here.
    let marker_text = format!("marker {t}");
    alice.session.send_message(&room, &marker_text).unwrap();
    let marker = crate::live_tests::wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Message && e.text.as_deref() == Some(marker_text.as_str())
    })
    .await;
    let marker_id = marker.stanza_id.expect("the room's archive id");

    let prefix = format!("s{t}|");
    let started = Instant::now();
    let mut clients = [alice, bob, tonmoy];
    // Each member sends from its own thread, all at once.
    let ids: Vec<HashSet<String>> = std::thread::scope(|s| {
        let handles: Vec<_> = clients
            .iter()
            .map(|c| {
                let (room, prefix) = (room.clone(), prefix.clone());
                s.spawn(move || {
                    let me = local(&c.jid).to_owned();
                    (0..n)
                        .map(|i| c.session.send_message(&room, &format!("{prefix}{me}|{i:04}")).unwrap())
                        .collect::<HashSet<_>>()
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    let queued = started.elapsed();

    let burst = Burst {
        prefix: prefix.clone(),
        n,
        others: 2,
        started,
        timeout: Duration::from_secs(300),
        linger: Duration::from_secs(3),
    };
    let tallies = {
        let [a, b, c] = &mut clients;
        let own = |c: &Client| local(&c.jid).to_owned();
        let (oa, ob, oc) = (own(a), own(b), own(c));
        tokio::join!(
            collect_group(&mut a.events, &burst, &oa, &ids[0]),
            collect_group(&mut b.events, &burst, &ob, &ids[1]),
            collect_group(&mut c.events, &burst, &oc, &ids[2]),
        )
    };
    let tallies = [tallies.0, tallies.1, tallies.2];
    let total = n * 3;
    let slowest = tallies.iter().filter_map(|t| t.done_after).max();
    println!("group burst: 3 members x {n} messages = {total}, queued in {queued:?}");
    for (c, tally) in clients.iter().zip(&tallies) {
        println!(
            "  {}: received {:?}, echoes {}, acked {}, duplicates {}, complete after {:?}",
            local(&c.jid),
            tally.received.iter().map(|(k, v)| (k.clone(), v.len())).collect::<HashMap<_, _>>(),
            tally.echoes,
            tally.acked.len(),
            tally.duplicates,
            tally.done_after,
        );
    }
    if let Some(slowest) = slowest {
        println!(
            "  all delivered after {slowest:?}: {:.0} messages/s into the room, {:.0} deliveries/s",
            total as f64 / slowest.as_secs_f64(),
            (total * 3) as f64 / slowest.as_secs_f64(),
        );
    }
    for (c, tally) in clients.iter().zip(&tallies) {
        let me = local(&c.jid);
        assert_eq!(tally.duplicates, 0, "{me}: duplicates");
        assert_eq!(tally.echoes, n, "{me}: own echoes");
        assert_eq!(tally.acked.len(), n, "{me}: acks");
        for other in ["alice", "bob", "tonmoy"].into_iter().filter(|o| *o != me) {
            let got = tally.received.get(other).cloned().unwrap_or_default();
            assert_eq!(got, (0..n).collect::<Vec<_>>(), "{me} from {other}: all, in order");
        }
    }

    // The room's archive: everything after the marker, page by page.
    tokio::time::sleep(Duration::from_secs(1)).await;
    let mam_started = Instant::now();
    let mut after = Some(marker_id.clone());
    let mut pages = 0;
    let mut archived: Vec<XmppEvent> = Vec::new();
    loop {
        let page = clients[1]
            .session
            .room_mam_query(
                &room,
                MamQuery {
                    after: after.clone(),
                    max: 100,
                    ..MamQuery::default()
                },
            )
            .await
            .unwrap();
        pages += 1;
        let got = page.messages.len();
        archived.extend(page.messages);
        after = page.last.or(after);
        if page.complete || got == 0 {
            break;
        }
    }
    let mam_paged = mam_started.elapsed();
    let ours: Vec<_> = archived
        .iter()
        .filter_map(|e| e.text.as_deref()?.strip_prefix(prefix.as_str()).map(str::to_owned))
        .collect();
    let unique: HashSet<_> = ours.iter().collect();
    // The same through catch-up, as the app runs it: calls of up to 1,000
    // (the core pages inside), again from `last` until complete.
    let catch_started = Instant::now();
    let (mut caught_ours, mut calls, mut from) = (0, 0, marker_id.clone());
    loop {
        let caught = clients[2].session.room_catch_up(&room, Some(&from), 0).await.unwrap();
        calls += 1;
        caught_ours += caught
            .messages
            .iter()
            .filter(|e| e.text.as_deref().is_some_and(|x| x.starts_with(prefix.as_str())))
            .count();
        match caught.last {
            Some(last) if !caught.complete => from = last,
            _ => break,
        }
    }
    let caught_in = catch_started.elapsed();
    println!(
        "  room archive: {} of ours in {pages} pages of 100 in {mam_paged:?}; catch-up: {caught_ours} in {calls} call(s), {caught_in:?}",
        ours.len(),
    );
    assert_eq!(ours.len(), total, "archived");
    assert_eq!(unique.len(), total, "archived once each");
    assert_eq!(caught_ours, total, "catch-up");
    // Per-sender order in the archive too.
    for sender in ["alice", "bob", "tonmoy"] {
        let seqs: Vec<usize> = ours
            .iter()
            .filter_map(|x| {
                let (s, i) = x.split_once('|')?;
                (s == sender).then(|| i.parse().ok()).flatten()
            })
            .collect();
        assert_eq!(seqs, (0..n).collect::<Vec<_>>(), "archive order of {sender}");
    }

    clients[0].session.destroy_room(&room, Some("stress test done")).await.unwrap();
    guard.destroyed = true;
}

/// A burst of messages from alice to bob with delivery receipts, with a
/// reconnect request and a forced link drop in the middle: every message
/// arrives once, in order, and is acked and confirmed.
#[tokio::test]
#[ignore = "stress test: needs the dev XMPP server and SKYLAR_STRESS_TESTS=1"]
async fn live_stress_direct_burst_with_reconnect() {
    if !enabled() {
        return;
    }
    let n = burst_size(500);
    let t = tag();
    let alice_cfg: XmppConfig = config("alice@localhost", Some(format!("burst-{t}")));
    let mut alice = connect(alice_cfg).await;
    let mut bob = connect(config("bob@localhost", Some(format!("burst-{t}")))).await;
    let prefix = format!("d{t}|");

    let started = Instant::now();
    let mut ids = Vec::with_capacity(n);
    let mut onlines = 0;
    for i in 0..n {
        ids.push(alice.session.send_message("bob@localhost", &format!("{prefix}{i:04}")).unwrap());
        if i == n * 3 / 10 {
            // What the app does on a network change: probe, keep the link.
            alice.session.reconnect_now().unwrap();
        }
        if i == n * 6 / 10 {
            // A real drop: the session resumes (XEP-0198) and re-sends what
            // the server had not acked.
            alice.session.force_reconnect().unwrap();
        }
    }
    let queued = started.elapsed();
    let id_set: HashSet<String> = ids.iter().cloned().collect();

    let mut acked = HashSet::new();
    let mut delivered = HashSet::new();
    let mut resumed = Vec::new();
    let mut received: Vec<usize> = Vec::new();
    let mut seen = HashSet::new();
    let mut duplicates = 0;
    let deadline = Instant::now() + Duration::from_secs(300);
    let mut done_after = None;
    let mut linger_until: Option<Instant> = None;
    loop {
        let until = linger_until.unwrap_or(deadline);
        tokio::select! {
            e = alice.events.recv() => {
                let e = e.expect("alice's session ended");
                match e.kind {
                    XmppEventKind::Acked => { if let Some(id) = e.id.filter(|i| id_set.contains(i)) { acked.insert(id); } }
                    XmppEventKind::Delivered => { if let Some(id) = e.id.filter(|i| id_set.contains(i)) { delivered.insert(id); } }
                    XmppEventKind::Online => { onlines += 1; resumed.push(e.resumed); }
                    _ => {}
                }
            }
            e = bob.events.recv() => {
                let e = e.expect("bob's session ended");
                if e.kind == XmppEventKind::Message {
                    if let Some(seq) = e.text.as_deref().and_then(|x| x.strip_prefix(prefix.as_str())).and_then(|s| s.parse::<usize>().ok()) {
                        if seen.insert(seq) { received.push(seq); } else { duplicates += 1; }
                    }
                }
            }
            _ = tokio::time::sleep_until(until.into()) => break,
        }
        if linger_until.is_none() && received.len() == n && acked.len() == n && delivered.len() == n {
            done_after = Some(started.elapsed());
            linger_until = Some(Instant::now() + Duration::from_secs(3));
        }
    }
    println!(
        "direct burst: {n} messages, queued in {queued:?}; received {} (duplicates {duplicates}), acked {}, delivered {}, \
         reconnects {onlines} (resumed {resumed:?}), complete after {done_after:?}",
        received.len(),
        acked.len(),
        delivered.len()
    );
    if let Some(d) = done_after {
        println!("  {:.0} messages/s end to end (sent, received, receipt back)", n as f64 / d.as_secs_f64());
    }
    let out_of_order = received.windows(2).filter(|w| w[0] > w[1]).count();
    println!("  out of order: {out_of_order}");
    assert_eq!(duplicates, 0, "duplicates at bob");
    assert_eq!(received.len(), n, "lost messages");
    assert_eq!(acked.len(), n, "acks");
    assert_eq!(delivered.len(), n, "receipts");
    assert_eq!(out_of_order, 0, "order");
    assert!(onlines >= 1, "the forced drop reconnected");
}
