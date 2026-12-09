//! Incoming and outgoing chat message stanzas.

use std::collections::{HashSet, VecDeque};

use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::receipts::{Received, Request as ReceiptRequest};

use crate::carbons::Direction;
use crate::edits::Edit;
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
        self.first_time_key(from.to_bare().to_string(), id)
    }

    /// True the first time (`sender`, `id`) is seen.
    pub(crate) fn first_time_key(&mut self, sender: String, id: &str) -> bool {
        let key = (sender, id.to_owned());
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
    origin_id_of(m).or_else(|| m.id.as_ref().map(|i| i.0.clone()))
}

fn origin_id_of(m: &Message) -> Option<String> {
    m.payloads
        .iter()
        .find(|p| p.is("origin-id", ns::SID))
        .and_then(|p| p.attr("id"))
        .map(str::to_owned)
}

/// The XEP-0359 stanza id assigned `by` `own` (our bare JID, or the room
/// for group messages); ids from anyone else could be forged by the sender.
fn stanza_id_by(m: &Message, own: &BareJid) -> Option<String> {
    m.payloads
        .iter()
        .filter(|p| p.is("stanza-id", ns::SID))
        .find(|p| p.attr("by").and_then(|b| BareJid::new(b).ok()).as_ref() == Some(own))
        .and_then(|p| p.attr("id"))
        .map(str::to_owned)
}

/// XEP-0203 delay on a message (offline storage), in Unix milliseconds.
fn delay_ms(m: &Message) -> Option<u64> {
    let delay = m.payloads.iter().find(|p| p.is("delay", ns::DELAY))?;
    let stamp: tokio_xmpp::parsers::date::DateTime = delay.attr("stamp")?.parse().ok()?;
    Some(stamp.0.timestamp_millis().max(0) as u64)
}

/// Where a message came from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Source {
    /// Straight from the stream.
    Live,
    /// A carbon copy (already unwrapped and checked) from our account.
    Carbon(Direction),
    /// From an archive query; `id` is the archive's id for it.
    Archive { id: String },
}

/// How to treat an incoming message.
pub(crate) struct Context<'a> {
    pub own: &'a BareJid,
    pub source: Source,
    /// When the wrapper (carbon or archive result) says it was sent.
    pub stamp_ms: Option<u64>,
}

impl<'a> Context<'a> {
    pub(crate) fn live(own: &'a BareJid) -> Self {
        Self {
            own,
            source: Source::Live,
            stamp_ms: None,
        }
    }
}

/// Turns an incoming message into app events, plus any automatic reply
/// (a delivery receipt, only for live messages: never for carbons or
/// archived copies). Children in the namespaces of `payloads` become
/// `Payload` events. A message seen before (same sender and id: a re-send
/// from the sender's outbox) produces no events again, only its receipt;
/// pass no `dedup` to get every message (archive queries).
pub(crate) fn handle_message(
    mut m: Message,
    ctx: &Context<'_>,
    payloads: &PayloadRegistry,
    mut dedup: Option<&mut Dedup>,
) -> Vec<(Option<Message>, Option<XmppEvent>)> {
    let mut out = Vec::new();
    let from = m.from.clone();
    let from_str = from.as_ref().map(|j| j.to_string());
    let id = m.id.as_ref().map(|i| i.0.clone());
    let dedup_id = sender_id(&m);
    let live = ctx.source == Source::Live;

    // A bounce carries our own message (body and id) back with type="error":
    // report it as a failed send, never as an incoming message.
    if m.type_ == MessageType::Error {
        if live {
            let mut e = XmppEvent::new(XmppEventKind::SendFailed);
            e.jid = from_str;
            e.id = id;
            out.push((None, Some(e)));
        }
        return out;
    }
    // Person-to-person and group messages become chat messages; headlines
    // (server notices) do not. Group messages come from `room/nick`; the
    // room's own messages (no nick) are notices, handled in `muc.rs`.
    let group = m.type_ == MessageType::Groupchat;
    if group && from.as_ref().is_none_or(|f| f.resource().is_none()) {
        return out;
    }
    let is_chat = group || matches!(m.type_, MessageType::Chat | MessageType::Normal);

    // What every event from this message carries.
    let annotate = {
        let outgoing = match &ctx.source {
            Source::Carbon(direction) => *direction == Direction::Sent,
            Source::Archive { .. } => from.as_ref().is_some_and(|f| f.to_bare() == *ctx.own),
            Source::Live => false,
        };
        let stanza_id = match &ctx.source {
            Source::Archive { id } => Some(id.clone()),
            // The room stamps group messages with its own archive id.
            _ if group => from.as_ref().and_then(|f| stanza_id_by(&m, &f.to_bare())),
            _ => stanza_id_by(&m, ctx.own),
        };
        let room = group.then(|| from.as_ref().map(|f| f.to_bare().to_string())).flatten();
        let nick = group
            .then(|| from.as_ref().and_then(|f| f.resource()).map(|r| r.as_str().to_owned()))
            .flatten();
        let real_jid = if group { crate::muc::message_real_jid(&m) } else { None };
        let origin = origin_id_of(&m);
        let to = m.to.as_ref().map(|j| j.to_string());
        let stamp = ctx.stamp_ms.or_else(|| delay_ms(&m));
        let carbon = matches!(ctx.source, Source::Carbon(_));
        move |mut e: XmppEvent| {
            e.to = to.clone();
            e.stanza_id = stanza_id.clone();
            e.origin_id = origin.clone();
            e.carbon = carbon;
            e.outgoing = outgoing;
            e.timestamp_ms = stamp;
            if group {
                e.groupchat = true;
                e.room = room.clone();
                e.nick = nick.clone();
                e.real_jid = real_jid.clone();
            }
            e
        }
    };

    // Group messages: one sender per nick in the room.
    let mut first_copy = || match (&from, &dedup_id, dedup.as_deref_mut()) {
        (Some(from), Some(id), Some(dedup)) if group => dedup.first_time_key(from.to_string(), id),
        (Some(from), Some(id), Some(dedup)) => dedup.first_time(from, id),
        _ => true,
    };

    if let Some(call) = m.payloads.iter().find(|p| p.is("call", SKYLAR_CALL)) {
        if is_chat && !group && first_copy() {
            let mut e = XmppEvent::new(XmppEventKind::CallSignal);
            e.jid = from_str;
            e.id = id;
            e.text = Some(call.text());
            out.push((None, Some(annotate(e))));
        }
        return out;
    }

    // Retractions and reactions replace any fallback body.
    match crate::edits::parse(&m) {
        Edit::Retraction { target } if is_chat => {
            if first_copy() {
                let mut e = XmppEvent::new(XmppEventKind::Retraction);
                e.jid = from_str;
                e.id = id;
                e.ref_id = Some(target);
                out.push((None, Some(annotate(e))));
            }
            return out;
        }
        Edit::Reaction { target, emojis } if is_chat => {
            if first_copy() {
                let mut e = XmppEvent::new(XmppEventKind::Reaction);
                e.jid = from_str;
                e.id = id;
                e.ref_id = Some(target);
                e.items = emojis;
                out.push((None, Some(annotate(e))));
            }
            return out;
        }
        _ => {}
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
                annotate(e)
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
        out.push((None, Some(annotate(e))));
    }
    if let Some(marker) = m
        .payloads
        .iter()
        .find(|p| p.is("displayed", CHAT_MARKERS))
    {
        let mut e = XmppEvent::new(XmppEventKind::Displayed);
        e.jid = from_str.clone();
        e.id = marker.attr("id").map(str::to_owned);
        out.push((None, Some(annotate(e))));
    }
    let receipt_requested = matches!(m.extract_payload::<ReceiptRequest>(), Ok(Some(_)));
    let chat_state = m.extract_payload::<ChatState>().ok().flatten();

    if owned_by_payload {
        // Nothing else to report.
    } else if let (true, Some((_, body))) = (is_chat, m.get_best_body_cloned(vec![])) {
        // A re-sent copy still gets its receipt: the sender may be waiting
        // for it. Copies (carbons, archive) never do: the device that got
        // the original answers.
        // No receipts in groups (each member would answer).
        let reply = match (live && receipt_requested && !group, &from, &id) {
            (true, Some(from), Some(id)) => Some(
                chat_message(from.clone()).with_payload(Received { id: id.clone() }),
            ),
            _ => None,
        };
        let event = first.then(|| {
            let mut e = XmppEvent::new(XmppEventKind::Message);
            e.jid = from_str.clone();
            e.id = id;
            e.text = Some(body.clone());
            match crate::edits::parse(&m) {
                Edit::Correction { replaces } => {
                    e.kind = XmppEventKind::Correction;
                    e.ref_id = Some(replaces);
                }
                Edit::Reply { to_id, author } => {
                    e.ref_id = Some(to_id);
                    e.ref_jid = author;
                    e.text = Some(crate::edits::strip_reply_fallback(&m, &body));
                }
                _ => {}
            }
            annotate(e)
        });
        out.push((reply, event));
    } else if let Some(state) = chat_state {
        let mut e = XmppEvent::new(XmppEventKind::ChatState);
        e.jid = from_str;
        e.text = Some(chat_state_name(state).to_owned());
        out.push((None, Some(annotate(e))));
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

    fn own() -> BareJid {
        BareJid::new("alice@localhost").unwrap()
    }

    /// A live message as alice@localhost receives it.
    fn live(m: Message, registry: &PayloadRegistry, dedup: &mut Dedup) -> Vec<(Option<Message>, Option<XmppEvent>)> {
        let own = own();
        handle_message(m, &Context::live(&own), registry, Some(dedup))
    }

    /// `handle_message` with no registered payloads and a fresh dedup.
    fn handle(m: Message) -> Vec<(Option<Message>, Option<XmppEvent>)> {
        live(m, &PayloadRegistry::default(), &mut Dedup::default())
    }

    fn copy(m: Message, source: Source, stamp_ms: Option<u64>) -> Vec<(Option<Message>, Option<XmppEvent>)> {
        let own = own();
        let ctx = Context {
            own: &own,
            source,
            stamp_ms,
        };
        let mut registry = PayloadRegistry::default();
        registry.register("urn:skylar:e2ee").unwrap();
        handle_message(m, &ctx, &registry, Some(&mut Dedup::default()))
    }

    #[test]
    fn stanza_id_only_from_our_server_and_origin_id_and_delay() {
        let m = fixture(
            "<message xmlns='jabber:client' type='chat' id='m1' from='bob@localhost/phone' to='alice@localhost'>\
               <body>hi</body>\
               <origin-id xmlns='urn:xmpp:sid:0' id='m1'/>\
               <stanza-id xmlns='urn:xmpp:sid:0' by='bob@localhost' id='FORGED'/>\
               <stanza-id xmlns='urn:xmpp:sid:0' by='alice@localhost' id='S1'/>\
               <delay xmlns='urn:xmpp:delay' from='localhost' stamp='2026-12-08T10:00:00Z'/></message>",
        );
        let e = &events(&handle(m))[0];
        assert_eq!(e.stanza_id.as_deref(), Some("S1"));
        assert_eq!(e.origin_id.as_deref(), Some("m1"));
        assert_eq!(e.timestamp_ms, Some(1_796_724_000_000));
        assert_eq!(e.to.as_deref(), Some("alice@localhost"));
        assert!(!e.carbon && !e.outgoing);
    }

    #[test]
    fn carbons_are_marked_and_never_answered() {
        // Received on another device: a receipt was requested, but that
        // device answers, not us.
        let m = from(
            outgoing_chat("m1".into(), jid("alice@localhost/laptop"), "hi".into()),
            "bob@localhost/phone",
        );
        let out = copy(m, Source::Carbon(Direction::Received), None);
        assert!(out[0].0.is_none(), "no receipt for a carbon");
        let e = out[0].1.as_ref().unwrap();
        assert_eq!(e.kind, XmppEventKind::Message);
        assert!(e.carbon && !e.outgoing);

        // Sent from another device: outgoing, with the recipient.
        let m = from(
            outgoing_chat("m2".into(), jid("bob@localhost"), "from my laptop".into()),
            "alice@localhost/laptop",
        );
        let e = events(&copy(m, Source::Carbon(Direction::Sent), Some(5)))[0].clone();
        assert!(e.carbon && e.outgoing);
        assert_eq!(e.to.as_deref(), Some("bob@localhost"));
        assert_eq!(e.timestamp_ms, Some(5));

        // A custom payload (the encrypted envelope) in a sent carbon.
        let p = crate::payload::parse_payload("<env xmlns='urn:skylar:e2ee'>x</env>").unwrap();
        let m = from(
            payload_message(
                "p1".into(),
                jid("bob@localhost"),
                p,
                &PayloadOptions { store_hint: crate::payload::StoreHint::Store, ..PayloadOptions::default() },
            ),
            "alice@localhost/laptop",
        );
        let e = events(&copy(m, Source::Carbon(Direction::Sent), None))[0].clone();
        assert_eq!(e.kind, XmppEventKind::Payload);
        assert!(e.carbon && e.outgoing);
        assert_eq!(e.origin_id.as_deref(), Some("p1"));

        // Bounces of other devices' messages are not ours to report.
        let mut m = from(outgoing_chat("m3".into(), jid("bob@localhost"), "x".into()), "bob@localhost");
        m.type_ = MessageType::Error;
        assert!(copy(m, Source::Carbon(Direction::Received), None).is_empty());
    }

    #[test]
    fn archived_messages_carry_the_archive_id_and_direction() {
        let mine = from(outgoing_chat("m1".into(), jid("bob@localhost"), "old".into()), "alice@localhost/desk");
        let out = copy(mine, Source::Archive { id: "A1".into() }, Some(7));
        assert!(out[0].0.is_none(), "no receipts for history");
        let e = out[0].1.as_ref().unwrap();
        assert_eq!(e.stanza_id.as_deref(), Some("A1"));
        assert!(e.outgoing && !e.carbon);
        assert_eq!(e.timestamp_ms, Some(7));
        let theirs = from(outgoing_chat("m2".into(), jid("alice@localhost"), "older".into()), "bob@localhost/phone");
        let e = events(&copy(theirs, Source::Archive { id: "A2".into() }, None))[0].clone();
        assert!(!e.outgoing);
    }

    #[test]
    fn corrections_replies_retractions_and_reactions_become_events() {
        let c = crate::edits::correction("c1".into(), jid("alice@localhost"), "m1", "fixed".into());
        let out = handle(from(c, "bob@localhost/phone"));
        assert!(out[0].0.is_some(), "a correction is acknowledged like a message");
        let e = out[0].1.as_ref().unwrap();
        assert_eq!(e.kind, XmppEventKind::Correction);
        assert_eq!(e.ref_id.as_deref(), Some("m1"));
        assert_eq!(e.text.as_deref(), Some("fixed"));
        assert_eq!(e.id.as_deref(), Some("c1"));

        let r = crate::edits::reply("y1".into(), jid("alice@localhost"), "sure".into(), "m1", None);
        let e = events(&handle(from(r, "bob@localhost/phone")))[0].clone();
        assert_eq!(e.kind, XmppEventKind::Message);
        assert_eq!(e.ref_id.as_deref(), Some("m1"));
        assert_eq!(e.text.as_deref(), Some("sure"));

        let x = crate::edits::retraction("r1".into(), jid("alice@localhost"), "m1");
        let out = handle(from(x, "bob@localhost/phone"));
        assert_eq!(out.len(), 1, "the fallback body is not a message");
        let e = out[0].1.as_ref().unwrap();
        assert_eq!(e.kind, XmppEventKind::Retraction);
        assert_eq!(e.ref_id.as_deref(), Some("m1"));

        let emojis = vec!["👍".to_string()];
        let rx = crate::edits::reaction("x1".into(), jid("alice@localhost"), "m1", &emojis);
        let e = events(&handle(from(rx, "bob@localhost/phone")))[0].clone();
        assert_eq!(e.kind, XmppEventKind::Reaction);
        assert_eq!(e.ref_id.as_deref(), Some("m1"));
        assert_eq!(e.items, emojis);
    }

    /// Parses a stanza fixture as it arrives from the server.
    fn fixture(xml: &str) -> Message {
        let el: Element = xml.parse().unwrap();
        Message::try_from(el).unwrap()
    }

    #[test]
    fn group_messages_carry_room_nick_and_the_room_stanza_id() {
        let m = fixture(
            "<message xmlns='jabber:client' type='groupchat' id='g1' from='team@conference.localhost/bob' to='alice@localhost/desk'>\
               <body>hi all</body><request xmlns='urn:xmpp:receipts'/>\
               <origin-id xmlns='urn:xmpp:sid:0' id='g1'/>\
               <stanza-id xmlns='urn:xmpp:sid:0' by='alice@localhost' id='FORGED'/>\
               <stanza-id xmlns='urn:xmpp:sid:0' by='team@conference.localhost' id='R1'/></message>",
        );
        let out = handle(m.clone());
        assert!(out[0].0.is_none(), "no receipts in groups");
        let e = out[0].1.as_ref().unwrap();
        assert_eq!(e.kind, XmppEventKind::Message);
        assert!(e.groupchat);
        assert_eq!(e.room.as_deref(), Some("team@conference.localhost"));
        assert_eq!(e.nick.as_deref(), Some("bob"));
        assert_eq!(e.stanza_id.as_deref(), Some("R1"));
        assert_eq!(e.origin_id.as_deref(), Some("g1"));
        assert!(e.real_jid.is_none(), "filled from the occupant list by the worker");

        // Same origin id from another nick is another message.
        let mut dedup = Dedup::default();
        let registry = PayloadRegistry::default();
        assert_eq!(events(&live(m.clone(), &registry, &mut dedup)).len(), 1);
        assert!(events(&live(m, &registry, &mut dedup)).is_empty(), "a repeat");
        let other = fixture(
            "<message xmlns='jabber:client' type='groupchat' id='g1' from='team@conference.localhost/carol'><body>me too</body></message>",
        );
        assert_eq!(events(&live(other, &registry, &mut dedup)).len(), 1);

        // Room messages without a nick are not chat messages.
        let notice = fixture(
            "<message xmlns='jabber:client' type='groupchat' from='team@conference.localhost'><body>This room is not anonymous</body></message>",
        );
        assert!(handle(notice).is_empty());

        // An archived group message may carry the sender's real JID.
        let archived = fixture(
            "<message xmlns='jabber:client' type='groupchat' id='g2' from='team@conference.localhost/bob'>\
               <body>old</body><x xmlns='http://jabber.org/protocol/muc#user'><item jid='bob@localhost/phone' affiliation='member' role='participant'/></x></message>",
        );
        let e = events(&copy(archived, Source::Archive { id: "R0".into() }, Some(1)))[0].clone();
        assert_eq!(e.real_jid.as_deref(), Some("bob@localhost"));
        assert_eq!(e.stanza_id.as_deref(), Some("R0"));
        assert!(!e.outgoing, "decided by the worker from the room state");

        // An encrypted envelope to the room.
        let mut registry = PayloadRegistry::default();
        registry.register("urn:skylar:e2ee").unwrap();
        let env = fixture(
            "<message xmlns='jabber:client' type='groupchat' id='g3' from='team@conference.localhost/bob'>\
               <skylar-enc xmlns='urn:skylar:e2ee'>x</skylar-enc><body>This message is end-to-end encrypted.</body></message>",
        );
        let e = events(&live(env, &registry, &mut Dedup::default()));
        assert_eq!(e.len(), 1);
        assert_eq!(e[0].kind, XmppEventKind::Payload);
        assert!(e[0].groupchat);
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
        let events = events(&live(m, &registry, &mut Dedup::default()));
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
        let events = events(&live(from(m, "alice@localhost/desk"), &registry, &mut Dedup::default()));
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
        let out = live(from(m.clone(), "alice@localhost/desk"), &registry, &mut Dedup::default());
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
        let first = live(m(), &registry, &mut dedup);
        assert_eq!(events(&first).len(), 1);
        // The same message again (from another resource of the same account).
        let mut again = m();
        again.from = Some(jid("alice@localhost/phone"));
        let second = live(again, &registry, &mut dedup);
        assert!(events(&second).is_empty(), "no second message event");
        assert!(second[0].0.is_some(), "receipt sent again");
        // Another sender may reuse the id.
        let other = from(outgoing_chat("m7".into(), jid("bob@localhost"), "x".into()), "carol@localhost/a");
        assert_eq!(events(&live(other, &registry, &mut dedup)).len(), 1);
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
            assert_eq!(events(&live(from(m, "bob@localhost/phone"), &registry, &mut dedup)).len(), 1);
        }
    }
}
