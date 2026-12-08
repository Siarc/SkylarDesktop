//! Roster (RFC 6121 §2): fetched after every fresh sign-in (with roster
//! versioning when the server offers it, so an unchanged roster costs one
//! empty reply), kept in memory, updated by server pushes, and changed with
//! roster sets. Subscriptions themselves are presence stanzas
//! (`presence.rs`).

use std::collections::BTreeMap;
use std::sync::Arc;

use tokio_xmpp::jid::BareJid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::roster::{Ask, Item, Roster, Subscription};

use crate::iq::{IqKind, IqResult};
use crate::router::{Effects, Feature, IqAnswer, IqRequest, OnlineInfo};
use crate::worker::Shared;
use crate::{XmppEvent, XmppEventKind};

const FETCH: u32 = 1;

/// One contact on the roster.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RosterItem {
    /// Bare JID.
    pub jid: String,
    /// The name we gave the contact.
    pub name: Option<String>,
    /// `none`, `to` (we see their presence), `from` (they see ours) or
    /// `both`.
    pub subscription: String,
    /// We asked to see their presence and they have not answered yet.
    pub pending: bool,
    pub groups: Vec<String>,
    /// We pre-approved their subscription request (RFC 6121 §3.4).
    pub approved: bool,
}

fn subscription_name(s: &Subscription) -> &'static str {
    match s {
        Subscription::None => "none",
        Subscription::From => "from",
        Subscription::To => "to",
        Subscription::Both => "both",
        Subscription::Remove => "remove",
    }
}

impl From<&Item> for RosterItem {
    fn from(item: &Item) -> Self {
        RosterItem {
            jid: item.jid.to_string(),
            name: item.name.clone().filter(|n| !n.is_empty()),
            subscription: subscription_name(&item.subscription).to_owned(),
            pending: item.ask == Ask::Subscribe,
            groups: item.groups.iter().map(|g| g.0.clone()).collect(),
            approved: item.approved.unwrap_or(false),
        }
    }
}

impl RosterItem {
    pub(crate) fn event(&self) -> XmppEvent {
        let mut e = XmppEvent::with_jid(XmppEventKind::RosterItem, self.jid.clone());
        e.text = self.name.clone();
        e.subscription = Some(self.subscription.clone());
        e.pending = self.pending;
        e.items = self.groups.clone();
        e
    }
}

/// The roster as last seen, with its version.
#[derive(Debug, Default)]
pub(crate) struct RosterState {
    pub ver: Option<String>,
    pub items: BTreeMap<String, RosterItem>,
}

/// `<query xmlns='jabber:iq:roster'/>`, with `ver` when versioning is on.
pub(crate) fn fetch_request(ver: Option<&str>) -> Element {
    let mut b = Element::builder("query", ns::ROSTER);
    if let Some(ver) = ver {
        b = b.attr("ver".try_into().expect("valid XML name"), ver);
    }
    b.build()
}

/// A roster set adding or updating `jid`.
pub(crate) fn set_request(jid: &BareJid, name: Option<&str>, groups: &[String]) -> Element {
    let mut item = Element::builder("item", ns::ROSTER).attr("jid".try_into().expect("valid XML name"), jid.as_str());
    if let Some(name) = name.filter(|n| !n.is_empty()) {
        item = item.attr("name".try_into().expect("valid XML name"), name);
    }
    for g in groups {
        item = item.append(Element::builder("group", ns::ROSTER).append(g.as_str()).build());
    }
    Element::builder("query", ns::ROSTER).append(item.build()).build()
}

/// A roster set removing `jid` (also cancels both subscriptions).
pub(crate) fn remove_request(jid: &BareJid) -> Element {
    let item = Element::builder("item", ns::ROSTER)
        .attr("jid".try_into().expect("valid XML name"), jid.as_str())
        .attr("subscription".try_into().expect("valid XML name"), "remove")
        .build();
    Element::builder("query", ns::ROSTER).append(item).build()
}

pub(crate) struct RosterFeature {
    shared: Arc<Shared>,
}

impl RosterFeature {
    pub(crate) fn new(shared: Arc<Shared>) -> Self {
        Self { shared }
    }

    fn state(&self) -> std::sync::MutexGuard<'_, RosterState> {
        self.shared.roster.lock().unwrap_or_else(|p| p.into_inner())
    }
}

impl Feature for RosterFeature {
    fn on_online(&mut self, info: OnlineInfo, fx: &mut Effects) {
        if info.resumed {
            return; // pushes were kept during the resumed stream
        }
        let ver = if info.roster_versioning {
            Some(self.state().ver.clone().unwrap_or_default())
        } else {
            None
        };
        fx.request(None, IqKind::Get, fetch_request(ver.as_deref()), FETCH);
    }

    fn on_reply(&mut self, tag: u32, result: IqResult, fx: &mut Effects) {
        if tag != FETCH {
            return;
        }
        match result {
            Ok(Some(el)) => match Roster::try_from(el) {
                Ok(roster) => {
                    let mut state = self.state();
                    state.items = roster
                        .items
                        .iter()
                        .map(RosterItem::from)
                        .filter(|i| i.subscription != "remove")
                        .map(|i| (i.jid.clone(), i))
                        .collect();
                    state.ver = roster.ver.filter(|v| !v.is_empty());
                    let mut e = XmppEvent::new(XmppEventKind::RosterLoaded);
                    e.text = state.ver.clone();
                    fx.events.push(e);
                }
                Err(e) => log::warn!("bad roster result: {e}"),
            },
            // Versioning: unchanged since our version; pushes follow if not.
            Ok(None) => {
                let mut e = XmppEvent::new(XmppEventKind::RosterLoaded);
                e.text = self.state().ver.clone();
                fx.events.push(e);
            }
            Err(e) => log::warn!("roster fetch failed: {e}"),
        }
    }

    fn handle_iq(&mut self, request: &IqRequest<'_>, fx: &mut Effects) -> Option<IqAnswer> {
        if request.kind != IqKind::Set || !request.payload.is("query", ns::ROSTER) || !request.from_account {
            // Pushes from anyone but our own account are refused
            // (service-unavailable from the router), RFC 6121 §2.1.6.
            return None;
        }
        let roster = match Roster::try_from(request.payload.clone()) {
            Ok(r) if r.items.len() == 1 => r,
            _ => {
                return Some(Err(Box::new(tokio_xmpp::parsers::stanza_error::StanzaError::new(
                    tokio_xmpp::parsers::stanza_error::ErrorType::Modify,
                    tokio_xmpp::parsers::stanza_error::DefinedCondition::BadRequest,
                    "en",
                    "a roster push has exactly one item",
                ))))
            }
        };
        let item = RosterItem::from(&roster.items[0]);
        {
            let mut state = self.state();
            if item.subscription == "remove" {
                state.items.remove(&item.jid);
            } else {
                state.items.insert(item.jid.clone(), item.clone());
            }
            if let Some(ver) = roster.ver.filter(|v| !v.is_empty()) {
                state.ver = Some(ver);
            }
        }
        fx.events.push(item.event());
        Some(Ok(None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::router::Router;
    use tokio_xmpp::parsers::iq::Iq;

    fn own() -> BareJid {
        BareJid::new("alice@localhost").unwrap()
    }

    fn setup() -> (Router, Arc<Shared>) {
        let shared = Arc::new(Shared::default());
        (Router::new(vec![Box::new(RosterFeature::new(shared.clone()))]), shared)
    }

    fn push(router: &mut Router, xml: &str) -> (Element, Effects) {
        let el: Element = xml.parse().unwrap();
        let (reply, fx) = router.handle(&Iq::try_from(el).unwrap(), &own(), std::iter::empty()).unwrap();
        (Element::from(reply), fx)
    }

    const RESULT: &str = "<query xmlns='jabber:iq:roster' ver='ver7'>\
        <item jid='bob@localhost' name='Bob' subscription='both'><group>Friends</group><group>Work</group></item>\
        <item jid='carol@localhost' subscription='none' ask='subscribe'/>\
        <item jid='dave@localhost' subscription='from' approved='true'/>\
      </query>";

    #[test]
    fn fetch_on_a_fresh_session_only_with_version_when_supported() {
        let (mut r, shared) = setup();
        let fx = r.on_online(OnlineInfo::default());
        assert_eq!(fx.requests.len(), 1);
        assert!(fx.requests[0].payload.is("query", ns::ROSTER));
        assert_eq!(fx.requests[0].payload.attr("ver"), None, "no versioning offered");

        let fx = r.on_online(OnlineInfo {
            resumed: false,
            roster_versioning: true,
        });
        assert_eq!(fx.requests[0].payload.attr("ver"), Some(""), "first fetch with versioning");
        shared.roster.lock().unwrap().ver = Some("ver7".into());
        let fx = r.on_online(OnlineInfo {
            resumed: false,
            roster_versioning: true,
        });
        assert_eq!(fx.requests[0].payload.attr("ver"), Some("ver7"));

        let resumed = r.on_online(OnlineInfo {
            resumed: true,
            roster_versioning: true,
        });
        assert!(resumed.requests.is_empty());
    }

    #[test]
    fn fetch_result_fills_the_roster() {
        let (mut r, shared) = setup();
        let fx = r.on_online(OnlineInfo::default());
        let fx = r.on_reply(fx.requests[0].feature, FETCH, Ok(Some(RESULT.parse().unwrap())));
        assert_eq!(fx.events.len(), 1);
        assert_eq!(fx.events[0].kind, XmppEventKind::RosterLoaded);
        assert_eq!(fx.events[0].text.as_deref(), Some("ver7"));
        let state = shared.roster.lock().unwrap();
        assert_eq!(state.items.len(), 3);
        let bob = &state.items["bob@localhost"];
        assert_eq!(bob.name.as_deref(), Some("Bob"));
        assert_eq!(bob.subscription, "both");
        assert_eq!(bob.groups, ["Friends", "Work"]);
        assert!(!bob.pending);
        assert!(state.items["carol@localhost"].pending);
        assert!(state.items["dave@localhost"].approved);
    }

    #[test]
    fn empty_result_with_versioning_keeps_the_roster() {
        let (mut r, shared) = setup();
        let fx = r.on_online(OnlineInfo::default());
        let feature = fx.requests[0].feature;
        r.on_reply(feature, FETCH, Ok(Some(RESULT.parse().unwrap())));
        let fx = r.on_reply(feature, FETCH, Ok(None));
        assert_eq!(fx.events[0].kind, XmppEventKind::RosterLoaded);
        assert_eq!(shared.roster.lock().unwrap().items.len(), 3);
    }

    #[test]
    fn pushes_update_the_roster_and_are_answered() {
        let (mut r, shared) = setup();
        let (reply, fx) = push(
            &mut r,
            "<iq xmlns='jabber:client' type='set' id='push1' to='alice@localhost/desk'>\
               <query xmlns='jabber:iq:roster' ver='ver8'>\
                 <item jid='erin@localhost' name='Erin' subscription='none' ask='subscribe'><group>New</group></item>\
               </query></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(reply.attr("id"), Some("push1"));
        let e = &fx.events[0];
        assert_eq!(e.kind, XmppEventKind::RosterItem);
        assert_eq!(e.jid.as_deref(), Some("erin@localhost"));
        assert_eq!(e.text.as_deref(), Some("Erin"));
        assert_eq!(e.subscription.as_deref(), Some("none"));
        assert!(e.pending);
        assert_eq!(e.items, ["New"]);
        assert_eq!(shared.roster.lock().unwrap().ver.as_deref(), Some("ver8"));

        // From our bare JID is fine too; a removal drops the item.
        let (reply, fx) = push(
            &mut r,
            "<iq xmlns='jabber:client' type='set' id='push2' from='alice@localhost'>\
               <query xmlns='jabber:iq:roster'><item jid='erin@localhost' subscription='remove'/></query></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(fx.events[0].subscription.as_deref(), Some("remove"));
        assert!(shared.roster.lock().unwrap().items.is_empty());
    }

    #[test]
    fn pushes_from_others_are_refused_and_ignored() {
        let (mut r, shared) = setup();
        for from in ["mallory@localhost", "alice@localhost/phone", "localhost"] {
            let (reply, fx) = push(
                &mut r,
                &format!(
                    "<iq xmlns='jabber:client' type='set' id='x' from='{from}'>\
                       <query xmlns='jabber:iq:roster'><item jid='evil@localhost' subscription='both'/></query></iq>"
                ),
            );
            assert_eq!(reply.attr("type"), Some("error"), "{from}");
            assert!(fx.events.is_empty());
        }
        assert!(shared.roster.lock().unwrap().items.is_empty());
    }

    #[test]
    fn push_with_two_items_is_a_bad_request() {
        let (mut r, _) = setup();
        let (reply, _) = push(
            &mut r,
            "<iq xmlns='jabber:client' type='set' id='x'><query xmlns='jabber:iq:roster'>\
               <item jid='a@localhost'/><item jid='b@localhost'/></query></iq>",
        );
        assert_eq!(reply.attr("type"), Some("error"));
        assert!(reply.get_child("error", "jabber:client").unwrap().has_child("bad-request", ns::XMPP_STANZAS));
    }

    #[test]
    fn set_and_remove_requests() {
        let jid = BareJid::new("bob@localhost").unwrap();
        let set = set_request(&jid, Some("Bob"), &["Friends".into()]);
        let roster = Roster::try_from(set).unwrap();
        assert_eq!(roster.items[0].jid, jid);
        assert_eq!(roster.items[0].name.as_deref(), Some("Bob"));
        assert_eq!(roster.items[0].groups[0].0, "Friends");
        let remove = Roster::try_from(remove_request(&jid)).unwrap();
        assert_eq!(remove.items[0].subscription, Subscription::Remove);
        assert_eq!(fetch_request(None).attr("ver"), None);
    }
}
