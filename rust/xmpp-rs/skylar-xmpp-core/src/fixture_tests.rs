//! Real stanzas recorded from ejabberd (`tests/fixtures/stanzas/`, see its
//! README) fed through the code the live session uses. Ids differ on every
//! capture, so expected ids are read from the fixture itself.

use std::collections::HashMap;
use std::sync::Arc;

use tokio_xmpp::jid::BareJid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::iq::Iq;
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::parsers::presence::Presence;

use crate::carbons::{self, Carbon, Direction};
use crate::iq::IqError;
use crate::message::{handle_message, Context, Dedup, Source};
use crate::payload::PayloadRegistry;
use crate::{mam, MamPage, XmppEvent, XmppEventKind};

macro_rules! fixture {
    ($name:literal) => {
        include_str!(concat!("../tests/fixtures/stanzas/", $name, ".xml"))
            .trim()
            .parse::<Element>()
            .expect(concat!($name, ".xml parses"))
    };
}

/// The recorded client: `fault-a@localhost/phone`.
fn own() -> BareJid {
    BareJid::new("fault-a@localhost").unwrap()
}

fn message(el: Element) -> Message {
    Message::try_from(el).expect("a message")
}

/// `child` of `el` (any namespace) by name, depth first.
fn find<'a>(el: &'a Element, name: &str) -> &'a Element {
    fn walk<'a>(el: &'a Element, name: &str) -> Option<&'a Element> {
        if el.name() == name {
            return Some(el);
        }
        el.children().find_map(|c| walk(c, name))
    }
    walk(el, name).unwrap_or_else(|| panic!("no <{name}/> in the fixture"))
}

/// Events from a live stanza, with replies it would send.
fn live(m: Message) -> (Vec<XmppEvent>, Vec<Message>) {
    let own = own();
    let out = handle_message(m, &Context::live(&own), &PayloadRegistry::default(), Some(&mut Dedup::default()));
    let replies = out.iter().filter_map(|(r, _)| r.clone()).collect();
    (out.into_iter().filter_map(|(_, e)| e).collect(), replies)
}

#[test]
fn chat_message_from_a_contact() {
    let el = fixture!("message_chat");
    let stanza_id = find(&el, "stanza-id").attr("id").unwrap().to_owned();
    let origin_id = find(&el, "origin-id").attr("id").unwrap().to_owned();
    let (events, replies) = live(message(el));
    assert_eq!(events.len(), 1);
    let e = &events[0];
    assert_eq!(e.kind, XmppEventKind::Message);
    assert_eq!(e.jid.as_deref(), Some("fault-b@localhost/desk"));
    assert_eq!(e.text.as_deref(), Some("fixture: hello A"));
    assert_eq!(e.stanza_id.as_deref(), Some(stanza_id.as_str()), "our server's archive id");
    assert_eq!(e.origin_id.as_deref(), Some(origin_id.as_str()));
    assert!(!e.carbon && !e.outgoing);
    // It asked for a receipt: one goes back to the sender's full JID.
    assert_eq!(replies.len(), 1);
    assert_eq!(replies[0].to.as_ref().unwrap().to_string(), "fault-b@localhost/desk");
}

#[test]
fn the_same_message_twice_is_one_event_but_two_receipts() {
    let own = own();
    let mut dedup = Dedup::default();
    let registry = PayloadRegistry::default();
    let mut events = 0;
    let mut receipts = 0;
    for _ in 0..2 {
        let m = message(fixture!("message_chat"));
        for (reply, event) in handle_message(m, &Context::live(&own), &registry, Some(&mut dedup)) {
            events += event.is_some() as usize;
            receipts += reply.is_some() as usize;
        }
    }
    assert_eq!(events, 1, "the re-sent copy is dropped");
    assert_eq!(receipts, 2, "but answered again: the sender may still wait for it");
}

#[test]
fn delivery_receipt() {
    let el = fixture!("message_receipt");
    let id = find(&el, "received").attr("id").unwrap().to_owned();
    let (events, replies) = live(message(el));
    assert!(replies.is_empty(), "receipts are never answered");
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, XmppEventKind::Delivered);
    assert_eq!(events[0].id.as_deref(), Some(id.as_str()));
}

#[test]
fn read_marker() {
    let el = fixture!("message_displayed");
    let id = find(&el, "displayed").attr("id").unwrap().to_owned();
    let (events, _) = live(message(el));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, XmppEventKind::Displayed);
    assert_eq!(events[0].id.as_deref(), Some(id.as_str()));
}

#[test]
fn typing_notification() {
    let (events, _) = live(message(fixture!("message_chat_state")));
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, XmppEventKind::ChatState);
    assert_eq!(events[0].text.as_deref(), Some("composing"));
}

#[test]
fn bounce_is_a_failed_send_not_a_message() {
    let el = fixture!("message_error_bounce");
    let id = el.attr("id").unwrap().to_owned();
    let (events, replies) = live(message(el));
    assert!(replies.is_empty());
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, XmppEventKind::SendFailed);
    assert_eq!(events[0].id.as_deref(), Some(id.as_str()));
}

fn carbon(el: Element, want: Direction) -> Vec<XmppEvent> {
    let own = own();
    let m = message(el);
    let Carbon::Copy(direction, inner, stamp_ms) = carbons::unwrap(&m, &own) else {
        panic!("a valid carbon from our own account");
    };
    assert_eq!(direction, want);
    let ctx = Context {
        own: &own,
        source: Source::Carbon(direction),
        stamp_ms,
    };
    let out = handle_message(*inner, &ctx, &PayloadRegistry::default(), Some(&mut Dedup::default()));
    assert!(out.iter().all(|(reply, _)| reply.is_none()), "copies are never answered");
    out.into_iter().filter_map(|(_, e)| e).collect()
}

#[test]
fn received_carbon() {
    let events = carbon(fixture!("carbon_received"), Direction::Received);
    assert_eq!(events.len(), 1);
    let e = &events[0];
    assert_eq!(e.kind, XmppEventKind::Message);
    assert!(e.carbon && !e.outgoing);
    assert_eq!(e.jid.as_deref(), Some("fault-b@localhost/desk"));
    assert_eq!(e.to.as_deref(), Some("fault-a@localhost/laptop"));
    assert_eq!(e.text.as_deref(), Some("fixture: to the laptop"));
}

#[test]
fn sent_carbon() {
    let events = carbon(fixture!("carbon_sent"), Direction::Sent);
    assert_eq!(events.len(), 1);
    let e = &events[0];
    assert!(e.carbon && e.outgoing, "our own message from another device");
    assert_eq!(e.to.as_deref(), Some("fault-b@localhost"));
    assert_eq!(e.text.as_deref(), Some("fixture: from the laptop"));
}

#[test]
fn carbon_from_someone_else_is_dropped() {
    let forged = include_str!("../tests/fixtures/stanzas/carbon_received.xml").replacen(
        "from='fault-a@localhost' to=",
        "from='fault-b@localhost' to=",
        1,
    );
    let el: Element = forged.trim().parse().unwrap();
    assert_eq!(el.attr("from"), Some("fault-b@localhost"));
    assert!(matches!(carbons::unwrap(&message(el), &own()), Carbon::Forged));
}

#[test]
fn archive_result_and_fin() {
    let el = fixture!("mam_result");
    let archive_id = find(&el, "result").attr("id").unwrap().to_owned();
    let query_id = find(&el, "result").attr("queryid").unwrap().to_owned();
    let m = message(el);
    let archived = mam::unwrap_result(&m).expect("an archive result");
    assert_eq!(archived.id, archive_id);
    assert_eq!(archived.query_id.as_deref(), Some(query_id.as_str()));
    assert!(archived.stamp_ms.is_some_and(|ms| ms > 1_700_000_000_000));
    let own = own();
    let ctx = Context {
        own: &own,
        source: Source::Archive { id: archived.id.clone() },
        stamp_ms: archived.stamp_ms,
    };
    let out = handle_message(archived.message, &ctx, &PayloadRegistry::default(), None);
    assert!(out.iter().all(|(reply, _)| reply.is_none()), "archive results are never answered");
    let events: Vec<XmppEvent> = out.into_iter().filter_map(|(_, e)| e).collect();
    assert_eq!(events.len(), 1);
    assert_eq!(events[0].kind, XmppEventKind::Message);
    assert_eq!(events[0].stanza_id.as_deref(), Some(archive_id.as_str()));
    assert_eq!(events[0].timestamp_ms, archived.stamp_ms);

    let fin_iq = fixture!("iq_mam_fin");
    let fin = find(&fin_iq, "fin").clone();
    let (first, last, count) = (
        find(&fin, "first").text(),
        find(&fin, "last").text(),
        find(&fin, "count").text().parse::<u32>().unwrap(),
    );
    let mut page = MamPage::default();
    mam::apply_fin(&mut page, Some(fin)).unwrap();
    assert!(!page.complete);
    assert_eq!(page.first.as_deref(), Some(first.as_str()));
    assert_eq!(page.last.as_deref(), Some(last.as_str()));
    assert_eq!(page.count, Some(count));
}

#[test]
fn roster_push_is_answered_and_reported() {
    let el = fixture!("iq_roster_push");
    let id = el.attr("id").unwrap().to_owned();
    let iq = Iq::try_from(el).unwrap();
    let shared = Arc::new(crate::worker::Shared::default());
    let mut router = crate::router::default_router(shared.clone());
    let (reply, fx) = router.handle(&iq, &own(), std::iter::empty()).expect("a push is answered");
    assert!(matches!(&reply, Iq::Result { id: reply_id, .. } if *reply_id == id));
    let item = fx
        .events
        .iter()
        .find(|e| e.kind == XmppEventKind::RosterItem)
        .expect("a RosterItem event");
    assert_eq!(item.jid.as_deref(), Some("fault-b@localhost"));
    assert_eq!(item.text.as_deref(), Some("Fixture B"));
    assert_eq!(item.subscription.as_deref(), Some("none"));
    assert_eq!(item.items, ["Fixtures"]);
    let roster = shared.roster.lock().unwrap();
    assert!(format!("{roster:?}").contains("fault-b@localhost"), "kept in the shared roster");
}

#[test]
fn iq_error_is_typed() {
    let iq = Iq::try_from(fixture!("iq_error")).unwrap();
    let Iq::Error { error, .. } = iq else { panic!("an error reply") };
    let err = IqError::from(&error);
    assert!(
        matches!(&err, IqError::Stanza { condition, .. } if condition == "service-unavailable"),
        "{err:?}"
    );
}

#[test]
fn presence_of_our_other_device() {
    let p = Presence::try_from(fixture!("presence_own_device")).unwrap();
    let events = crate::presence::handle_presence(&p, &mut HashMap::new());
    let e = events
        .iter()
        .find(|e| e.kind == XmppEventKind::Presence)
        .expect("a Presence event");
    assert_eq!(e.jid.as_deref(), Some("fault-a@localhost/laptop"));
    assert!(e.available);
    assert_eq!(e.priority, 0);
}
