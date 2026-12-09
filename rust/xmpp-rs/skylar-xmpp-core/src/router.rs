//! Incoming IQ requests and the feature modules that answer them.
//!
//! RFC 6120 §8.2.3 requires an answer to every `get` and `set`. The router
//! asks each [`Feature`] in turn; disco#info (XEP-0030, including our
//! XEP-0115 caps node) is answered by the router itself from everything the
//! features declare, and anything nobody handles gets `service-unavailable`.
//! Modules (roster, blocking, carbons...) plug in by implementing
//! [`Feature`] and being listed in [`default_router`]; they do not touch the
//! loop. A feature can also make IQ requests of its own (fetch the roster,
//! enable carbons) and gets their replies back through
//! [`Feature::on_reply`].

use std::collections::BTreeSet;

use base64::Engine;
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::caps::{compute_disco, hash_caps, Caps};
use tokio_xmpp::parsers::disco::{DiscoInfoQuery, DiscoInfoResult, Identity};
use tokio_xmpp::parsers::hashes::Algo;
use tokio_xmpp::parsers::iq::Iq;
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::ping::Ping;
use tokio_xmpp::parsers::stanza_error::{DefinedCondition, ErrorType, StanzaError};
use tokio_xmpp::Stanza;

use crate::iq::{IqKind, IqResult};
use crate::XmppEvent;

/// Identity in disco#info replies.
pub(crate) const IDENTITY_CATEGORY: &str = "client";
pub(crate) const IDENTITY_TYPE: &str = "pc";
pub(crate) const IDENTITY_NAME: &str = "Skylar";
/// XEP-0115 node: identifies the Skylar client software.
pub(crate) const CAPS_NODE: &str = "urn:skylar:client";

/// An IQ request a feature wants sent; its reply comes back through
/// [`Feature::on_reply`] with the same `tag`.
pub(crate) struct Request {
    pub to: Option<Jid>,
    pub kind: IqKind,
    pub payload: Element,
    pub tag: u32,
    /// Index of the feature that asked (set by the router).
    pub feature: usize,
}

/// Stanzas to send, IQ requests to make and events to emit, collected from
/// a feature.
#[derive(Default)]
pub(crate) struct Effects {
    pub stanzas: Vec<Stanza>,
    pub events: Vec<XmppEvent>,
    pub requests: Vec<Request>,
}

impl Effects {
    pub(crate) fn request(&mut self, to: Option<Jid>, kind: IqKind, payload: Element, tag: u32) {
        self.requests.push(Request {
            to,
            kind,
            payload,
            tag,
            feature: usize::MAX,
        });
    }
}

/// An incoming `get` or `set`.
pub(crate) struct IqRequest<'a> {
    #[allow(dead_code)]
    pub from: Option<&'a Jid>,
    /// The request comes from our own account (no `from`, or our bare JID):
    /// the only source allowed for roster and blocking pushes (RFC 6121
    /// §2.1.6, XEP-0191 §3.4).
    pub from_account: bool,
    pub kind: IqKind,
    pub payload: &'a Element,
}

/// The session came online.
#[derive(Debug, Clone, Copy, Default)]
pub(crate) struct OnlineInfo {
    /// Resumed (XEP-0198) rather than fresh.
    pub resumed: bool,
    /// The server announced roster versioning (RFC 6121 §2.6).
    pub roster_versioning: bool,
}

/// A result payload, or an error (boxed: `StanzaError` is large).
pub(crate) type IqAnswer = Result<Option<Element>, Box<StanzaError>>;

/// A protocol module.
pub(crate) trait Feature: Send {
    /// disco#info `var`s this module supports.
    fn disco_features(&self) -> &[&'static str] {
        &[]
    }

    /// Answers an incoming request it understands: `Some(Ok(payload))` for a
    /// result, `Some(Err(error))` for an error, `None` if not its business.
    fn handle_iq(&mut self, _request: &IqRequest<'_>, _fx: &mut Effects) -> Option<IqAnswer> {
        None
    }

    /// The session came online: fresh, or resumed after XEP-0198 resumption
    /// (redo roster, carbons, joins... only when fresh).
    fn on_online(&mut self, _info: OnlineInfo, _fx: &mut Effects) {}

    /// The reply to a [`Request`] this feature made.
    fn on_reply(&mut self, _tag: u32, _result: IqResult, _fx: &mut Effects) {}
}

/// XEP-0199: answers pings from the server or contacts.
pub(crate) struct PingFeature;

impl Feature for PingFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[ns::PING]
    }

    fn handle_iq(&mut self, request: &IqRequest<'_>, _fx: &mut Effects) -> Option<IqAnswer> {
        (request.kind == IqKind::Get && request.payload.is("ping", ns::PING)).then_some(Ok(None))
    }
}

/// Message features implemented in `message.rs` and `edits.rs`, and
/// presence features in `presence.rs`; listed for disco only.
pub(crate) struct ChatFeature;

impl Feature for ChatFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[
            ns::RECEIPTS,
            crate::message::CHAT_MARKERS,
            ns::CHATSTATES,
            ns::SID,
            ns::CAPS,
            ns::VCARD_UPDATE,
            ns::MESSAGE_CORRECT,
            crate::edits::RETRACT,
            crate::edits::REPLY,
            ns::REACTIONS,
            crate::edits::FALLBACK,
        ]
    }
}

pub(crate) struct Router {
    features: Vec<Box<dyn Feature>>,
}

fn error(condition: DefinedCondition, kind: ErrorType, text: &str) -> Box<StanzaError> {
    Box::new(StanzaError::new(kind, condition, "en", text))
}

/// No `from`, or our own bare JID.
pub(crate) fn is_from_account(from: Option<&Jid>, own: &BareJid) -> bool {
    match from {
        None => true,
        Some(from) => from.resource().is_none() && from.to_bare() == *own,
    }
}

impl Router {
    pub(crate) fn new(features: Vec<Box<dyn Feature>>) -> Self {
        Self { features }
    }

    /// Every feature we support, plus `extra` (registered payload
    /// namespaces).
    pub(crate) fn disco_info<'a>(&self, extra: impl Iterator<Item = &'a str>) -> DiscoInfoResult {
        let mut features: BTreeSet<String> = [ns::DISCO_INFO.to_owned()].into();
        for f in &self.features {
            features.extend(f.disco_features().iter().map(|s| (*s).to_owned()));
        }
        features.extend(extra.map(str::to_owned));
        DiscoInfoResult {
            node: None,
            identities: vec![Identity::new(IDENTITY_CATEGORY, IDENTITY_TYPE, "en", IDENTITY_NAME)],
            features,
            extensions: vec![],
        }
    }

    /// XEP-0115 caps for our presence: the SHA-1 of our disco#info.
    pub(crate) fn caps<'a>(&self, extra: impl Iterator<Item = &'a str>) -> Caps {
        let info = self.disco_info(extra);
        let hash = hash_caps(&compute_disco(&info), Algo::Sha_1).expect("SHA-1 is supported");
        Caps::new(CAPS_NODE, hash)
    }

    fn answer<'a>(
        &mut self,
        request: &IqRequest<'_>,
        extra: impl Iterator<Item = &'a str> + Clone,
        fx: &mut Effects,
    ) -> IqAnswer {
        if request.payload.is("query", ns::DISCO_INFO) {
            if request.kind != IqKind::Get {
                return Err(error(DefinedCondition::BadRequest, ErrorType::Modify, "disco#info is get only"));
            }
            return match DiscoInfoQuery::try_from(request.payload.clone()) {
                Ok(DiscoInfoQuery { node: None }) => Ok(Some(self.disco_info(extra).into())),
                // XEP-0115 §6.2: the node of our current caps hash.
                Ok(DiscoInfoQuery { node: Some(node) }) => {
                    let caps = self.caps(extra.clone());
                    let ours = format!(
                        "{CAPS_NODE}#{}",
                        base64::engine::general_purpose::STANDARD.encode(&caps.ver)
                    );
                    if node == ours {
                        let mut info = self.disco_info(extra);
                        info.node = Some(node);
                        Ok(Some(info.into()))
                    } else {
                        Err(error(DefinedCondition::ItemNotFound, ErrorType::Cancel, "unknown node"))
                    }
                }
                Err(_) => Err(error(DefinedCondition::BadRequest, ErrorType::Modify, "bad disco#info query")),
            };
        }
        for f in &mut self.features {
            if let Some(answer) = f.handle_iq(request, fx) {
                return answer;
            }
        }
        // RFC 6120 §8.4: a namespace we do not understand.
        Err(error(
            DefinedCondition::ServiceUnavailable,
            ErrorType::Cancel,
            "not supported by this client",
        ))
    }

    /// The reply to an incoming request (or `None` for a `result`/`error`,
    /// which are never answered), plus what the features want done.
    pub(crate) fn handle<'a>(
        &mut self,
        iq: &Iq,
        own: &BareJid,
        extra: impl Iterator<Item = &'a str> + Clone,
    ) -> Option<(Iq, Effects)> {
        let (from, id, kind, payload) = match iq {
            Iq::Get { from, id, payload, .. } => (from, id, IqKind::Get, payload),
            Iq::Set { from, id, payload, .. } => (from, id, IqKind::Set, payload),
            Iq::Result { .. } | Iq::Error { .. } => return None,
        };
        let request = IqRequest {
            from: from.as_ref(),
            from_account: is_from_account(from.as_ref(), own),
            kind,
            payload,
        };
        let mut fx = Effects::default();
        let reply = match self.answer(&request, extra, &mut fx) {
            Ok(payload) => Iq::Result {
                from: None,
                to: from.clone(),
                id: id.clone(),
                payload,
            },
            Err(error) => Iq::Error {
                from: None,
                to: from.clone(),
                id: id.clone(),
                error: *error,
                payload: None,
            },
        };
        Some((reply, fx))
    }

    pub(crate) fn on_online(&mut self, info: OnlineInfo) -> Effects {
        let mut fx = Effects::default();
        for (i, f) in self.features.iter_mut().enumerate() {
            let before = fx.requests.len();
            f.on_online(info, &mut fx);
            for r in &mut fx.requests[before..] {
                r.feature = i;
            }
        }
        fx
    }

    /// Hands a reply to the feature that made the request.
    pub(crate) fn on_reply(&mut self, feature: usize, tag: u32, result: IqResult) -> Effects {
        let mut fx = Effects::default();
        if let Some(f) = self.features.get_mut(feature) {
            f.on_reply(tag, result, &mut fx);
            for r in &mut fx.requests {
                r.feature = feature;
            }
        }
        fx
    }
}

/// The standard set of modules.
pub(crate) fn default_router(shared: std::sync::Arc<crate::worker::Shared>) -> Router {
    Router::new(vec![
        Box::new(PingFeature),
        Box::new(ChatFeature),
        Box::new(crate::roster::RosterFeature::new(shared.clone())),
        Box::new(crate::blocking::BlockingFeature),
        Box::new(crate::carbons::CarbonsFeature),
        Box::new(crate::muc::MucFeature::new(shared.clone())),
        Box::new(crate::bookmarks::BookmarksFeature),
    ])
}

/// A ping request element (for our own pings to the server).
pub(crate) fn ping_payload() -> Element {
    Ping.into()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    /// Parses an IQ fixture as it arrives from the server.
    fn iq(xml: &str) -> Iq {
        let el: Element = xml.parse().unwrap();
        Iq::try_from(el).unwrap()
    }

    fn own() -> BareJid {
        BareJid::new("alice@localhost").unwrap()
    }

    fn router() -> Router {
        default_router(Arc::new(crate::worker::Shared::default()))
    }

    fn reply_xml(router: &mut Router, xml: &str) -> Element {
        let (reply, _) = router
            .handle(&iq(xml), &own(), ["urn:skylar:e2ee"].into_iter())
            .expect("a reply");
        Element::from(reply)
    }

    #[test]
    fn answers_server_ping() {
        let mut r = router();
        let reply = reply_xml(
            &mut r,
            "<iq xmlns='jabber:client' type='get' id='s2c1' from='localhost' to='alice@localhost/desk'>\
               <ping xmlns='urn:xmpp:ping'/></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(reply.attr("id"), Some("s2c1"));
        assert_eq!(reply.attr("to"), Some("localhost"));
        assert_eq!(reply.children().count(), 0);
    }

    #[test]
    fn ping_without_from_is_answered_without_to() {
        let mut r = router();
        let reply = reply_xml(&mut r, "<iq xmlns='jabber:client' type='get' id='p'><ping xmlns='urn:xmpp:ping'/></iq>");
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(reply.attr("to"), None);
    }

    #[test]
    fn answers_disco_info_with_identity_and_features() {
        let mut r = router();
        let reply = reply_xml(
            &mut r,
            "<iq xmlns='jabber:client' type='get' id='d1' from='bob@localhost/phone'>\
               <query xmlns='http://jabber.org/protocol/disco#info'/></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(reply.attr("to"), Some("bob@localhost/phone"));
        let info = DiscoInfoResult::try_from(reply.get_child("query", ns::DISCO_INFO).unwrap().clone()).unwrap();
        assert_eq!(info.identities.len(), 1);
        assert_eq!(info.identities[0].category, "client");
        assert_eq!(info.identities[0].type_, "pc");
        for feature in [
            ns::DISCO_INFO,
            ns::PING,
            ns::RECEIPTS,
            "urn:xmpp:chat-markers:0",
            ns::CHATSTATES,
            ns::SID,
            ns::CARBONS,
            ns::CAPS,
            ns::MESSAGE_CORRECT,
            "urn:xmpp:message-retract:1",
            "urn:xmpp:reply:0",
            ns::REACTIONS,
            "urn:skylar:e2ee",
        ] {
            assert!(info.features.contains(feature), "missing {feature}");
        }
        assert!(!info.features.contains(ns::MAM), "only what a client answers");
    }

    #[test]
    fn answers_disco_info_on_our_caps_node() {
        let mut r = router();
        let caps = r.caps(["urn:skylar:e2ee"].into_iter());
        let node = format!("{CAPS_NODE}#{}", base64::engine::general_purpose::STANDARD.encode(&caps.ver));
        let reply = reply_xml(
            &mut r,
            &format!(
                "<iq xmlns='jabber:client' type='get' id='c1' from='bob@localhost/phone'>\
                   <query xmlns='http://jabber.org/protocol/disco#info' node='{node}'/></iq>"
            ),
        );
        assert_eq!(reply.attr("type"), Some("result"));
        let info = DiscoInfoResult::try_from(reply.get_child("query", ns::DISCO_INFO).unwrap().clone()).unwrap();
        assert_eq!(info.node.as_deref(), Some(node.as_str()));
        // The hash is the XEP-0115 hash of exactly this answer.
        let mut plain = info.clone();
        plain.node = None;
        let again = hash_caps(&compute_disco(&plain), Algo::Sha_1).unwrap();
        assert_eq!(again.hash, caps.ver);
    }

    #[test]
    fn caps_hash_changes_with_the_features() {
        let r = router();
        let a = r.caps(std::iter::empty()).ver;
        let b = r.caps(["urn:skylar:e2ee"].into_iter()).ver;
        assert_ne!(a, b);
        assert_eq!(a.len(), 20, "SHA-1");
    }

    #[test]
    fn disco_on_an_unknown_node_is_item_not_found() {
        let mut r = router();
        let reply = reply_xml(
            &mut r,
            "<iq xmlns='jabber:client' type='get' id='d2' from='bob@localhost/phone'>\
               <query xmlns='http://jabber.org/protocol/disco#info' node='http://x#abc'/></iq>",
        );
        assert_eq!(reply.attr("type"), Some("error"));
        let err = reply.get_child("error", "jabber:client").unwrap();
        assert!(err.has_child("item-not-found", ns::XMPP_STANZAS));
    }

    #[test]
    fn unknown_namespaces_get_service_unavailable() {
        let mut r = router();
        for xml in [
            "<iq xmlns='jabber:client' type='get' id='v1' from='bob@localhost/phone'><query xmlns='jabber:iq:version'/></iq>",
            "<iq xmlns='jabber:client' type='set' id='p1' from='localhost'><ping xmlns='urn:xmpp:ping'/></iq>",
            // A roster push from someone else is refused (RFC 6121 §2.1.6).
            "<iq xmlns='jabber:client' type='set' id='r1' from='mallory@localhost/x'><query xmlns='jabber:iq:roster'><item jid='x@y'/></query></iq>",
            "<iq xmlns='jabber:client' type='set' id='b1' from='mallory@localhost'><block xmlns='urn:xmpp:blocking'><item jid='x@y'/></block></iq>",
        ] {
            let reply = reply_xml(&mut r, xml);
            assert_eq!(reply.attr("type"), Some("error"), "{xml}");
            let err = reply.get_child("error", "jabber:client").unwrap();
            assert_eq!(err.attr("type"), Some("cancel"));
            assert!(err.has_child("service-unavailable", ns::XMPP_STANZAS), "{xml}");
        }
    }

    #[test]
    fn results_and_errors_are_never_answered() {
        let mut r = router();
        assert!(r.handle(&iq("<iq xmlns='jabber:client' type='result' id='x'/>"), &own(), std::iter::empty()).is_none());
        let err = "<iq xmlns='jabber:client' type='error' id='y'><error type='cancel'>\
                   <service-unavailable xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></iq>";
        assert!(r.handle(&iq(err), &own(), std::iter::empty()).is_none());
    }

    #[test]
    fn from_account_means_no_from_or_our_bare_jid() {
        let own = own();
        assert!(is_from_account(None, &own));
        assert!(is_from_account(Some(&Jid::new("alice@localhost").unwrap()), &own));
        assert!(!is_from_account(Some(&Jid::new("alice@localhost/desk").unwrap()), &own));
        assert!(!is_from_account(Some(&Jid::new("bob@localhost").unwrap()), &own));
        assert!(!is_from_account(Some(&Jid::new("localhost").unwrap()), &own));
    }

    struct Counting(u32);
    impl Feature for Counting {
        fn disco_features(&self) -> &[&'static str] {
            &["urn:test:count"]
        }
        fn handle_iq(&mut self, request: &IqRequest<'_>, fx: &mut Effects) -> Option<IqAnswer> {
            if request.payload.is("count", "urn:test:count") {
                self.0 += 1;
                fx.events.push(XmppEvent::new(crate::XmppEventKind::Stable));
                Some(Ok(Some(Element::builder("count", "urn:test:count").attr("n".try_into().unwrap(), self.0.to_string()).build())))
            } else {
                None
            }
        }
        fn on_online(&mut self, info: OnlineInfo, fx: &mut Effects) {
            if !info.resumed {
                fx.events.push(XmppEvent::new(crate::XmppEventKind::Online));
                fx.request(None, IqKind::Get, ping_payload(), 7);
            }
        }
        fn on_reply(&mut self, tag: u32, result: IqResult, fx: &mut Effects) {
            assert_eq!(tag, 7);
            if result.is_ok() {
                fx.events.push(XmppEvent::new(crate::XmppEventKind::Acked));
            }
        }
    }

    #[test]
    fn features_plug_in_without_touching_the_router() {
        let mut r = Router::new(vec![Box::new(PingFeature), Box::new(Counting(0))]);
        let (reply, fx) = r
            .handle(&iq("<iq xmlns='jabber:client' type='get' id='c'><count xmlns='urn:test:count'/></iq>"), &own(), std::iter::empty())
            .unwrap();
        assert_eq!(Element::from(reply).get_child("count", "urn:test:count").unwrap().attr("n"), Some("1"));
        assert_eq!(fx.events.len(), 1);
        assert!(r.disco_info(std::iter::empty()).features.contains("urn:test:count"));
        let fx = r.on_online(OnlineInfo::default());
        assert_eq!(fx.events.len(), 1);
        assert_eq!(fx.requests.len(), 1);
        assert_eq!(fx.requests[0].feature, 1, "stamped with the feature's index");
        let back = r.on_reply(fx.requests[0].feature, fx.requests[0].tag, Ok(None));
        assert_eq!(back.events[0].kind, crate::XmppEventKind::Acked);
        let resumed = r.on_online(OnlineInfo {
            resumed: true,
            ..OnlineInfo::default()
        });
        assert!(resumed.events.is_empty() && resumed.requests.is_empty());
    }
}
