//! Presence (RFC 6121 §4): our own presence with show, status and
//! priority, carrying our XEP-0115 caps; contact presence per device;
//! subscription requests and answers; avatar hashes from XEP-0153
//! `vcard-temp:x:update`; and last activity queries (XEP-0012).

use std::collections::HashMap;

use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::caps::Caps;
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::presence::{Presence, Show, Type as PresenceType};

use crate::{XmppEvent, XmppEventKind};

/// XEP-0012 namespace.
pub(crate) const LAST: &str = "jabber:iq:last";

/// What we show to contacts.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PresenceShow {
    /// Online (no `<show/>`).
    #[default]
    Available,
    /// Free for chat.
    Chat,
    Away,
    /// Do not disturb.
    Dnd,
    /// Away for a long time.
    Xa,
    /// Invisible: unavailable presence while staying connected. Contacts
    /// see us offline and the server stops sending us messages addressed
    /// to our bare JID until we are available again.
    Unavailable,
}

/// Our own presence as last set.
#[derive(Debug, Clone, Default)]
pub(crate) struct OwnPresence {
    pub show: PresenceShow,
    pub status: Option<String>,
    pub priority: i8,
    /// XEP-0153 hash of our avatar once we set it this session (`""`: no
    /// avatar). Unknown until then; the server's vcard-xupdate fills it in.
    pub avatar_hash: Option<String>,
}

/// The presence stanza for our own state, with our caps.
pub(crate) fn own_presence(state: &OwnPresence, caps: Caps) -> Presence {
    let mut p = if state.show == PresenceShow::Unavailable {
        Presence::new(PresenceType::Unavailable)
    } else {
        let mut p = Presence::available().with_priority(state.priority);
        p.show = match state.show {
            PresenceShow::Chat => Some(Show::Chat),
            PresenceShow::Away => Some(Show::Away),
            PresenceShow::Dnd => Some(Show::Dnd),
            PresenceShow::Xa => Some(Show::Xa),
            PresenceShow::Available | PresenceShow::Unavailable => None,
        };
        p.add_payload(caps);
        if let Some(hash) = &state.avatar_hash {
            p.payloads.push(
                Element::builder("x", ns::VCARD_UPDATE)
                    .append(Element::builder("photo", ns::VCARD_UPDATE).append(hash.as_str()).build())
                    .build(),
            );
        }
        p
    };
    if let Some(status) = state.status.as_deref().filter(|s| !s.is_empty()) {
        p.set_status(String::new(), status.to_owned());
    }
    p
}

/// A subscription stanza (`subscribe`, `subscribed`, `unsubscribe`,
/// `unsubscribed`) to a contact's bare JID.
pub(crate) fn subscription(to: BareJid, kind: PresenceType) -> Presence {
    Presence::new(kind).with_to(Jid::from(to))
}

fn show_name(show: &Show) -> &'static str {
    match show {
        Show::Away => "away",
        Show::Chat => "chat",
        Show::Dnd => "dnd",
        Show::Xa => "xa",
    }
}

fn status(p: &Presence) -> Option<String> {
    p.statuses
        .get("")
        .or_else(|| p.statuses.values().next())
        .cloned()
        .filter(|s| !s.is_empty())
}

/// The XEP-0153 avatar hash in a presence: `Some("")` for "no avatar",
/// `None` when the presence says nothing about it (no element, or an empty
/// `<x/>`: "not ready to advertise").
pub(crate) fn avatar_hash(p: &Presence) -> Option<String> {
    let x = p.payloads.iter().find(|e| e.is("x", ns::VCARD_UPDATE))?;
    let photo = x.get_child("photo", ns::VCARD_UPDATE)?;
    let hash = photo.text().trim().to_ascii_lowercase();
    (hash.is_empty() || (hash.len() == 40 && hash.chars().all(|c| c.is_ascii_hexdigit()))).then_some(hash)
}

/// Turns an incoming presence into events. `avatars` remembers the last
/// avatar hash per bare JID, so `AvatarChanged` comes only on a change.
pub(crate) fn handle_presence(p: &Presence, avatars: &mut HashMap<String, String>) -> Vec<XmppEvent> {
    let Some(from) = p.from.as_ref() else {
        return vec![];
    };
    let bare = from.to_bare().to_string();
    let subscription = |kind| {
        let mut e = XmppEvent::with_jid(kind, bare.clone());
        e.text = status(p);
        vec![e]
    };
    match p.type_ {
        PresenceType::Subscribe => subscription(XmppEventKind::SubscriptionRequest),
        PresenceType::Subscribed => subscription(XmppEventKind::Subscribed),
        PresenceType::Unsubscribe => subscription(XmppEventKind::Unsubscribe),
        PresenceType::Unsubscribed => subscription(XmppEventKind::Unsubscribed),
        PresenceType::None | PresenceType::Unavailable => {
            let mut e = XmppEvent::with_jid(XmppEventKind::Presence, from.to_string());
            e.available = p.type_ == PresenceType::None;
            e.show = p.show.as_ref().map(|s| show_name(s).to_owned());
            e.text = status(p);
            e.priority = p.priority.0 as i32;
            let mut out = vec![e];
            if let Some(hash) = avatar_hash(p) {
                if avatars.get(&bare) != Some(&hash) {
                    avatars.insert(bare.clone(), hash.clone());
                    let mut a = XmppEvent::with_jid(XmppEventKind::AvatarChanged, bare);
                    a.text = Some(hash);
                    out.push(a);
                }
            }
            out
        }
        PresenceType::Error => {
            log::info!("presence error from {from}");
            vec![]
        }
        PresenceType::Probe => vec![],
    }
}

/// Last activity of a contact or the server, XEP-0012.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LastActivity {
    /// For an offline contact's bare JID: seconds since they went offline.
    /// For an online resource: seconds since its last activity. For the
    /// server: its uptime.
    pub seconds: u64,
    /// Their last status message, if any.
    pub status: Option<String>,
}

pub(crate) fn last_request() -> Element {
    Element::builder("query", LAST).build()
}

pub(crate) fn parse_last(el: Option<Element>) -> Result<LastActivity, String> {
    let el = el.ok_or("empty last activity reply")?;
    if !el.is("query", LAST) {
        return Err("not a last activity reply".into());
    }
    let seconds = el
        .attr("seconds")
        .and_then(|s| s.parse().ok())
        .ok_or("last activity without seconds")?;
    let text = el.text();
    Ok(LastActivity {
        seconds,
        status: (!text.trim().is_empty()).then(|| text.trim().to_owned()),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::router::{default_router, CAPS_NODE};

    fn presence(xml: &str) -> Presence {
        Presence::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    fn caps() -> Caps {
        default_router(Default::default()).caps(std::iter::empty())
    }

    #[test]
    fn own_presence_carries_show_status_priority_and_caps() {
        let p = own_presence(
            &OwnPresence {
                show: PresenceShow::Dnd,
                status: Some("in a meeting".into()),
                priority: 5,
                avatar_hash: Some("a9993e364706816aba3e25717850c26c9cd0d89d".into()),
            },
            caps(),
        );
        assert_eq!(avatar_hash(&p).as_deref(), Some("a9993e364706816aba3e25717850c26c9cd0d89d"));
        assert_eq!(p.type_, PresenceType::None);
        assert_eq!(p.show, Some(Show::Dnd));
        assert_eq!(p.priority.0, 5);
        assert_eq!(p.statuses[""], "in a meeting");
        let c = p.payloads.iter().find(|e| e.is("c", ns::CAPS)).unwrap();
        assert_eq!(c.attr("node"), Some(CAPS_NODE));
        assert_eq!(c.attr("hash"), Some("sha-1"));

        let plain = own_presence(&OwnPresence::default(), caps());
        assert_eq!(plain.show, None);
        let gone = own_presence(
            &OwnPresence {
                show: PresenceShow::Unavailable,
                ..Default::default()
            },
            caps(),
        );
        assert_eq!(gone.type_, PresenceType::Unavailable);
    }

    #[test]
    fn contact_presence_per_device() {
        let mut avatars = HashMap::new();
        let events = handle_presence(
            &presence(
                "<presence xmlns='jabber:client' from='bob@localhost/phone'>\
                   <show>away</show><status>lunch</status><priority>3</priority></presence>",
            ),
            &mut avatars,
        );
        assert_eq!(events.len(), 1);
        let e = &events[0];
        assert_eq!(e.kind, XmppEventKind::Presence);
        assert_eq!(e.jid.as_deref(), Some("bob@localhost/phone"));
        assert!(e.available);
        assert_eq!(e.show.as_deref(), Some("away"));
        assert_eq!(e.text.as_deref(), Some("lunch"));
        assert_eq!(e.priority, 3);

        let off = handle_presence(
            &presence("<presence xmlns='jabber:client' type='unavailable' from='bob@localhost/phone'/>"),
            &mut avatars,
        );
        assert!(!off[0].available);
    }

    #[test]
    fn subscription_stanzas_become_events() {
        let mut avatars = HashMap::new();
        for (ty, kind) in [
            ("subscribe", XmppEventKind::SubscriptionRequest),
            ("subscribed", XmppEventKind::Subscribed),
            ("unsubscribe", XmppEventKind::Unsubscribe),
            ("unsubscribed", XmppEventKind::Unsubscribed),
        ] {
            let events = handle_presence(
                &presence(&format!("<presence xmlns='jabber:client' type='{ty}' from='carol@localhost/x'/>")),
                &mut avatars,
            );
            assert_eq!(events.len(), 1);
            assert_eq!(events[0].kind, kind);
            assert_eq!(events[0].jid.as_deref(), Some("carol@localhost"), "bare JID");
        }
        let s = subscription(BareJid::new("carol@localhost").unwrap(), PresenceType::Subscribed);
        let el = Element::from(s);
        assert_eq!(el.attr("type"), Some("subscribed"));
        assert_eq!(el.attr("to"), Some("carol@localhost"));
    }

    #[test]
    fn avatar_changes_only_when_the_hash_changes() {
        let mut avatars = HashMap::new();
        let with = |hash: &str| {
            presence(&format!(
                "<presence xmlns='jabber:client' from='bob@localhost/phone'>\
                   <x xmlns='vcard-temp:x:update'><photo>{hash}</photo></x></presence>"
            ))
        };
        let hash = "01b87fcd030b72895ff8e88db57ec525450f000d";
        let events = handle_presence(&with(hash), &mut avatars);
        assert_eq!(events.len(), 2);
        assert_eq!(events[1].kind, XmppEventKind::AvatarChanged);
        assert_eq!(events[1].jid.as_deref(), Some("bob@localhost"));
        assert_eq!(events[1].text.as_deref(), Some(hash));
        assert_eq!(handle_presence(&with(&hash.to_uppercase()), &mut avatars).len(), 1, "same hash");
        let removed = handle_presence(&with(""), &mut avatars);
        assert_eq!(removed[1].text.as_deref(), Some(""));
        // `<x/>` without a photo says nothing.
        let silent = presence("<presence xmlns='jabber:client' from='bob@localhost/phone'><x xmlns='vcard-temp:x:update'/></presence>");
        assert_eq!(handle_presence(&silent, &mut avatars).len(), 1);
        assert_eq!(handle_presence(&with("not-a-hash"), &mut avatars).len(), 1);
    }

    #[test]
    fn last_activity_parses() {
        let el: Element = "<query xmlns='jabber:iq:last' seconds='903'>Heading home</query>".parse().unwrap();
        assert_eq!(
            parse_last(Some(el)).unwrap(),
            LastActivity {
                seconds: 903,
                status: Some("Heading home".into())
            }
        );
        let el: Element = "<query xmlns='jabber:iq:last' seconds='0'/>".parse().unwrap();
        assert_eq!(parse_last(Some(el)).unwrap().status, None);
        assert!(parse_last(None).is_err());
        assert!(last_request().is("query", LAST));
    }
}
