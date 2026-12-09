//! Room bookmarks (XEP-0402, PEP node `urn:xmpp:bookmarks:1`): the list of
//! group chats an account is in, shared by all its devices. One item per
//! room (item id = room JID), published with the publish options XEP-0402
//! requires (private, every item kept). Changes from any device arrive as
//! PEP notifications (we announce `urn:xmpp:bookmarks:1+notify`), accepted
//! only from our own account, and become `Bookmark` / `BookmarkRemoved`
//! events.

use tokio_xmpp::jid::BareJid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::parsers::ns;

use crate::router::{is_from_account, Feature};
use crate::{XmppEvent, XmppEventKind};

pub(crate) const BOOKMARKS: &str = "urn:xmpp:bookmarks:1";
pub(crate) const BOOKMARKS_NOTIFY: &str = "urn:xmpp:bookmarks:1+notify";
const PUBLISH_OPTIONS: &str = "http://jabber.org/protocol/pubsub#publish-options";

fn attr(name: &str) -> tokio_xmpp::minidom::rxml::NcName {
    name.try_into().expect("valid XML name")
}

/// A bookmarked room.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Bookmark {
    /// The room's bare JID.
    pub jid: String,
    pub name: Option<String>,
    pub nick: Option<String>,
    /// Join it automatically on every device.
    pub autojoin: bool,
    pub password: Option<String>,
}

/// Lists the PEP features we announce.
pub(crate) struct BookmarksFeature;

impl Feature for BookmarksFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[BOOKMARKS_NOTIFY]
    }
}

pub(crate) fn items_request() -> Element {
    Element::builder("pubsub", ns::PUBSUB)
        .append(Element::builder("items", ns::PUBSUB).attr(attr("node"), BOOKMARKS).build())
        .build()
}

fn conference(b: &Bookmark) -> Element {
    let mut c = Element::builder("conference", BOOKMARKS).attr(attr("autojoin"), if b.autojoin { "true" } else { "false" });
    if let Some(name) = b.name.as_deref().filter(|n| !n.is_empty()) {
        c = c.attr(attr("name"), name);
    }
    if let Some(nick) = b.nick.as_deref().filter(|n| !n.is_empty()) {
        c = c.append(Element::builder("nick", BOOKMARKS).append(nick).build());
    }
    if let Some(p) = b.password.as_deref().filter(|p| !p.is_empty()) {
        c = c.append(Element::builder("password", BOOKMARKS).append(p).build());
    }
    c.build()
}

fn option(var: &str, value: &str) -> Element {
    let mut f = Element::builder("field", ns::DATA_FORMS).attr(attr("var"), var);
    if var == "FORM_TYPE" {
        f = f.attr(attr("type"), "hidden");
    }
    f.append(Element::builder("value", ns::DATA_FORMS).append(value).build())
        .build()
}

/// Publishes (adds or replaces) one bookmark.
pub(crate) fn publish_request(room: &BareJid, b: &Bookmark) -> Element {
    let item = Element::builder("item", ns::PUBSUB)
        .attr(attr("id"), room.to_string())
        .append(conference(b))
        .build();
    let publish = Element::builder("publish", ns::PUBSUB)
        .attr(attr("node"), BOOKMARKS)
        .append(item)
        .build();
    let form = Element::builder("x", ns::DATA_FORMS)
        .attr(attr("type"), "submit")
        .append(option("FORM_TYPE", PUBLISH_OPTIONS))
        .append(option("pubsub#persist_items", "true"))
        .append(option("pubsub#max_items", "max"))
        .append(option("pubsub#send_last_published_item", "never"))
        .append(option("pubsub#access_model", "whitelist"))
        .build();
    Element::builder("pubsub", ns::PUBSUB)
        .append(publish)
        .append(Element::builder("publish-options", ns::PUBSUB).append(form).build())
        .build()
}

/// Removes the bookmark of `room`, notifying our other devices.
pub(crate) fn retract_request(room: &BareJid) -> Element {
    Element::builder("pubsub", ns::PUBSUB)
        .append(
            Element::builder("retract", ns::PUBSUB)
                .attr(attr("node"), BOOKMARKS)
                .attr(attr("notify"), "true")
                .append(Element::builder("item", ns::PUBSUB).attr(attr("id"), room.to_string()).build())
                .build(),
        )
        .build()
}

/// One `<item/>` (in `pubsub` or `pubsub#event`) as a bookmark.
fn parse_item(item: &Element) -> Option<Bookmark> {
    let room = BareJid::new(item.attr("id")?).ok()?;
    let c = item.get_child("conference", BOOKMARKS)?;
    let text = |name: &str| {
        c.get_child(name, BOOKMARKS)
            .map(|e| e.text())
            .filter(|t| !t.is_empty())
    };
    Some(Bookmark {
        jid: room.to_string(),
        name: c.attr("name").map(str::to_owned).filter(|n| !n.is_empty()),
        nick: text("nick"),
        autojoin: matches!(c.attr("autojoin"), Some("true" | "1")),
        password: text("password"),
    })
}

/// The bookmarks in an items reply.
pub(crate) fn parse_items(el: Option<Element>) -> Result<Vec<Bookmark>, String> {
    let Some(el) = el else { return Ok(Vec::new()) };
    if !el.is("pubsub", ns::PUBSUB) {
        return Err("not a pubsub reply".into());
    }
    Ok(el
        .get_child("items", ns::PUBSUB)
        .map(|items| {
            items
                .children()
                .filter(|i| i.is("item", ns::PUBSUB))
                .filter_map(parse_item)
                .collect()
        })
        .unwrap_or_default())
}

/// A PEP notification about our bookmarks: `None` if `m` is not one.
/// Notifications must come from our own account.
pub(crate) fn handle_notification(m: &Message, own: &BareJid) -> Option<Vec<XmppEvent>> {
    let event = m.payloads.iter().find(|p| p.is("event", ns::PUBSUB_EVENT))?;
    let items = event
        .children()
        .find(|c| c.attr("node") == Some(BOOKMARKS))?;
    if !is_from_account(m.from.as_ref(), own) {
        log::warn!("dropping a bookmarks notification from {:?}", m.from);
        return Some(Vec::new());
    }
    let mut out = Vec::new();
    match items.name() {
        "items" => {
            for child in items.children() {
                if child.is("item", ns::PUBSUB_EVENT) {
                    if let Some(b) = parse_item(child) {
                        let mut e = XmppEvent::with_jid(XmppEventKind::Bookmark, b.jid.clone());
                        e.room = Some(b.jid);
                        e.text = b.name;
                        e.nick = b.nick;
                        e.autojoin = b.autojoin;
                        out.push(e);
                    }
                } else if child.is("retract", ns::PUBSUB_EVENT) {
                    if let Some(id) = child.attr("id").and_then(|i| BareJid::new(i).ok()) {
                        let mut e = XmppEvent::with_jid(XmppEventKind::BookmarkRemoved, id.to_string());
                        e.room = Some(id.to_string());
                        out.push(e);
                    }
                }
            }
        }
        // The whole node was purged or deleted.
        "purge" | "delete" => out.push(XmppEvent::new(XmppEventKind::BookmarkRemoved)),
        _ => {}
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn message(xml: &str) -> Message {
        Message::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    fn own() -> BareJid {
        BareJid::new("alice@localhost").unwrap()
    }

    #[test]
    fn publish_carries_the_conference_and_the_required_options() {
        let room = BareJid::new("team@conference.localhost").unwrap();
        let el = publish_request(
            &room,
            &Bookmark {
                jid: room.to_string(),
                name: Some("Team".into()),
                nick: Some("alice".into()),
                autojoin: true,
                password: None,
            },
        );
        let item = el
            .get_child("publish", ns::PUBSUB)
            .unwrap()
            .get_child("item", ns::PUBSUB)
            .unwrap();
        assert_eq!(item.attr("id"), Some("team@conference.localhost"));
        let back = parse_item(item).unwrap();
        assert_eq!(back.name.as_deref(), Some("Team"));
        assert_eq!(back.nick.as_deref(), Some("alice"));
        assert!(back.autojoin);
        let form = el
            .get_child("publish-options", ns::PUBSUB)
            .unwrap()
            .get_child("x", ns::DATA_FORMS)
            .unwrap();
        let access = form
            .children()
            .find(|f| f.attr("var") == Some("pubsub#access_model"))
            .unwrap();
        assert_eq!(access.get_child("value", ns::DATA_FORMS).unwrap().text(), "whitelist");
    }

    #[test]
    fn parses_items_and_notifications() {
        let reply: Element = "<pubsub xmlns='http://jabber.org/protocol/pubsub'>\
            <items node='urn:xmpp:bookmarks:1'>\
              <item id='team@conference.localhost'><conference xmlns='urn:xmpp:bookmarks:1' name='Team' autojoin='true'><nick>alice</nick></conference></item>\
              <item id='old@conference.localhost'><conference xmlns='urn:xmpp:bookmarks:1'/></item>\
            </items></pubsub>"
            .parse()
            .unwrap();
        let list = parse_items(Some(reply)).unwrap();
        assert_eq!(list.len(), 2);
        assert!(list[0].autojoin && !list[1].autojoin);

        let push = message(
            "<message xmlns='jabber:client' from='alice@localhost' to='alice@localhost/desk' type='headline'>\
               <event xmlns='http://jabber.org/protocol/pubsub#event'><items node='urn:xmpp:bookmarks:1'>\
                 <item id='team@conference.localhost'><conference xmlns='urn:xmpp:bookmarks:1' name='Team' autojoin='1'/></item>\
               </items></event></message>",
        );
        let events = handle_notification(&push, &own()).unwrap();
        assert_eq!(events[0].kind, XmppEventKind::Bookmark);
        assert_eq!(events[0].room.as_deref(), Some("team@conference.localhost"));
        assert!(events[0].autojoin);

        let retract = message(
            "<message xmlns='jabber:client' from='alice@localhost' type='headline'>\
               <event xmlns='http://jabber.org/protocol/pubsub#event'><items node='urn:xmpp:bookmarks:1'>\
                 <retract id='team@conference.localhost'/></items></event></message>",
        );
        let events = handle_notification(&retract, &own()).unwrap();
        assert_eq!(events[0].kind, XmppEventKind::BookmarkRemoved);

        let forged = message(
            "<message xmlns='jabber:client' from='mallory@localhost' type='headline'>\
               <event xmlns='http://jabber.org/protocol/pubsub#event'><items node='urn:xmpp:bookmarks:1'>\
                 <retract id='team@conference.localhost'/></items></event></message>",
        );
        assert!(handle_notification(&forged, &own()).unwrap().is_empty());
        let other = message(
            "<message xmlns='jabber:client' from='alice@localhost'><event xmlns='http://jabber.org/protocol/pubsub#event'><items node='urn:xmpp:avatar:metadata'/></event></message>",
        );
        assert!(handle_notification(&other, &own()).is_none());
    }
}
