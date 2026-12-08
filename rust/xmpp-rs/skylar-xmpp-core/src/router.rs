//! Incoming IQ requests and the feature modules that answer them.
//!
//! RFC 6120 §8.2.3 requires an answer to every `get` and `set`. The router
//! asks each [`Feature`] in turn; disco#info (XEP-0030) is answered by the
//! router itself from everything the features declare, and anything nobody
//! handles gets `service-unavailable`. Later modules (roster pushes,
//! carbons, MUC, upload) plug in by implementing [`Feature`] and being added
//! in `worker.rs`; they do not touch the loop.

use std::collections::BTreeSet;

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::disco::{DiscoInfoQuery, DiscoInfoResult, Identity};
use tokio_xmpp::parsers::iq::Iq;
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::ping::Ping;
use tokio_xmpp::parsers::stanza_error::{DefinedCondition, ErrorType, StanzaError};
use tokio_xmpp::Stanza;

use crate::iq::IqKind;
use crate::XmppEvent;

/// Identity in disco#info replies.
pub(crate) const IDENTITY_CATEGORY: &str = "client";
pub(crate) const IDENTITY_TYPE: &str = "pc";
pub(crate) const IDENTITY_NAME: &str = "Skylar";

/// Stanzas to send and events to emit, collected from a feature.
#[derive(Default)]
pub(crate) struct Effects {
    pub stanzas: Vec<Stanza>,
    pub events: Vec<XmppEvent>,
}

/// An incoming `get` or `set`.
pub(crate) struct IqRequest<'a> {
    /// Not read by today's modules; roster pushes (next) must check it is
    /// our own account.
    #[allow(dead_code)]
    pub from: Option<&'a Jid>,
    pub kind: IqKind,
    pub payload: &'a Element,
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
    fn handle_iq(&mut self, _request: &IqRequest<'_>) -> Option<IqAnswer> {
        None
    }

    /// The session came online: `resumed` after XEP-0198 resumption, else
    /// fresh (redo presence, carbons, joins...).
    fn on_online(&mut self, _resumed: bool, _fx: &mut Effects) {}
}

/// XEP-0199: answers pings from the server or contacts.
pub(crate) struct PingFeature;

impl Feature for PingFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[ns::PING]
    }

    fn handle_iq(&mut self, request: &IqRequest<'_>) -> Option<IqAnswer> {
        (request.kind == IqKind::Get && request.payload.is("ping", ns::PING)).then_some(Ok(None))
    }
}

/// Message features implemented in `message.rs`; listed for disco only.
pub(crate) struct ChatFeature;

impl Feature for ChatFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[
            ns::RECEIPTS,
            crate::message::CHAT_MARKERS,
            ns::CHATSTATES,
            ns::SID,
        ]
    }
}

pub(crate) struct Router {
    features: Vec<Box<dyn Feature>>,
}

fn error(condition: DefinedCondition, kind: ErrorType, text: &str) -> Box<StanzaError> {
    Box::new(StanzaError::new(kind, condition, "en", text))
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

    fn answer<'a>(&mut self, request: &IqRequest<'_>, extra: impl Iterator<Item = &'a str>) -> IqAnswer {
        if request.payload.is("query", ns::DISCO_INFO) {
            if request.kind != IqKind::Get {
                return Err(error(DefinedCondition::BadRequest, ErrorType::Modify, "disco#info is get only"));
            }
            return match DiscoInfoQuery::try_from(request.payload.clone()) {
                Ok(DiscoInfoQuery { node: None }) => Ok(Some(self.disco_info(extra).into())),
                // We publish no caps nodes (yet).
                Ok(DiscoInfoQuery { node: Some(_) }) => {
                    Err(error(DefinedCondition::ItemNotFound, ErrorType::Cancel, "unknown node"))
                }
                Err(_) => Err(error(DefinedCondition::BadRequest, ErrorType::Modify, "bad disco#info query")),
            };
        }
        for f in &mut self.features {
            if let Some(answer) = f.handle_iq(request) {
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

    /// The reply to an incoming request, or `None` for a `result`/`error`
    /// (those are never answered).
    pub(crate) fn handle<'a>(&mut self, iq: &Iq, extra: impl Iterator<Item = &'a str>) -> Option<Iq> {
        let (from, id, kind, payload) = match iq {
            Iq::Get { from, id, payload, .. } => (from, id, IqKind::Get, payload),
            Iq::Set { from, id, payload, .. } => (from, id, IqKind::Set, payload),
            Iq::Result { .. } | Iq::Error { .. } => return None,
        };
        let request = IqRequest {
            from: from.as_ref(),
            kind,
            payload,
        };
        let reply = match self.answer(&request, extra) {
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
        Some(reply)
    }

    pub(crate) fn on_online(&mut self, resumed: bool) -> Effects {
        let mut fx = Effects::default();
        for f in &mut self.features {
            f.on_online(resumed, &mut fx);
        }
        fx
    }
}

/// The standard set of modules.
pub(crate) fn default_router() -> Router {
    Router::new(vec![Box::new(PingFeature), Box::new(ChatFeature)])
}

/// A ping request element (for our own pings to the server).
pub(crate) fn ping_payload() -> Element {
    Ping.into()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Parses an IQ fixture as it arrives from the server.
    fn iq(xml: &str) -> Iq {
        let el: Element = xml.parse().unwrap();
        Iq::try_from(el).unwrap()
    }

    fn reply_xml(router: &mut Router, xml: &str) -> Element {
        Element::from(router.handle(&iq(xml), ["urn:skylar:e2ee"].into_iter()).expect("a reply"))
    }

    #[test]
    fn answers_server_ping() {
        let mut r = default_router();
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
        let mut r = default_router();
        let reply = reply_xml(&mut r, "<iq xmlns='jabber:client' type='get' id='p'><ping xmlns='urn:xmpp:ping'/></iq>");
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(reply.attr("to"), None);
    }

    #[test]
    fn answers_disco_info_with_identity_and_features() {
        let mut r = default_router();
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
            "urn:skylar:e2ee",
        ] {
            assert!(info.features.contains(feature), "missing {feature}");
        }
        assert!(!info.features.contains(ns::MAM), "only what we implement");
    }

    #[test]
    fn disco_on_an_unknown_node_is_item_not_found() {
        let mut r = default_router();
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
        let mut r = default_router();
        for xml in [
            "<iq xmlns='jabber:client' type='get' id='v1' from='bob@localhost/phone'><query xmlns='jabber:iq:version'/></iq>",
            "<iq xmlns='jabber:client' type='set' id='r1'><query xmlns='jabber:iq:roster'><item jid='x@y'/></query></iq>",
            "<iq xmlns='jabber:client' type='set' id='p1' from='localhost'><ping xmlns='urn:xmpp:ping'/></iq>",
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
        let mut r = default_router();
        assert!(r.handle(&iq("<iq xmlns='jabber:client' type='result' id='x'/>"), std::iter::empty()).is_none());
        let err = "<iq xmlns='jabber:client' type='error' id='y'><error type='cancel'>\
                   <service-unavailable xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></iq>";
        assert!(r.handle(&iq(err), std::iter::empty()).is_none());
    }

    struct Counting(u32);
    impl Feature for Counting {
        fn disco_features(&self) -> &[&'static str] {
            &["urn:test:count"]
        }
        fn handle_iq(&mut self, request: &IqRequest<'_>) -> Option<IqAnswer> {
            if request.payload.is("count", "urn:test:count") {
                self.0 += 1;
                Some(Ok(Some(Element::builder("count", "urn:test:count").attr("n".try_into().unwrap(), self.0.to_string()).build())))
            } else {
                None
            }
        }
        fn on_online(&mut self, resumed: bool, fx: &mut Effects) {
            if !resumed {
                fx.events.push(XmppEvent::new(crate::XmppEventKind::Online));
            }
        }
    }

    #[test]
    fn features_plug_in_without_touching_the_router() {
        let mut r = Router::new(vec![Box::new(PingFeature), Box::new(Counting(0))]);
        let reply = reply_xml(&mut r, "<iq xmlns='jabber:client' type='get' id='c'><count xmlns='urn:test:count'/></iq>");
        assert_eq!(reply.get_child("count", "urn:test:count").unwrap().attr("n"), Some("1"));
        assert!(r.disco_info(std::iter::empty()).features.contains("urn:test:count"));
        assert_eq!(r.on_online(false).events.len(), 1);
        assert_eq!(r.on_online(true).events.len(), 0);
    }
}
