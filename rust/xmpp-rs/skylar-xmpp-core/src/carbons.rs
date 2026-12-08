//! Message carbons (XEP-0280): enabled after every fresh sign-in, so this
//! device gets a copy of what our other devices send and receive,
//! including custom payloads such as the encrypted envelope. A copy is
//! accepted only from our own bare JID (XEP-0280 §11); anything else
//! carrying a carbon is dropped.

use tokio_xmpp::jid::BareJid;
use tokio_xmpp::parsers::carbons::{Enable, Received, Sent};
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::parsers::ns;

use crate::iq::{IqKind, IqResult};
use crate::router::{is_from_account, Effects, Feature, OnlineInfo};

const ENABLE: u32 = 1;

pub(crate) struct CarbonsFeature;

impl Feature for CarbonsFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[ns::CARBONS]
    }

    fn on_online(&mut self, info: OnlineInfo, fx: &mut Effects) {
        // The server keeps the setting for a resumed stream.
        if !info.resumed {
            fx.request(None, IqKind::Set, Enable.into(), ENABLE);
        }
    }

    fn on_reply(&mut self, _tag: u32, result: IqResult, _fx: &mut Effects) {
        match result {
            Ok(_) => log::info!("carbons enabled"),
            Err(e) => log::warn!("enabling carbons failed: {e}"),
        }
    }
}

/// Which way a carbon copy went.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Direction {
    /// One of our other devices received it.
    Received,
    /// One of our other devices sent it.
    Sent,
}

/// What a message is with respect to carbons.
pub(crate) enum Carbon {
    /// Not a carbon.
    None,
    /// A valid copy: the forwarded message and its delay, if any.
    Copy(Direction, Box<Message>, Option<u64>),
    /// Claims to be a carbon but does not come from our own account: drop.
    Forged,
}

/// Unwraps a carbon copy (`<received/>` or `<sent/>` with a forwarded
/// message), checking that it comes from our own bare JID.
pub(crate) fn unwrap(m: &Message, own: &BareJid) -> Carbon {
    let Some(wrapper) = m
        .payloads
        .iter()
        .find(|p| p.ns() == ns::CARBONS && (p.name() == "received" || p.name() == "sent"))
    else {
        return Carbon::None;
    };
    if !is_from_account(m.from.as_ref(), own) {
        log::warn!("dropping a carbon from {:?}: not our account", m.from);
        return Carbon::Forged;
    }
    let (direction, forwarded) = if wrapper.name() == "received" {
        match Received::try_from(wrapper.clone()) {
            Ok(r) => (Direction::Received, r.forwarded),
            Err(e) => {
                log::warn!("bad received carbon: {e}");
                return Carbon::Forged;
            }
        }
    } else {
        match Sent::try_from(wrapper.clone()) {
            Ok(s) => (Direction::Sent, s.forwarded),
            Err(e) => {
                log::warn!("bad sent carbon: {e}");
                return Carbon::Forged;
            }
        }
    };
    let stamp = forwarded.delay.as_ref().map(|d| d.stamp.0.timestamp_millis().max(0) as u64);
    Carbon::Copy(direction, Box::new(forwarded.message), stamp)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::router::Router;
    use tokio_xmpp::minidom::Element;

    fn own() -> BareJid {
        BareJid::new("alice@localhost").unwrap()
    }

    fn msg(xml: &str) -> Message {
        Message::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    #[test]
    fn enabled_on_fresh_sessions_only() {
        let mut r = Router::new(vec![Box::new(CarbonsFeature)]);
        let fx = r.on_online(OnlineInfo::default());
        assert_eq!(fx.requests.len(), 1);
        assert!(fx.requests[0].payload.is("enable", ns::CARBONS));
        assert_eq!(fx.requests[0].kind, IqKind::Set);
        assert!(r
            .on_online(OnlineInfo {
                resumed: true,
                ..Default::default()
            })
            .requests
            .is_empty());
        assert!(r.disco_info(std::iter::empty()).features.contains(ns::CARBONS));
    }

    #[test]
    fn received_carbon_unwraps() {
        let m = msg(
            "<message xmlns='jabber:client' from='alice@localhost' to='alice@localhost/desk' type='chat'>\
               <received xmlns='urn:xmpp:carbons:2'><forwarded xmlns='urn:xmpp:forward:0'>\
                 <message xmlns='jabber:client' from='bob@localhost/phone' to='alice@localhost/laptop' type='chat' id='m1'>\
                   <body>hi</body></message></forwarded></received></message>",
        );
        let Carbon::Copy(direction, inner, stamp) = unwrap(&m, &own()) else {
            panic!("a carbon")
        };
        assert_eq!(direction, Direction::Received);
        assert_eq!(inner.from.unwrap().to_string(), "bob@localhost/phone");
        assert_eq!(inner.id.unwrap().0, "m1");
        assert!(stamp.is_none());
    }

    #[test]
    fn sent_carbon_unwraps_with_delay() {
        let m = msg(
            "<message xmlns='jabber:client' from='alice@localhost' to='alice@localhost/desk' type='chat'>\
               <sent xmlns='urn:xmpp:carbons:2'><forwarded xmlns='urn:xmpp:forward:0'>\
                 <delay xmlns='urn:xmpp:delay' stamp='2026-12-08T10:00:00Z'/>\
                 <message xmlns='jabber:client' from='alice@localhost/laptop' to='bob@localhost' type='chat' id='m2'>\
                   <body>sent elsewhere</body></message></forwarded></sent></message>",
        );
        let Carbon::Copy(direction, inner, stamp) = unwrap(&m, &own()) else {
            panic!("a carbon")
        };
        assert_eq!(direction, Direction::Sent);
        assert_eq!(inner.to.unwrap().to_string(), "bob@localhost");
        assert_eq!(stamp, Some(1_796_724_000_000));
    }

    #[test]
    fn carbons_from_others_are_forged() {
        for from in ["mallory@localhost", "alice@localhost/laptop", "localhost"] {
            let m = msg(&format!(
                "<message xmlns='jabber:client' from='{from}' to='alice@localhost/desk' type='chat'>\
                   <sent xmlns='urn:xmpp:carbons:2'><forwarded xmlns='urn:xmpp:forward:0'>\
                     <message xmlns='jabber:client' from='alice@localhost/x' to='bob@localhost' type='chat'><body>fake</body></message>\
                   </forwarded></sent></message>"
            ));
            assert!(matches!(unwrap(&m, &own()), Carbon::Forged), "{from}");
        }
    }

    #[test]
    fn plain_messages_are_not_carbons() {
        let m = msg("<message xmlns='jabber:client' from='bob@localhost/p' type='chat'><body>x</body></message>");
        assert!(matches!(unwrap(&m, &own()), Carbon::None));
    }
}
