//! Live tests of the phase 3c-3g features through the public API, against
//! the dev server (docker ejabberd with alice and bob):
//!   SKYLAR_XMPP_HOST=<dev host> SKYLAR_XMPP_PASSWORD=<dev password> cargo test -p skylar-xmpp-core live_ -- --ignored --nocapture
//! Each test cleans up what it changes on the server.

use std::time::Duration;

use tokio::sync::mpsc;

use crate::{
    Bookmark, IqKind, JoinedRoom, MamQuery, PayloadOptions, RoomConfig, PresenceShow, StoreHint, VCard, XmppConfig, XmppEvent, XmppEventKind,
    XmppSession,
};

pub(crate) fn host() -> String {
    std::env::var("SKYLAR_XMPP_HOST").unwrap_or_else(|_| "127.0.0.1".into())
}

/// The dev accounts' password, from `SKYLAR_XMPP_PASSWORD`. It is not kept
/// in the code, so the repository holds no server credentials.
pub(crate) fn dev_password() -> String {
    std::env::var("SKYLAR_XMPP_PASSWORD")
        .expect("set SKYLAR_XMPP_PASSWORD to the dev accounts' password to run the live tests")
}

pub(crate) fn config(jid: &str, resource: Option<String>) -> XmppConfig {
    XmppConfig {
        jid: jid.into(),
        password: dev_password(),
        resource,
        host: host(),
        port: 5222,
        allow_plaintext: true,
        connect_timeout_secs: 10,
        ..XmppConfig::default()
    }
}

pub(crate) struct Client {
    pub(crate) session: XmppSession,
    pub(crate) events: mpsc::UnboundedReceiver<XmppEvent>,
    pub(crate) jid: String,
}

impl Drop for Client {
    fn drop(&mut self) {
        self.session.close();
    }
}

pub(crate) async fn connect(cfg: XmppConfig) -> Client {
    let session = XmppSession::new(cfg);
    let (tx, mut events) = mpsc::unbounded_channel();
    session
        .start(move |e| {
            let _ = tx.send(e);
        })
        .unwrap();
    let online = wait(&mut events, |e| e.kind == XmppEventKind::Online).await;
    Client {
        session,
        events,
        jid: online.jid.unwrap(),
    }
}

/// Waits for the first event matching `want`, dropping the others
/// (`SKYLAR_TEST_TRACE=1` prints every event).
pub(crate) async fn wait(events: &mut mpsc::UnboundedReceiver<XmppEvent>, want: impl Fn(&XmppEvent) -> bool) -> XmppEvent {
    wait_all(events, &[&want]).await.remove(0)
}

pub(crate) type Want<'a> = &'a dyn Fn(&XmppEvent) -> bool;

/// Waits until each of `wants` matched an event, in any order.
pub(crate) async fn wait_all(events: &mut mpsc::UnboundedReceiver<XmppEvent>, wants: &[Want<'_>]) -> Vec<XmppEvent> {
    let mut found: Vec<Option<XmppEvent>> = vec![None; wants.len()];
    tokio::time::timeout(Duration::from_secs(15), async {
        while found.iter().any(Option::is_none) {
            let e = events.recv().await.expect("session ended");
            if std::env::var("SKYLAR_TEST_TRACE").is_ok() {
                eprintln!("event: {e:?}");
            }
            if let Some(i) = (0..wants.len()).find(|&i| found[i].is_none() && wants[i](&e)) {
                found[i] = Some(e);
            }
        }
    })
    .await
    .expect("expected event did not arrive");
    found.into_iter().map(Option::unwrap).collect()
}

pub(crate) fn tag() -> String {
    format!(
        "{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_millis()
            % 1_000_000
    )
}

pub(crate) fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as u64
}

/// Roster add/update/remove and a full subscription handshake between
/// alice and bob, then both rosters back as they were.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_roster_and_subscriptions() {
    let mut alice = connect(config("alice@localhost", None)).await;
    let mut bob = connect(config("bob@localhost", None)).await;
    wait(&mut alice.events, |e| e.kind == XmppEventKind::RosterLoaded).await;
    wait(&mut bob.events, |e| e.kind == XmppEventKind::RosterLoaded).await;
    let alice_before = alice.session.roster();
    let bob_before = bob.session.roster();
    println!("alice roster before: {alice_before:?}");
    println!("bob roster before: {bob_before:?}");
    let had_bob = alice_before.iter().find(|i| i.jid == "bob@localhost").cloned();
    let had_alice = bob_before.iter().find(|i| i.jid == "alice@localhost").cloned();

    // Add (or rename) bob: a roster push on alice's side.
    let name = format!("Bob {}", tag());
    alice
        .session
        .set_roster_item("bob@localhost", Some(&name), &["Skylar test".into()])
        .await
        .unwrap();
    let push = wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::RosterItem && e.jid.as_deref() == Some("bob@localhost")
    })
    .await;
    assert_eq!(push.text.as_deref(), Some(name.as_str()));
    assert_eq!(push.items, ["Skylar test"]);
    let item = alice.session.roster().into_iter().find(|i| i.jid == "bob@localhost").unwrap();
    assert_eq!(item.name.as_deref(), Some(name.as_str()));

    // Subscription handshake (only meaningful when not already subscribed).
    let subscribed_before = had_bob.as_ref().is_some_and(|i| i.subscription == "to" || i.subscription == "both");
    if !subscribed_before {
        alice.session.subscribe("bob@localhost").unwrap();
        let request = wait(&mut bob.events, |e| e.kind == XmppEventKind::SubscriptionRequest).await;
        assert_eq!(request.jid.as_deref(), Some("alice@localhost"));
        bob.session.approve_subscription("alice@localhost").unwrap();
        // The roster push and the `subscribed` presence come in either order.
        let got = wait_all(
            &mut alice.events,
            &[
                &|e: &XmppEvent| e.kind == XmppEventKind::Subscribed && e.jid.as_deref() == Some("bob@localhost"),
                &|e: &XmppEvent| {
                    e.kind == XmppEventKind::RosterItem
                        && e.jid.as_deref() == Some("bob@localhost")
                        && matches!(e.subscription.as_deref(), Some("to") | Some("both"))
                },
            ],
        )
        .await;
        println!("alice sees bob with subscription {:?}", got[1].subscription);
    }

    // Bob's presence per device, with show and status.
    bob.session
        .set_presence(PresenceShow::Away, Some("testing presence"), 3)
        .unwrap();
    let p = wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Presence && e.jid.as_deref() == Some(bob.jid.as_str()) && e.show.is_some()
    })
    .await;
    assert_eq!(p.show.as_deref(), Some("away"));
    assert_eq!(p.text.as_deref(), Some("testing presence"));
    assert_eq!(p.priority, 3);
    bob.session.set_presence(PresenceShow::Available, None, 0).unwrap();

    // Last activity of an online contact (the server answers for the bare JID).
    match alice.session.last_activity("bob@localhost").await {
        Ok(last) => println!("last activity of bob: {last:?}"),
        Err(e) => println!("last activity of bob refused: {e}"),
    }
    let server_uptime = alice.session.last_activity("localhost").await;
    println!("server last activity (uptime): {server_uptime:?}");

    // Clean up: back to the rosters from before.
    match had_bob {
        None => {
            alice.session.remove_roster_item("bob@localhost").await.unwrap();
            wait(&mut alice.events, |e| {
                e.kind == XmppEventKind::RosterItem
                    && e.jid.as_deref() == Some("bob@localhost")
                    && e.subscription.as_deref() == Some("remove")
            })
            .await;
        }
        Some(item) => alice
            .session
            .set_roster_item(&item.jid, item.name.as_deref(), &item.groups)
            .await
            .unwrap(),
    }
    match had_alice {
        None => {
            // The approval put alice on bob's roster (subscription "from").
            if bob.session.roster().iter().any(|i| i.jid == "alice@localhost") {
                bob.session.remove_roster_item("alice@localhost").await.unwrap();
            }
        }
        Some(item) => bob
            .session
            .set_roster_item(&item.jid, item.name.as_deref(), &item.groups)
            .await
            .unwrap(),
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let alice_after = alice.session.roster();
    let bob_after = bob.session.roster();
    println!("alice roster after: {alice_after:?}");
    println!("bob roster after: {bob_after:?}");
    assert_eq!(
        alice_after.iter().map(|i| (&i.jid, &i.subscription)).collect::<Vec<_>>(),
        alice_before.iter().map(|i| (&i.jid, &i.subscription)).collect::<Vec<_>>()
    );
    assert_eq!(
        bob_after.iter().map(|i| (&i.jid, &i.subscription)).collect::<Vec<_>>(),
        bob_before.iter().map(|i| (&i.jid, &i.subscription)).collect::<Vec<_>>()
    );
}

/// Carbons between two resources of alice: what one sends (a message and
/// a custom payload) and receives shows up on the other, marked.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_carbons_between_two_resources() {
    let t = tag();
    let mut one = connect(config("alice@localhost", Some(format!("carbons-a-{t}")))).await;
    let mut two_cfg = config("alice@localhost", Some(format!("carbons-b-{t}")));
    two_cfg.payload_namespaces = vec!["urn:skylar:test:0".into()];
    let mut two = connect(two_cfg).await;
    let bob = connect(config("bob@localhost", None)).await;
    // Let carbons be enabled on both before sending.
    tokio::time::sleep(Duration::from_secs(1)).await;

    let text = format!("sent from one {t}");
    let id = one.session.send_message("bob@localhost", &text).unwrap();
    let sent = wait(&mut two.events, |e| e.kind == XmppEventKind::Message && e.text.as_deref() == Some(text.as_str())).await;
    assert!(sent.carbon && sent.outgoing, "{sent:?}");
    assert_eq!(sent.to.as_deref(), Some("bob@localhost"));
    assert_eq!(sent.id.as_deref(), Some(id.as_str()));
    assert_eq!(sent.origin_id.as_deref(), Some(id.as_str()));
    println!("sent carbon: {sent:?}");

    // The encrypted envelope must reach our other devices the same way.
    let xml = format!("<env xmlns='urn:skylar:test:0' n='{t}'/>");
    let pid = one
        .session
        .send_payload(
            "bob@localhost",
            &xml,
            PayloadOptions {
                store_hint: StoreHint::Store,
                outbox: true,
                ..PayloadOptions::default()
            },
        )
        .unwrap();
    let payload = wait(&mut two.events, |e| e.kind == XmppEventKind::Payload && e.id.as_deref() == Some(pid.as_str())).await;
    assert!(payload.carbon && payload.outgoing);
    assert_eq!(payload.namespace.as_deref(), Some("urn:skylar:test:0"));

    // Bob writes to resource one: resource two gets a received carbon.
    let reply = format!("to resource one {t}");
    bob.session.send_message(&one.jid, &reply).unwrap();
    let live = wait(&mut one.events, |e| e.kind == XmppEventKind::Message && e.text.as_deref() == Some(reply.as_str())).await;
    assert!(!live.carbon);
    println!("live stanza id on one: {:?}", live.stanza_id);
    let copy = wait(&mut two.events, |e| e.kind == XmppEventKind::Message && e.text.as_deref() == Some(reply.as_str())).await;
    assert!(copy.carbon && !copy.outgoing, "{copy:?}");
    assert!(copy.jid.unwrap().starts_with("bob@localhost"));
}

/// MAM with RSM paging: five messages, read back two at a time, then a
/// catch-up from the first id.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_mam_paging_and_catch_up() {
    let t = tag();
    let alice = connect(config("alice@localhost", None)).await;
    let mut bob = connect(config("bob@localhost", None)).await;
    let start = now_ms().saturating_sub(2_000);
    let mut ids = Vec::new();
    for i in 0..5 {
        ids.push(alice.session.send_message("bob@localhost", &format!("mam {t} #{i}")).unwrap());
    }
    for _ in 0..5 {
        wait(&mut bob.events, |e| e.kind == XmppEventKind::Message && e.text.as_deref().is_some_and(|x| x.contains(&t))).await;
    }
    tokio::time::sleep(Duration::from_millis(500)).await;

    let mut texts = Vec::new();
    let mut our_ids = Vec::new();
    let mut after = None;
    let mut pages = 0;
    loop {
        let page = alice
            .session
            .mam_query(MamQuery {
                with: Some("bob@localhost".into()),
                start_ms: Some(start),
                after: after.clone(),
                max: 2,
                ..MamQuery::default()
            })
            .await
            .unwrap();
        pages += 1;
        println!(
            "page {pages}: {} messages, complete={}, first={:?}, last={:?}, count={:?}",
            page.messages.len(),
            page.complete,
            page.first,
            page.last,
            page.count
        );
        assert!(page.messages.len() <= 2);
        for m in &page.messages {
            assert!(m.stanza_id.is_some(), "archive id on every result");
            assert!(m.timestamp_ms.is_some());
            if m.text.as_deref().is_some_and(|x| x.contains(&t)) {
                assert!(m.outgoing, "alice's own messages");
                texts.push(m.text.clone().unwrap());
                our_ids.push(m.stanza_id.clone().unwrap());
            }
        }
        if page.complete || page.messages.is_empty() {
            break;
        }
        after = page.last;
        assert!(pages < 20, "paging terminates");
    }
    assert_eq!(texts, (0..5).map(|i| format!("mam {t} #{i}")).collect::<Vec<_>>());
    assert!(pages >= 3, "five messages in pages of two");

    // The newest page, and a catch-up after the first of our messages.
    let last = alice
        .session
        .mam_query(MamQuery {
            with: Some("bob@localhost".into()),
            before: Some(String::new()),
            max: 2,
            ..MamQuery::default()
        })
        .await
        .unwrap();
    assert_eq!(last.messages.last().unwrap().text.as_deref(), Some(format!("mam {t} #4").as_str()));
    let caught = alice.session.catch_up(Some(&our_ids[0]), 0).await.unwrap();
    let caught_texts: Vec<_> = caught
        .messages
        .iter()
        .filter_map(|m| m.text.clone())
        .filter(|x| x.contains(&t))
        .collect();
    println!("catch-up got {} messages, complete={}", caught.messages.len(), caught.complete);
    assert_eq!(caught_texts, (1..5).map(|i| format!("mam {t} #{i}")).collect::<Vec<_>>());
    assert!(caught.complete);
    assert_eq!(ids.len(), 5);
}

/// vCard set and get on alice, restoring her original vCard afterwards;
/// bob sees the avatar hash change if he sees alice's presence.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_vcard_set_get_and_restore() {
    let alice = connect(config("alice@localhost", None)).await;
    let original = alice
        .session
        .send_iq(None, IqKind::Get, "<vCard xmlns='vcard-temp'/>", None)
        .await;
    println!("alice's vCard before: {:?}", original.as_ref().map(|o| o.as_ref().map(|x| x.len())));
    let before = alice.session.get_vcard(None).await.unwrap();

    let t = tag();
    let card = VCard {
        full_name: Some(format!("Alice Test {t}")),
        nickname: Some("al".into()),
        photo_type: Some("image/png".into()),
        photo: Some(vec![0x89, b'P', b'N', b'G', 1, 2, 3]),
    };
    alice.session.set_vcard(card.clone()).await.unwrap();
    assert_eq!(alice.session.get_vcard(None).await.unwrap(), card);
    let bob = connect(config("bob@localhost", None)).await;
    assert_eq!(bob.session.get_vcard(Some("alice@localhost")).await.unwrap(), card, "others read it");

    // Restore exactly what was there.
    let restore = match original {
        Ok(Some(xml)) => xml,
        _ => "<vCard xmlns='vcard-temp'/>".to_owned(),
    };
    alice.session.send_iq(None, IqKind::Set, &restore, None).await.unwrap();
    assert_eq!(alice.session.get_vcard(None).await.unwrap(), before);
}

/// Block and unblock (with the pushes), leaving the blocklist as it was.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_block_and_unblock() {
    let mut alice = connect(config("alice@localhost", None)).await;
    let before = alice.session.blocklist().await.unwrap();
    let spammer = format!("spam-{}@localhost", tag());
    alice.session.block(std::slice::from_ref(&spammer)).await.unwrap();
    let pushed = wait(&mut alice.events, |e| e.kind == XmppEventKind::Blocked).await;
    assert_eq!(pushed.items, std::slice::from_ref(&spammer));
    assert!(alice.session.blocklist().await.unwrap().contains(&spammer));
    alice.session.unblock(std::slice::from_ref(&spammer)).await.unwrap();
    let pushed = wait(&mut alice.events, |e| e.kind == XmppEventKind::Unblocked).await;
    assert_eq!(pushed.items, std::slice::from_ref(&spammer));
    assert_eq!(alice.session.blocklist().await.unwrap(), before);
}

/// Upload service discovery and a slot request (no upload).
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_upload_slot() {
    let alice = connect(config("alice@localhost", None)).await;
    let service = alice.session.upload_service().await.unwrap().expect("an upload service");
    println!("upload service: {service:?}");
    let slot = alice
        .session
        .request_upload_slot("skylar-test.bin", 1234, Some("application/octet-stream"))
        .await
        .unwrap();
    println!("PUT {} ({} headers), GET {}", slot.put_url, slot.headers.len(), slot.get_url);
    assert!(slot.put_url.starts_with("http"));
    assert!(slot.get_url.contains("skylar-test.bin"));
    if let Some(max) = service.max_file_size {
        let err = alice.session.request_upload_slot("big.bin", max + 1, None).await.unwrap_err();
        println!("too big: {err}");
    }
}

/// Disco of the server, and of our own client through caps.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_disco_of_the_server_and_our_caps() {
    let alice = connect(config("alice@localhost", None)).await;
    let info = alice.session.disco_info(None, None).await.unwrap();
    println!("server identities: {:?}", info.identities);
    println!("server features: {:?}", info.features);
    assert!(info.identities.iter().any(|i| i.category == "server"));
    for f in ["urn:xmpp:carbons:2", "urn:xmpp:mam:2", "urn:xmpp:blocking", "jabber:iq:last"] {
        println!("server supports {f}: {}", info.has_feature(f));
    }
    let items = alice.session.disco_items(None, None).await.unwrap();
    println!("server items: {items:?}");

    // Bob's client answers disco#info with what we support.
    let bob = connect(config("bob@localhost", Some(format!("disco-{}", tag())))).await;
    let theirs = alice.session.disco_info(Some(&bob.jid), None).await.unwrap();
    for f in ["urn:xmpp:carbons:2", "urn:xmpp:message-correct:0", "urn:xmpp:reactions:0", "http://jabber.org/protocol/caps"] {
        assert!(theirs.has_feature(f), "missing {f}");
    }
}

/// Client state indication is accepted by the server (the stream keeps
/// working after `<inactive/>` and `<active/>`).
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_client_state_indication() {
    let alice = connect(config("alice@localhost", None)).await;
    alice.session.set_client_active(false).unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    alice.session.ping().await.unwrap();
    alice.session.set_client_active(true).unwrap();
    tokio::time::sleep(Duration::from_millis(300)).await;
    alice.session.ping().await.unwrap();
}

/// Corrections, replies, reactions and retractions reach the contact as
/// their own events.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_message_features() {
    let t = tag();
    let alice = connect(config("alice@localhost", None)).await;
    let mut bob = connect(config("bob@localhost", None)).await;
    let original = alice.session.send_message("bob@localhost", &format!("typo {t}")).unwrap();
    wait(&mut bob.events, |e| e.kind == XmppEventKind::Message && e.id.as_deref() == Some(original.as_str())).await;

    alice.session.send_correction("bob@localhost", &original, &format!("fixed {t}")).unwrap();
    let c = wait(&mut bob.events, |e| e.kind == XmppEventKind::Correction).await;
    assert_eq!(c.ref_id.as_deref(), Some(original.as_str()));
    assert_eq!(c.text, Some(format!("fixed {t}")));

    alice
        .session
        .send_reply("bob@localhost", &format!("reply {t}"), &original, Some("alice@localhost"))
        .unwrap();
    let r = wait(&mut bob.events, |e| e.kind == XmppEventKind::Message && e.ref_id.is_some()).await;
    assert_eq!(r.ref_id.as_deref(), Some(original.as_str()));
    assert_eq!(r.text, Some(format!("reply {t}")));

    alice.session.send_reaction("bob@localhost", &original, &["👍".into()]).unwrap();
    let x = wait(&mut bob.events, |e| e.kind == XmppEventKind::Reaction).await;
    assert_eq!(x.items, ["👍"]);

    alice.session.send_retraction("bob@localhost", &original).unwrap();
    let y = wait(&mut bob.events, |e| e.kind == XmppEventKind::Retraction).await;
    assert_eq!(y.ref_id.as_deref(), Some(original.as_str()));
}

/// Destroys a test room when dropped, so a failing test leaves nothing
/// behind on the shared server.
pub(crate) struct RoomGuard {
    pub(crate) owner: XmppConfig,
    pub(crate) room: String,
    pub(crate) destroyed: bool,
}

impl Drop for RoomGuard {
    fn drop(&mut self) {
        if self.destroyed {
            return;
        }
        let (owner, room) = (self.owner.clone(), self.room.clone());
        // A fresh runtime: the test's own may be shutting down.
        let _ = std::thread::spawn(move || {
            tokio::runtime::Runtime::new().unwrap().block_on(async move {
                let mut cfg = owner;
                cfg.resource = Some(format!("cleanup-{}", tag()));
                let c = connect(cfg).await;
                let _ = c.session.join_room(&room, "cleanup", None).await;
                let _ = c.session.destroy_room(&room, Some("test cleanup")).await;
            })
        })
        .join();
    }
}

fn condition(r: &Result<JoinedRoom, crate::IqError>) -> Option<&str> {
    match r {
        Err(crate::IqError::Stanza { condition, .. }) => Some(condition.as_str()),
        _ => None,
    }
}

/// A full group chat between alice (owner) and bob (member) in a fresh
/// Skylar-style room (persistent, members-only, non-anonymous, archived),
/// destroyed at the end.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_group_chat() {
    let t = tag();
    let mut alice_cfg = config("alice@localhost", Some(format!("muc-{t}")));
    alice_cfg.payload_namespaces = vec!["urn:skylar:test:group".into()];
    let mut alice = connect(alice_cfg.clone()).await;
    let mut bob_cfg = config("bob@localhost", Some(format!("muc-{t}")));
    bob_cfg.payload_namespaces = vec!["urn:skylar:test:group".into()];
    let mut bob = connect(bob_cfg).await;

    let service = alice.session.muc_service().await.unwrap().expect("a MUC service");
    println!("MUC service: {service}");
    let room = format!("skylar-test-{t}@{service}");
    let mut guard = RoomGuard {
        owner: alice_cfg.clone(),
        room: room.clone(),
        destroyed: false,
    };

    let joined = alice
        .session
        .create_room(&room, "alice", RoomConfig::skylar_group(Some(format!("Test {t}"))))
        .await
        .unwrap();
    assert!(joined.created && joined.joined);
    assert_eq!(joined.affiliation, "owner");
    wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::RoomJoined && e.room.as_deref() == Some(room.as_str())
    })
    .await;
    let config = alice.session.room_config(&room).await.unwrap();
    println!("room config: {config:?}");
    assert_eq!(config.name, Some(format!("Test {t}")));
    assert_eq!(config.members_only, Some(true));
    assert_eq!(config.persistent, Some(true));
    assert_eq!(config.non_anonymous, Some(true));
    assert_eq!(config.archiving, Some(true));
    // Creating it again is refused.
    let again = alice.session.create_room(&room, "alice", RoomConfig::default()).await;
    assert_eq!(condition(&again), Some("conflict"), "{again:?}");
    assert_eq!(alice.session.joined_rooms().len(), 1);

    // Members-only: bob cannot join until he is a member.
    let refused = bob.session.join_room(&room, "bob", None).await;
    println!("bob before membership: {refused:?}");
    assert_eq!(condition(&refused), Some("registration-required"));
    alice
        .session
        .set_room_affiliation(&room, "bob@localhost", "member", None)
        .await
        .unwrap();
    let members = alice.session.room_members(&room).await.unwrap();
    println!("members: {members:?}");
    assert!(members.iter().any(|m| m.jid == "bob@localhost" && m.affiliation == "member"));
    assert!(members.iter().any(|m| m.jid == "alice@localhost" && m.affiliation == "owner"));

    // Both kinds of invitation.
    let mediated = format!("mediated {t}");
    alice.session.invite_to_room(&room, "bob@localhost", Some(&mediated)).unwrap();
    let inv = wait(&mut bob.events, |e| {
        e.kind == XmppEventKind::RoomInvite && e.reason.as_deref() == Some(mediated.as_str())
    })
    .await;
    assert_eq!(inv.room.as_deref(), Some(room.as_str()));
    assert_eq!(inv.jid.as_deref(), Some("alice@localhost"));
    let direct = format!("direct {t}");
    alice.session.send_direct_invite("bob@localhost", &room, Some(&direct)).unwrap();
    let inv = wait(&mut bob.events, |e| {
        e.kind == XmppEventKind::RoomInvite && e.reason.as_deref() == Some(direct.as_str())
    })
    .await;
    assert_eq!(inv.namespace.as_deref(), Some("jabber:x:conference"));
    assert_eq!(inv.jid.as_deref(), Some("alice@localhost"));

    // A taken nick, then a proper join.
    let conflict = bob.session.join_room(&room, "alice", None).await;
    assert_eq!(condition(&conflict), Some("conflict"), "{conflict:?}");
    let bob_joined = bob.session.join_room(&room, "bob", None).await.unwrap();
    assert_eq!(bob_joined.affiliation, "member");
    let occupant = wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Occupant && e.nick.as_deref() == Some("bob") && e.available
    })
    .await;
    assert_eq!(occupant.real_jid.as_deref(), Some("bob@localhost"));
    assert_eq!(occupant.affiliation.as_deref(), Some("member"));
    let bob_sees: Vec<_> = bob
        .session
        .room_occupants(&room)
        .into_iter()
        .map(|o| (o.nick, o.real_jid))
        .collect();
    println!("bob sees occupants: {bob_sees:?}");
    assert!(bob_sees.contains(&("alice".to_string(), Some("alice@localhost".to_string()))));
    // A member reads the member list (needed to encrypt to everyone).
    let bob_list = bob.session.room_members(&room).await;
    println!("member list as a member: {bob_list:?}");

    // Messages both ways; our own reflection is outgoing.
    let text = format!("hello group {t}");
    let id = alice.session.send_message(&room, &text).unwrap();
    let got = wait(&mut bob.events, |e| {
        e.kind == XmppEventKind::Message && e.text.as_deref() == Some(text.as_str())
    })
    .await;
    assert!(got.groupchat && !got.outgoing);
    assert_eq!(got.room.as_deref(), Some(room.as_str()));
    assert_eq!(got.nick.as_deref(), Some("alice"));
    assert_eq!(got.real_jid.as_deref(), Some("alice@localhost"));
    assert_eq!(got.origin_id.as_deref(), Some(id.as_str()));
    assert!(got.stanza_id.is_some(), "the room's archive id");
    let echo = wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Message && e.text.as_deref() == Some(text.as_str())
    })
    .await;
    assert!(echo.outgoing && echo.groupchat);

    bob.session
        .send_payload(
            &room,
            &format!("<p xmlns='urn:skylar:test:group'>{t}</p>"),
            // ejabberd archives a message only with a body or a store hint.
            PayloadOptions {
                store_hint: crate::payload::StoreHint::Store,
                ..PayloadOptions::default()
            },
        )
        .unwrap();
    let p = wait(&mut alice.events, |e| e.kind == XmppEventKind::Payload && e.groupchat).await;
    assert_eq!(p.nick.as_deref(), Some("bob"));
    assert_eq!(p.real_jid.as_deref(), Some("bob@localhost"));
    assert!(p.text.unwrap().contains(&t));

    bob.session.send_chat_state(&room, "composing").unwrap();
    let typing = wait(&mut alice.events, |e| e.kind == XmppEventKind::ChatState && e.groupchat).await;
    assert_eq!(typing.nick.as_deref(), Some("bob"));

    alice.session.send_correction(&room, &id, &format!("fixed {t}")).unwrap();
    let c = wait(&mut bob.events, |e| e.kind == XmppEventKind::Correction && e.groupchat).await;
    assert_eq!(c.ref_id.as_deref(), Some(id.as_str()));
    alice.session.send_reaction(&room, &id, &["👍".into()]).unwrap();
    let r = wait(&mut bob.events, |e| e.kind == XmppEventKind::Reaction && e.groupchat).await;
    assert_eq!(r.items, ["👍"]);

    alice.session.set_room_subject(&room, &format!("Subject {t}")).unwrap();
    let s = wait(&mut bob.events, |e| e.kind == XmppEventKind::RoomSubject).await;
    assert_eq!(s.text, Some(format!("Subject {t}")));

    // The room's archive.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let page = alice
        .session
        .room_mam_query(
            &room,
            MamQuery {
                before: Some(String::new()),
                max: 20,
                ..MamQuery::default()
            },
        )
        .await
        .unwrap();
    println!("room archive: {} messages", page.messages.len());
    let archived = page
        .messages
        .iter()
        .find(|m| m.kind == XmppEventKind::Message && m.text.as_deref() == Some(text.as_str()))
        .expect("our message archived");
    assert!(archived.groupchat && archived.outgoing, "{archived:?}");
    assert!(archived.stanza_id.is_some());
    let theirs = page
        .messages
        .iter()
        .find(|m| m.kind == XmppEventKind::Payload)
        .expect("bob's payload archived");
    println!("bob's archived payload: {theirs:?}");
    assert!(!theirs.outgoing);
    let caught = bob
        .session
        .room_catch_up(&room, archived.stanza_id.as_deref(), 0)
        .await
        .unwrap();
    assert!(caught.complete);
    assert!(caught.messages.iter().any(|m| m.kind == XmppEventKind::Payload));

    // Leave, rejoin, then removal by the owner.
    bob.session.leave_room(&room).unwrap();
    let left = wait(&mut bob.events, |e| e.kind == XmppEventKind::RoomLeft).await;
    assert_eq!(left.text.as_deref(), Some("left"));
    wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Occupant && e.nick.as_deref() == Some("bob") && !e.available
    })
    .await;
    assert!(bob.session.joined_rooms().is_empty());
    bob.session.join_room(&room, "bob", None).await.unwrap();
    alice
        .session
        .set_room_affiliation(&room, "bob@localhost", "none", Some("bye"))
        .await
        .unwrap();
    let removed = wait(&mut bob.events, |e| e.kind == XmppEventKind::RoomLeft).await;
    println!("bob removed: {removed:?}");
    assert_eq!(removed.text.as_deref(), Some("affiliation"));

    alice.session.destroy_room(&room, Some("test done")).await.unwrap();
    guard.destroyed = true;
    let gone = wait(&mut alice.events, |e| e.kind == XmppEventKind::RoomLeft).await;
    assert_eq!(gone.text.as_deref(), Some("destroyed"));
    assert!(alice.session.joined_rooms().is_empty());
}

/// Bookmarks on alice, seen by a second device of hers; removed at the end.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_bookmarks() {
    let t = tag();
    let desk = connect(config("alice@localhost", Some(format!("bm-desk-{t}")))).await;
    let mut laptop = connect(config("alice@localhost", Some(format!("bm-laptop-{t}")))).await;
    let room = format!("skylar-bookmark-{t}@conference.localhost");
    let before = desk.session.bookmarks().await.unwrap();
    println!("bookmarks before: {}", before.len());
    desk.session
        .set_bookmark(Bookmark {
            jid: room.clone(),
            name: Some(format!("Bookmark {t}")),
            nick: Some("alice".into()),
            autojoin: true,
            password: None,
        })
        .await
        .unwrap();
    let push = wait(&mut laptop.events, |e| {
        e.kind == XmppEventKind::Bookmark && e.room.as_deref() == Some(room.as_str())
    })
    .await;
    assert!(push.autojoin);
    assert_eq!(push.text, Some(format!("Bookmark {t}")));
    let all = laptop.session.bookmarks().await.unwrap();
    let mine = all.iter().find(|b| b.jid == room).expect("listed");
    assert_eq!(mine.nick.as_deref(), Some("alice"));
    assert_eq!(all.len(), before.len() + 1);

    desk.session.remove_bookmark(&room).await.unwrap();
    wait(&mut laptop.events, |e| {
        e.kind == XmppEventKind::BookmarkRemoved && e.room.as_deref() == Some(room.as_str())
    })
    .await;
    assert_eq!(desk.session.bookmarks().await.unwrap().len(), before.len());
}

/// A fresh Skylar-style room owned by `owner` with `members` made members
/// and joined (nick = local part). Destroyed when the guard drops.
pub(crate) async fn live_group(
    owner: &mut Client,
    owner_cfg: &XmppConfig,
    members: &mut [&mut Client],
    name: &str,
) -> (String, RoomGuard) {
    let service = owner.session.muc_service().await.unwrap().expect("a MUC service");
    let room = format!("skylar-{name}-{}@{service}", tag());
    let guard = RoomGuard {
        owner: owner_cfg.clone(),
        room: room.clone(),
        destroyed: false,
    };
    owner
        .session
        .create_room(&room, local(&owner.jid), RoomConfig::skylar_group(Some(name.into())))
        .await
        .unwrap();
    for m in members.iter_mut() {
        owner
            .session
            .set_room_affiliation(&room, bare(&m.jid), "member", None)
            .await
            .unwrap();
        m.session.join_room(&room, local(&m.jid), None).await.unwrap();
    }
    // The owner sees each member arrive.
    for m in members.iter() {
        let nick = local(&m.jid);
        wait(&mut owner.events, |e| {
            e.kind == XmppEventKind::Occupant && e.nick.as_deref() == Some(nick) && e.available
        })
        .await;
    }
    (room, guard)
}

pub(crate) fn local(jid: &str) -> &str {
    jid.split('@').next().unwrap()
}

pub(crate) fn bare(jid: &str) -> &str {
    jid.split('/').next().unwrap()
}

/// A sender cannot claim another member's real JID: a groupchat message
/// carrying a forged `<x muc#user><item jid=…/>` is attributed to whoever
/// the room says sent it, live and in the room's archive. Leave
/// announcements and encrypted group senders rely on this.
#[tokio::test]
#[ignore = "needs the local dev XMPP server"]
async fn live_group_sender_claim_is_not_trusted() {
    use tokio_xmpp::jid::Jid;
    use tokio_xmpp::minidom::Element;
    use tokio_xmpp::parsers::message::{Message, MessageType};

    let t = tag();
    let alice_cfg = config("alice@localhost", Some(format!("claim-{t}")));
    let mut alice = connect(alice_cfg.clone()).await;
    let mut bob = connect(config("bob@localhost", Some(format!("claim-{t}")))).await;
    let (room, mut guard) = live_group(&mut alice, &alice_cfg, &mut [&mut bob], "claim").await;

    let text = format!("forged {t}");
    let m = Message::new_with_type(MessageType::Groupchat, Some(Jid::new(&room).unwrap()));
    let mut m = m.with_body(tokio_xmpp::parsers::message::Lang(String::new()), text.clone());
    m.payloads.push(
        Element::builder("x", crate::muc::MUC_USER)
            .append(
                Element::builder("item", crate::muc::MUC_USER)
                    .attr(tokio_xmpp::minidom::rxml::NcName::try_from("jid").unwrap(), "alice@localhost")
                    .build(),
            )
            .build(),
    );
    bob.session.send_raw_message(m).unwrap();
    let got = wait(&mut alice.events, |e| {
        e.kind == XmppEventKind::Message && e.text.as_deref() == Some(text.as_str())
    })
    .await;
    println!("live: {got:?}");
    assert_eq!(got.nick.as_deref(), Some("bob"));
    assert_eq!(got.real_jid.as_deref(), Some("bob@localhost"), "live claim trusted");
    assert!(!got.outgoing);

    tokio::time::sleep(Duration::from_millis(500)).await;
    let page = alice
        .session
        .room_mam_query(
            &room,
            MamQuery {
                before: Some(String::new()),
                max: 20,
                ..MamQuery::default()
            },
        )
        .await
        .unwrap();
    let archived = page
        .messages
        .iter()
        .find(|m| m.text.as_deref() == Some(text.as_str()))
        .expect("archived");
    println!("archived: {archived:?}");
    assert_eq!(archived.real_jid.as_deref(), Some("bob@localhost"), "archived claim trusted");
    assert!(!archived.outgoing);
    alice.session.destroy_room(&room, None).await.unwrap();
    guard.destroyed = true;
}
