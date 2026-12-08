//! Generic custom payloads: one namespaced child element in a body-less chat
//! message, e.g. the Skylar encrypted envelope (`urn:skylar:e2ee`) or call
//! signals (`urn:skylar:call:0`). The app hands the element over as an XML
//! string; the core validates it, sends it, and on the receiving side turns
//! children in registered namespaces into `Payload` events.

use std::collections::BTreeSet;

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::message::{Id, Message, MessageType};

/// XEP-0334 namespace.
pub(crate) const HINTS: &str = "urn:xmpp:hints";

/// Largest payload accepted, serialised. ejabberd's default stanza limit is
/// 64 KiB on c2s; this leaves room for the stanza around it.
pub const MAX_PAYLOAD_BYTES: usize = 60_000;

/// Namespaces the core produces or interprets itself. A custom payload may
/// not use them, so the generic path cannot forge receipts, markers, typing,
/// stanza ids or stream-level elements.
const RESERVED: &[&str] = &[
    "",
    "jabber:client",
    "jabber:server",
    "http://etherx.jabber.org/streams",
    "urn:ietf:params:xml:ns:xmpp-stanzas",
    "urn:ietf:params:xml:ns:xmpp-streams",
    "urn:xmpp:receipts",
    "urn:xmpp:chat-markers:0",
    "http://jabber.org/protocol/chatstates",
    HINTS,
    "urn:xmpp:sid:0",
    "urn:xmpp:carbons:2",
    "urn:xmpp:forward:0",
    "urn:xmpp:mam:2",
    "urn:xmpp:delay",
    // Message features the core interprets (edits.rs).
    "urn:xmpp:message-correct:0",
    "urn:xmpp:message-retract:1",
    "urn:xmpp:reply:0",
    "urn:xmpp:reactions:0",
    "urn:xmpp:fallback:0",
];

/// XEP-0334 message processing hint for a payload message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum StoreHint {
    /// No hint: the server applies its own rules (ejabberd stores chat
    /// messages offline and in the archive).
    #[default]
    None,
    /// `<store/>`: store it even though it has no body (offline storage and
    /// archive). Use for payloads that must reach an offline recipient, such
    /// as the encrypted envelope.
    Store,
    /// `<no-store/>`: never store; delivered only to online resources.
    NoStore,
    /// `<no-permanent-store/>`: offline delivery is fine, but keep it out of
    /// the archive (MAM).
    NoPermanentStore,
}

impl StoreHint {
    fn element(self) -> Option<Element> {
        let name = match self {
            StoreHint::None => return None,
            StoreHint::Store => "store",
            StoreHint::NoStore => "no-store",
            StoreHint::NoPermanentStore => "no-permanent-store",
        };
        Some(Element::builder(name, HINTS).build())
    }
}

/// How to send a custom payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PayloadOptions {
    pub store_hint: StoreHint,
    /// Keep the message in the outbox until the server acknowledges it, and
    /// re-send it after a fresh session or an app restart. Off for
    /// time-critical signals that are useless when late.
    pub outbox: bool,
}

impl Default for PayloadOptions {
    fn default() -> Self {
        Self {
            store_hint: StoreHint::None,
            outbox: true,
        }
    }
}

/// Checks a namespace an app wants to send or receive.
pub(crate) fn check_namespace(ns: &str) -> Result<(), String> {
    if RESERVED.contains(&ns) {
        return Err(if ns.is_empty() {
            "the payload needs an xmlns".into()
        } else {
            format!("namespace {ns} is reserved for the XMPP core")
        });
    }
    if ns.len() > 256 || ns.chars().any(char::is_whitespace) {
        return Err(format!("invalid namespace: {ns:?}"));
    }
    Ok(())
}

/// Parses and validates the app's payload XML: exactly one element, in a
/// non-reserved namespace, no larger than [`MAX_PAYLOAD_BYTES`].
pub(crate) fn parse_payload(xml: &str) -> Result<Element, String> {
    if xml.len() > MAX_PAYLOAD_BYTES {
        return Err(format!("payload is {} bytes; the limit is {MAX_PAYLOAD_BYTES}", xml.len()));
    }
    // minidom stops after the first root element, so parse inside a wrapper
    // to see everything the string holds.
    const WRAPPER: &str = "urn:skylar:payload-wrapper";
    let wrapped: Element = format!("<w xmlns='{WRAPPER}'>{}</w>", xml.trim())
        .parse()
        .map_err(|e| format!("payload is not well-formed XML: {e}"))?;
    if wrapped.texts().any(|t| !t.trim().is_empty()) || wrapped.children().count() != 1 {
        return Err("the payload must be exactly one XML element".into());
    }
    let element = wrapped.children().next().expect("one child").clone();
    if element.ns() == WRAPPER {
        return Err("the payload needs an xmlns".into());
    }
    check_namespace(&element.ns())?;
    let size = String::from(&element).len();
    if size > MAX_PAYLOAD_BYTES {
        return Err(format!("payload is {size} bytes; the limit is {MAX_PAYLOAD_BYTES}"));
    }
    Ok(element)
}

/// A body-less chat message carrying `payload`. Its XEP-0359 origin id
/// equals the message id, so a re-sent copy can be recognised.
pub(crate) fn payload_message(id: String, to: Jid, payload: Element, hint: StoreHint) -> Message {
    let mut message = Message::new_with_type(MessageType::Chat, Some(to));
    message.id = Some(Id(id.clone()));
    message.payloads.push(payload);
    if let Some(hint) = hint.element() {
        message.payloads.push(hint);
    }
    message.payloads.push(crate::message::origin_id(&id));
    message
}

/// The namespaces the app wants as `Payload` events.
#[derive(Debug, Default, Clone)]
pub(crate) struct PayloadRegistry {
    namespaces: BTreeSet<String>,
}

impl PayloadRegistry {
    pub(crate) fn register(&mut self, ns: &str) -> Result<(), String> {
        check_namespace(ns)?;
        self.namespaces.insert(ns.to_owned());
        Ok(())
    }

    pub(crate) fn unregister(&mut self, ns: &str) {
        self.namespaces.remove(ns);
    }

    pub(crate) fn contains(&self, ns: &str) -> bool {
        self.namespaces.contains(ns)
    }

    pub(crate) fn namespaces(&self) -> impl Iterator<Item = &str> + Clone {
        self.namespaces.iter().map(String::as_str)
    }

    /// The children of `message` in registered namespaces.
    pub(crate) fn matches<'a>(&'a self, message: &'a Message) -> impl Iterator<Item = &'a Element> + 'a {
        message.payloads.iter().filter(|p| self.contains(&p.ns()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_namespaced_element() {
        let el = parse_payload(r#"<env xmlns="urn:skylar:e2ee" v="2"><ct>AAEC</ct></env>"#).unwrap();
        assert_eq!(el.name(), "env");
        assert_eq!(el.ns(), "urn:skylar:e2ee");
        assert_eq!(el.attr("v"), Some("2"));
    }

    #[test]
    fn rejects_bad_payloads() {
        assert!(parse_payload("not xml").unwrap_err().contains("exactly one"));
        assert!(parse_payload("<a").unwrap_err().contains("well-formed"));
        assert!(parse_payload("<a xmlns='urn:x'><b></a>").is_err());
        assert!(parse_payload("<a xmlns='urn:x'/><b xmlns='urn:x'/>").is_err(), "one element only");
        assert!(parse_payload("<body xmlns='jabber:client'>hi</body>").unwrap_err().contains("reserved"));
        assert!(parse_payload("<received xmlns='urn:xmpp:receipts' id='x'/>").unwrap_err().contains("reserved"));
        let big = format!("<a xmlns='urn:x'>{}</a>", "x".repeat(MAX_PAYLOAD_BYTES));
        assert!(parse_payload(&big).unwrap_err().contains("limit"));
    }

    #[test]
    fn element_without_namespace_is_rejected() {
        // minidom refuses elements without xmlns, or they land in "".
        assert!(parse_payload("<a/>").is_err());
    }

    #[test]
    fn message_carries_payload_hint_and_origin_id() {
        let payload = parse_payload(r#"<env xmlns="urn:skylar:e2ee">x</env>"#).unwrap();
        let m = payload_message("m1".into(), Jid::new("bob@localhost").unwrap(), payload, StoreHint::Store);
        assert_eq!(m.type_, MessageType::Chat);
        assert!(m.bodies.is_empty());
        assert_eq!(m.id.as_ref().unwrap().0, "m1");
        assert!(m.payloads.iter().any(|p| p.is("env", "urn:skylar:e2ee")));
        assert!(m.payloads.iter().any(|p| p.is("store", HINTS)));
        let origin = m.payloads.iter().find(|p| p.is("origin-id", "urn:xmpp:sid:0")).unwrap();
        assert_eq!(origin.attr("id"), Some("m1"));

        let payload = parse_payload(r#"<env xmlns="urn:skylar:e2ee">x</env>"#).unwrap();
        let m = payload_message("m2".into(), Jid::new("bob@localhost/phone").unwrap(), payload, StoreHint::None);
        assert!(!m.payloads.iter().any(|p| p.ns() == HINTS));
        assert_eq!(m.to.unwrap().to_string(), "bob@localhost/phone");
    }

    #[test]
    fn every_hint_has_its_element() {
        for (hint, name) in [
            (StoreHint::Store, "store"),
            (StoreHint::NoStore, "no-store"),
            (StoreHint::NoPermanentStore, "no-permanent-store"),
        ] {
            assert!(hint.element().unwrap().is(name, HINTS));
        }
        assert!(StoreHint::None.element().is_none());
    }

    #[test]
    fn registry_matches_registered_namespaces_only() {
        let mut r = PayloadRegistry::default();
        r.register("urn:skylar:e2ee").unwrap();
        assert!(r.register("urn:xmpp:receipts").is_err());
        assert!(r.register("").is_err());
        assert!(r.register("has space").is_err());

        let mut m = Message::new_with_type(MessageType::Chat, None);
        m.payloads.push(Element::builder("env", "urn:skylar:e2ee").build());
        m.payloads.push(Element::builder("other", "urn:unregistered").build());
        let found: Vec<_> = r.matches(&m).map(|e| e.name().to_owned()).collect();
        assert_eq!(found, ["env"]);
        r.unregister("urn:skylar:e2ee");
        assert_eq!(r.matches(&m).count(), 0);
    }
}
