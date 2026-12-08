//! Incoming and outgoing chat message stanzas.

use std::collections::{HashSet, VecDeque};

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::receipts::{Received, Request as ReceiptRequest};

use crate::payload::{payload_message, PayloadOptions, PayloadRegistry};
use crate::{XmppEvent, XmppEventKind};

pub(crate) const CHAT_MARKERS: &str = "urn:xmpp:chat-markers:0";

/// Skylar call signals: `<call xmlns="urn:skylar:call:0">payload</call>` in a
/// chat message without a body, so other XMPP clients show nothing. The
/// payload is the app's (JSON today); this crate only carries it. Sent
/// through the generic custom payload path.
pub(crate) const SKYLAR_CALL: &str = "urn:skylar:call:0";

/// XEP-0359 origin id: the sender's own id for the message, which a re-sent
/// copy keeps, so the receiver (and the server archive) can drop duplicates.
pub(crate) fn origin_id(id: &str) -> Element {
    Element::builder("origin-id", ns::SID)
        .attr("id".try_into().expect("valid XML name"), id)
        .build()
}

pub(crate) fn chat_message(to: Jid) -> Message {
    Message::new_with_type(MessageType::Chat, Some(to))
}

/// An outgoing chat message that asks for a delivery receipt and can be
/// marked as displayed.
pub(crate) fn outgoing_chat(id: String, to: Jid, body: String) -> Message {
    let mut message = chat_message(to)
        .with_body(Lang(String::new()), body)
        .with_payload(ReceiptRequest)
        .with_payload(ChatState::Active);
    message
        .payloads
        .push(Element::builder("markable", CHAT_MARKERS).build());
    message.payloads.push(origin_id(&id));
    message.id = Some(Id(id));
    message
}

/// A call signal carrying `payload`: a custom payload in the call namespace,
/// stored offline like any message (the app shows old invites as missed).
pub(crate) fn call_signal(id: String, to: Jid, payload: String) -> Message {
    let element = Element::builder("call", SKYLAR_CALL).append(payload).build();
    payload_message(id, to, element, &PayloadOptions::default())
}

/// A read marker for message `id`.
pub(crate) fn displayed_marker(to: Jid, id: String) -> Message {
    let mut message = chat_message(to);
    message.payloads.push(
        Element::builder("displayed", CHAT_MARKERS)
            .attr("id".try_into().expect("valid XML name"), id)
            .build(),
    );
    message
}

fn chat_state_name(state: ChatState) -> &'static str {
    match state {
        ChatState::Active => "active",
        ChatState::Composing => "composing",
        ChatState::Gone => "gone",
        ChatState::Inactive => "inactive",
        ChatState::Paused => "paused",
    }
}

/// Remembers recently seen incoming messages per sender, so a copy re-sent
/// from the sender's outbox (same id) does not show twice.
pub(crate) struct Dedup {
    seen: HashSet<(String, String)>,
    order: VecDeque<(String, String)>,
    capacity: usize,
}

impl Default for Dedup {
    fn default() -> Self {
        Self::with_capacity(4096)
    }
}

impl Dedup {
    pub(crate) fn with_capacity(capacity: usize) -> Self {
        Self {
            seen: HashSet::new(),
            order: VecDeque::new(),
            capacity,
        }
    }

    /// True the first time (`from`'s bare JID, `id`) is seen.
    pub(crate) fn first_time(&mut self, from: &Jid, id: &str) -> bool {
        let key = (from.to_bare().to_string(), id.to_owned());
        if self.seen.contains(&key) {
            return false;
        }
        if self.order.len() >= self.capacity {
            if let Some(old) = self.order.pop_front() {
                self.seen.remove(&old);
            }
        }
        self.seen.insert(key.clone());
        self.order.push_back(key);
        true
    }
}

/// The sender's own id for a message: the XEP-0359 origin id when present,
/// else the stanza id.
fn sender_id(m: &Message) -> Option<String> {
    m.payloads
        .iter()
        .find(|p| p.is("origin-id", ns::SID))
        .and_then(|p| p.attr("id"))
        .map(str::to_owned)
        .or_else(|| m.id.as_ref().map(|i| i.0.clone()))
}

/// Turns an incoming message into app events, plus any automatic reply
/// (a delivery receipt). Children in the namespaces of `payloads` become
/// `Payload` events. A message seen before (same sender and id: a re-send
/// from the sender's outbox) produces no events again, only its receipt.
pub(crate) fn handle_message(
    mut m: Message,
    payloads: &PayloadRegistry,
    dedup: &mut Dedup,
) -> Vec<(Option<Message>, Option<XmppEvent>)> {
    let mut out = Vec::new();
    let from = m.from.clone();
    let from_str = from.as_ref().map(|j| j.to_string());
    let id = m.id.as_ref().map(|i| i.0.clone());
    let dedup_id = sender_id(&m);

    // A bounce carries our own message (body and id) back with type="error":
    // report it as a failed send, never as an incoming message.
    if m.type_ == MessageType::Error {
        let mut e = XmppEvent::new(XmppEventKind::SendFailed);
        e.jid = from_str;
        e.id = id;
        out.push((None, Some(e)));
        return out;
    }
    // Only person-to-person messages become chat messages; headlines (server
    // notices) and group messages are not handled yet.
    let is_chat = matches!(m.type_, MessageType::Chat | MessageType::Normal);

    let mut first_copy = || match (&from, &dedup_id) {
        (Some(from), Some(id)) => dedup.first_time(from, id),
        _ => true,
    };

    if let Some(call) = m.payloads.iter().find(|p| p.is("call", SKYLAR_CALL)) {
        if is_chat && first_copy() {
            let mut e = XmppEvent::new(XmppEventKind::CallSignal);
            e.jid = from_str;
            e.id = id;
            e.text = Some(call.text());
            out.push((None, Some(e)));
        }
        return out;
    }

    let custom: Vec<XmppEvent> = if is_chat {
        payloads
            .matches(&m)
            .map(|p| {
                let mut e = XmppEvent::new(XmppEventKind::Payload);
                e.jid = from_str.clone();
                e.id = id.clone();
                e.text = Some(String::from(p));
                e.namespace = Some(p.ns());
                e
            })
            .collect()
    } else {
        Vec::new()
    };
    // A registered payload owns its message: a body next to it is only the
    // fallback for other clients (e.g. "This message is end-to-end
    // encrypted.") and never becomes a chat message or a receipt.
    let owned_by_payload = !custom.is_empty();
    let has_body = is_chat && !m.bodies.is_empty();
    let first = if has_body || owned_by_payload {
        first_copy()
    } else {
        true
    };
    if first {
        out.extend(custom.into_iter().map(|e| (None, Some(e))));
    }

    if let Ok(Some(received)) = m.extract_payload::<Received>() {
        let mut e = XmppEvent::new(XmppEventKind::Delivered);
        e.jid = from_str.clone();
        e.id = Some(received.id);
        out.push((None, Some(e)));
    }
    if let Some(marker) = m
        .payloads
        .iter()
        .find(|p| p.is("displayed", CHAT_MARKERS))
    {
        let mut e = XmppEvent::new(XmppEventKind::Displayed);
        e.jid = from_str.clone();
        e.id = marker.attr("id").map(str::to_owned);
        out.push((None, Some(e)));
    }
    let receipt_requested = matches!(m.extract_payload::<ReceiptRequest>(), Ok(Some(_)));
    let chat_state = m.extract_payload::<ChatState>().ok().flatten();

    if owned_by_payload {
        // Nothing else to report.
    } else if let (true, Some((_, body))) = (is_chat, m.get_best_body_cloned(vec![])) {
        // A re-sent copy still gets its receipt: the sender may be waiting
        // for it.
        let reply = match (receipt_requested, &from, &id) {
            (true, Some(from), Some(id)) => Some(
                chat_message(from.clone()).with_payload(Received { id: id.clone() }),
            ),
            _ => None,
        };
        let event = first.then(|| {
            let mut e = XmppEvent::new(XmppEventKind::Message);
            e.jid = from_str.clone();
            e.id = id;
            e.text = Some(body);
            e
        });
        out.push((reply, event));
    } else if let Some(state) = chat_state {
        let mut e = XmppEvent::new(XmppEventKind::ChatState);
        e.jid = from_str;
        e.text = Some(chat_state_name(state).to_owned());
        out.push((None, Some(e)));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn jid(s: &str) -> Jid {
        Jid::new(s).unwrap()
    }

    /// `msg` as received from `from`.
    fn from(msg: Message, from: &str) -> Message {
        let mut msg = msg;
        msg.from = Some(jid(from));
        msg
    }

    fn events(out: &[(Option<Message>, Option<XmppEvent>)]) -> Vec<XmppEvent> {
        out.iter().filter_map(|(_, e)| e.clone()).collect()
    }

    /// `handle_message` with no registered payloads and a fresh dedup.
    fn handle(m: Message) -> Vec<(Option<Message>, Option<XmppEvent>)> {
        handle_message(m, &PayloadRegistry::default(), &mut Dedup::default())
    }

    /// Parses a stanza fixture as it arrives from the server.
    fn fixture(xml: &str) -> Message {
        let el: Element = xml.parse().unwrap();
        Message::try_from(el).unwrap()
    }

    #[test]
    fn chat_message_becomes_event_and_receipt_reply() {
        let incoming = from(
            outgoing_chat("m1".into(), jid("bob@localhost"), "hello".into()),
            "alice@localhost/desk",
        );
        let out = handle(incoming);
        assert_eq!(out.len(), 1);

        let (reply, event) = &out[0];
        let event = event.as_ref().unwrap();
        assert_eq!(event.kind, XmppEventKind::Message);
        assert_eq!(event.jid.as_deref(), Some("alice@localhost/desk"));
        assert_eq!(event.id.as_deref(), Some("m1"));
        assert_eq!(event.text.as_deref(), Some("hello"));

        let mut reply = reply.clone().expect("receipt reply");
        assert_eq!(reply.to, Some(jid("alice@localhost/desk")));
        let received = reply.extract_payload::<Received>().unwrap().unwrap();
        assert_eq!(received.id, "m1");
    }

    #[test]
    fn outgoing_chat_carries_an_origin_id() {
        let m = outgoing_chat("m9".into(), jid("bob@localhost"), "x".into());
        let origin = m.payloads.iter().find(|p| p.is("origin-id", ns::SID)).unwrap();
        assert_eq!(origin.attr("id"), Some("m9"));
    }

    #[test]
    fn no_receipt_without_request() {
        let mut m = chat_message(jid("bob@localhost")).with_body(Lang(String::new()), "x".into());
        m.id = Some(Id("m2".into()));
        let out = handle(from(m, "alice@localhost/desk"));
        assert!(out[0].0.is_none());
    }

    #[test]
    fn bounce_is_a_failed_send_not_a_message() {
        let mut m = outgoing_chat("m3".into(), jid("bob@localhost"), "lost".into());
        m.type_ = MessageType::Error;
        let out = handle(from(m, "bob@localhost"));
        let events = events(&out);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::SendFailed);
        assert_eq!(events[0].id.as_deref(), Some("m3"));
        assert!(out[0].0.is_none(), "never reply to an error");
    }

    #[test]
    fn headline_body_is_ignored() {
        let mut m = chat_message(jid("bob@localhost")).with_body(Lang(String::new()), "notice".into());
        m.type_ = MessageType::Headline;
        assert!(handle(from(m, "localhost")).is_empty());
    }

    #[test]
    fn receipt_becomes_delivered() {
        let m = chat_message(jid("alice@localhost")).with_payload(Received { id: "m4".into() });
        let events = events(&handle(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Delivered);
        assert_eq!(events[0].id.as_deref(), Some("m4"));
        assert_eq!(events[0].jid.as_deref(), Some("bob@localhost/phone"));
    }

    #[test]
    fn marker_becomes_displayed() {
        let m = displayed_marker(jid("alice@localhost"), "m5".into());
        let events = events(&handle(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Displayed);
        assert_eq!(events[0].id.as_deref(), Some("m5"));
    }

    #[test]
    fn bare_chat_state_becomes_typing_event() {
        let m = chat_message(jid("alice@localhost")).with_payload(ChatState::Composing);
        let events = events(&handle(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::ChatState);
        assert_eq!(events[0].text.as_deref(), Some("composing"));
    }

    #[test]
    fn call_signal_round_trips_its_payload() {
        let payload = r#"{"t":"call_inv","room":"call-ab","video":true,"at":1}"#;
        let m = call_signal("c1".into(), jid("bob@localhost"), payload.into());
        assert!(m.bodies.is_empty(), "no body: other clients show nothing");
        let out = handle(from(m, "alice@localhost/desk"));
        let events = events(&out);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::CallSignal);
        assert_eq!(events[0].jid.as_deref(), Some("alice@localhost/desk"));
        assert_eq!(events[0].id.as_deref(), Some("c1"));
        assert_eq!(events[0].text.as_deref(), Some(payload));
        assert!(out[0].0.is_none(), "no receipt for a call signal");
    }

    #[test]
    fn call_signal_from_the_old_format_still_parses() {
        // As sent before the generic payload path (no origin id, no hint).
        let m = fixture(
            "<message xmlns='jabber:client' type='chat' id='c0' from='alice@localhost/desk' to='bob@localhost'>\
               <call xmlns='urn:skylar:call:0'>{\"t\":\"call_end\"}</call></message>",
        );
        let events = events(&handle(m));
        assert_eq!(events[0].kind, XmppEventKind::CallSignal);
        assert_eq!(events[0].text.as_deref(), Some("{\"t\":\"call_end\"}"));
    }

    #[test]
    fn call_signal_in_a_headline_is_ignored() {
        let mut m = call_signal("c2".into(), jid("bob@localhost"), "{}".into());
        m.type_ = MessageType::Headline;
        assert!(handle(from(m, "localhost")).is_empty());
    }

    #[test]
    fn chat_state_inside_a_message_is_not_a_separate_event() {
        // outgoing_chat carries <active/>; only the message event comes out.
        let m = outgoing_chat("m6".into(), jid("bob@localhost"), "hi".into());
        let events = events(&handle(from(m, "alice@localhost/desk")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Message);
    }

    #[test]
    fn registered_payload_becomes_a_payload_event() {
        let mut registry = PayloadRegistry::default();
        registry.register("urn:skylar:e2ee").unwrap();
        let m = fixture(
            "<message xmlns='jabber:client' type='chat' id='e1' from='alice@localhost/desk' to='bob@localhost'>\
               <env xmlns='urn:skylar:e2ee' v='2'><ct>AAEC</ct></env>\
               <store xmlns='urn:xmpp:hints'/>\
               <other xmlns='urn:not-registered'/></message>",
        );
        let events = events(&handle_message(m, &registry, &mut Dedup::default()));
        assert_eq!(events.len(), 1);
        let e = &events[0];
        assert_eq!(e.kind, XmppEventKind::Payload);
        assert_eq!(e.jid.as_deref(), Some("alice@localhost/desk"));
        assert_eq!(e.id.as_deref(), Some("e1"));
        assert_eq!(e.namespace.as_deref(), Some("urn:skylar:e2ee"));
        let back: Element = e.text.as_deref().unwrap().parse().unwrap();
        assert!(back.is("env", "urn:skylar:e2ee"));
        assert_eq!(back.attr("v"), Some("2"));
        assert_eq!(back.get_child("ct", "urn:skylar:e2ee").unwrap().text(), "AAEC");
    }

    #[test]
    fn unregistered_payloads_produce_nothing() {
        let m = fixture(
            "<message xmlns='jabber:client' type='chat' id='e2' from='alice@localhost/desk'>\
               <env xmlns='urn:skylar:e2ee'/></message>",
        );
        assert!(handle(m).is_empty());
    }

    #[test]
    fn payload_round_trips_through_payload_message() {
        let mut registry = PayloadRegistry::default();
        registry.register("urn:skylar:e2ee").unwrap();
        let payload = crate::payload::parse_payload("<env xmlns='urn:skylar:e2ee'>x</env>").unwrap();
        let m = payload_message("p1".into(), jid("bob@localhost"), payload, &PayloadOptions::default());
        assert!(m.bodies.is_empty(), "body-less by default");
        let events = events(&handle_message(from(m, "alice@localhost/desk"), &registry, &mut Dedup::default()));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Payload);
        assert_eq!(events[0].id.as_deref(), Some("p1"));
    }

    #[test]
    fn encrypted_payload_carries_eme_and_fallback_body_but_yields_only_the_payload() {
        let mut registry = PayloadRegistry::default();
        registry.register("urn:skylar:e2ee:0").unwrap();
        let payload = crate::payload::parse_payload("<skylar-enc xmlns='urn:skylar:e2ee:0'>AAEC</skylar-enc>").unwrap();
        let options = PayloadOptions {
            store_hint: crate::StoreHint::Store,
            outbox: true,
            fallback_body: Some("This message is end-to-end encrypted.".into()),
            encryption_name: Some("Skylar".into()),
        };
        let m = payload_message("p2".into(), jid("bob@localhost"), payload, &options);

        // On the wire: the envelope, EME, the store hint and the fixed body.
        let el = Element::from(m.clone());
        let eme = el.get_child("encryption", "urn:xmpp:eme:0").expect("EME element");
        assert_eq!(eme.attr("namespace"), Some("urn:skylar:e2ee:0"));
        assert_eq!(eme.attr("name"), Some("Skylar"));
        assert!(el.get_child("store", "urn:xmpp:hints").is_some());
        assert_eq!(
            el.get_child("body", "jabber:client").map(Element::text).as_deref(),
            Some("This message is end-to-end encrypted.")
        );
        assert!(el.get_child("request", "urn:xmpp:receipts").is_none(), "no plaintext receipt request");

        // A receiver that registered the namespace sees only the payload: no
        // chat message for the fallback body, no receipt.
        let out = handle_message(from(m.clone(), "alice@localhost/desk"), &registry, &mut Dedup::default());
        assert!(out.iter().all(|(reply, _)| reply.is_none()));
        let evs = events(&out);
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0].kind, XmppEventKind::Payload);

        // One that didn't sees the fallback as an ordinary message.
        let evs = events(&handle(from(m, "alice@localhost/desk")));
        assert_eq!(evs.len(), 1);
        assert_eq!(evs[0].kind, XmppEventKind::Message);
        assert_eq!(evs[0].text.as_deref(), Some("This message is end-to-end encrypted."));
    }

    #[test]
    fn a_resent_copy_is_dropped_but_still_acknowledged() {
        let registry = PayloadRegistry::default();
        let mut dedup = Dedup::default();
        let m = || from(outgoing_chat("m7".into(), jid("bob@localhost"), "once".into()), "alice@localhost/desk");
        let first = handle_message(m(), &registry, &mut dedup);
        assert_eq!(events(&first).len(), 1);
        // The same message again (from another resource of the same account).
        let mut again = m();
        again.from = Some(jid("alice@localhost/phone"));
        let second = handle_message(again, &registry, &mut dedup);
        assert!(events(&second).is_empty(), "no second message event");
        assert!(second[0].0.is_some(), "receipt sent again");
        // Another sender may reuse the id.
        let other = from(outgoing_chat("m7".into(), jid("bob@localhost"), "x".into()), "carol@localhost/a");
        assert_eq!(events(&handle_message(other, &registry, &mut dedup)).len(), 1);
    }

    #[test]
    fn dedup_forgets_the_oldest_ids_beyond_capacity() {
        let mut d = Dedup::with_capacity(2);
        let a = jid("alice@localhost");
        assert!(d.first_time(&a, "1"));
        assert!(d.first_time(&a, "2"));
        assert!(!d.first_time(&a, "1"));
        assert!(d.first_time(&a, "3"));
        assert!(d.first_time(&a, "1"), "evicted");
    }

    #[test]
    fn receipts_and_markers_are_never_deduplicated() {
        let mut dedup = Dedup::default();
        let registry = PayloadRegistry::default();
        for _ in 0..2 {
            let m = chat_message(jid("alice@localhost")).with_payload(Received { id: "m8".into() });
            assert_eq!(events(&handle_message(from(m, "bob@localhost/phone"), &registry, &mut dedup)).len(), 1);
        }
    }
}
