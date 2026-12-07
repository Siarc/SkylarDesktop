//! Incoming and outgoing chat message stanzas.

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::receipts::{Received, Request as ReceiptRequest};

use crate::{XmppEvent, XmppEventKind};

pub(crate) const CHAT_MARKERS: &str = "urn:xmpp:chat-markers:0";

/// Skylar call signals: `<call xmlns="urn:skylar:call:0">payload</call>` in a
/// chat message without a body, so other XMPP clients show nothing. The
/// payload is the app's (JSON today); this crate only carries it.
pub(crate) const SKYLAR_CALL: &str = "urn:skylar:call:0";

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
    message.id = Some(Id(id));
    message
        .payloads
        .push(Element::builder("markable", CHAT_MARKERS).build());
    message
}

/// A call signal carrying `payload`.
pub(crate) fn call_signal(id: String, to: Jid, payload: String) -> Message {
    let mut message = chat_message(to);
    message.id = Some(Id(id));
    message
        .payloads
        .push(Element::builder("call", SKYLAR_CALL).append(payload).build());
    message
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

/// Turns an incoming message into app events, plus any automatic reply
/// (a delivery receipt).
pub(crate) fn handle_message(mut m: Message) -> Vec<(Option<Message>, Option<XmppEvent>)> {
    let mut out = Vec::new();
    let from = m.from.clone();
    let from_str = from.as_ref().map(|j| j.to_string());
    let id = m.id.as_ref().map(|i| i.0.clone());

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

    if let Some(call) = m.payloads.iter().find(|p| p.is("call", SKYLAR_CALL)) {
        if is_chat {
            let mut e = XmppEvent::new(XmppEventKind::CallSignal);
            e.jid = from_str;
            e.id = id;
            e.text = Some(call.text());
            out.push((None, Some(e)));
        }
        return out;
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

    if let (true, Some((_, body))) = (is_chat, m.get_best_body_cloned(vec![])) {
        let reply = match (receipt_requested, &from, &id) {
            (true, Some(from), Some(id)) => Some(
                chat_message(from.clone()).with_payload(Received { id: id.clone() }),
            ),
            _ => None,
        };
        let mut e = XmppEvent::new(XmppEventKind::Message);
        e.jid = from_str.clone();
        e.id = id;
        e.text = Some(body);
        out.push((reply, Some(e)));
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

    #[test]
    fn chat_message_becomes_event_and_receipt_reply() {
        let incoming = from(
            outgoing_chat("m1".into(), jid("bob@localhost"), "hello".into()),
            "alice@localhost/desk",
        );
        let out = handle_message(incoming);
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
    fn no_receipt_without_request() {
        let mut m = chat_message(jid("bob@localhost")).with_body(Lang(String::new()), "x".into());
        m.id = Some(Id("m2".into()));
        let out = handle_message(from(m, "alice@localhost/desk"));
        assert!(out[0].0.is_none());
    }

    #[test]
    fn bounce_is_a_failed_send_not_a_message() {
        let mut m = outgoing_chat("m3".into(), jid("bob@localhost"), "lost".into());
        m.type_ = MessageType::Error;
        let out = handle_message(from(m, "bob@localhost"));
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
        assert!(handle_message(from(m, "localhost")).is_empty());
    }

    #[test]
    fn receipt_becomes_delivered() {
        let m = chat_message(jid("alice@localhost")).with_payload(Received { id: "m4".into() });
        let events = events(&handle_message(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Delivered);
        assert_eq!(events[0].id.as_deref(), Some("m4"));
        assert_eq!(events[0].jid.as_deref(), Some("bob@localhost/phone"));
    }

    #[test]
    fn marker_becomes_displayed() {
        let m = displayed_marker(jid("alice@localhost"), "m5".into());
        let events = events(&handle_message(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Displayed);
        assert_eq!(events[0].id.as_deref(), Some("m5"));
    }

    #[test]
    fn bare_chat_state_becomes_typing_event() {
        let m = chat_message(jid("alice@localhost")).with_payload(ChatState::Composing);
        let events = events(&handle_message(from(m, "bob@localhost/phone")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::ChatState);
        assert_eq!(events[0].text.as_deref(), Some("composing"));
    }

    #[test]
    fn call_signal_round_trips_its_payload() {
        let payload = r#"{"t":"call_inv","room":"call-ab","video":true,"at":1}"#;
        let m = call_signal("c1".into(), jid("bob@localhost"), payload.into());
        assert!(m.bodies.is_empty(), "no body: other clients show nothing");
        let out = handle_message(from(m, "alice@localhost/desk"));
        let events = events(&out);
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::CallSignal);
        assert_eq!(events[0].jid.as_deref(), Some("alice@localhost/desk"));
        assert_eq!(events[0].id.as_deref(), Some("c1"));
        assert_eq!(events[0].text.as_deref(), Some(payload));
        assert!(out[0].0.is_none(), "no receipt for a call signal");
    }

    #[test]
    fn call_signal_in_a_headline_is_ignored() {
        let mut m = call_signal("c2".into(), jid("bob@localhost"), "{}".into());
        m.type_ = MessageType::Headline;
        assert!(handle_message(from(m, "localhost")).is_empty());
    }

    #[test]
    fn chat_state_inside_a_message_is_not_a_separate_event() {
        // outgoing_chat carries <active/>; only the message event comes out.
        let m = outgoing_chat("m6".into(), jid("bob@localhost"), "hi".into());
        let events = events(&handle_message(from(m, "alice@localhost/desk")));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].kind, XmppEventKind::Message);
    }
}
