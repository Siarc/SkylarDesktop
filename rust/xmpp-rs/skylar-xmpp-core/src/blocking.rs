//! Blocking (XEP-0191): read the blocklist, block and unblock JIDs, and
//! the server's pushes when the list changes (also from our other devices).

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::blocking::{Block, BlocklistResult, Unblock};
use tokio_xmpp::parsers::ns;

use crate::iq::IqKind;
use crate::router::{Effects, Feature, IqAnswer, IqRequest};
use crate::{XmppEvent, XmppEventKind};

/// `<blocklist/>` request.
pub(crate) fn blocklist_request() -> Element {
    Element::builder("blocklist", ns::BLOCKING).build()
}

/// The JIDs of a blocklist result.
pub(crate) fn parse_blocklist(el: Option<Element>) -> Result<Vec<String>, String> {
    let Some(el) = el else { return Ok(vec![]) };
    BlocklistResult::try_from(el)
        .map(|r| r.items.iter().map(ToString::to_string).collect())
        .map_err(|e| format!("bad blocklist: {e}"))
}

/// `<block>` (when `block`) or `<unblock>` with these JIDs. An empty
/// unblock list unblocks everyone.
pub(crate) fn change_request(block: bool, jids: Vec<Jid>) -> Element {
    if block {
        Block { items: jids }.into()
    } else {
        Unblock { items: jids }.into()
    }
}

pub(crate) struct BlockingFeature;

impl Feature for BlockingFeature {
    fn handle_iq(&mut self, request: &IqRequest<'_>, fx: &mut Effects) -> Option<IqAnswer> {
        if request.kind != IqKind::Set || !request.from_account {
            return None;
        }
        let p = request.payload;
        let (kind, items) = if p.is("block", ns::BLOCKING) {
            (XmppEventKind::Blocked, Block::try_from(p.clone()).ok()?.items)
        } else if p.is("unblock", ns::BLOCKING) {
            (XmppEventKind::Unblocked, Unblock::try_from(p.clone()).ok()?.items)
        } else {
            return None;
        };
        let mut e = XmppEvent::new(kind);
        e.items = items.iter().map(ToString::to_string).collect();
        fx.events.push(e);
        Some(Ok(None))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::router::Router;
    use tokio_xmpp::jid::BareJid;
    use tokio_xmpp::parsers::iq::Iq;

    fn push(xml: &str) -> (Element, Effects) {
        let mut r = Router::new(vec![Box::new(BlockingFeature)]);
        let el: Element = xml.parse().unwrap();
        let own = BareJid::new("alice@localhost").unwrap();
        let (reply, fx) = r.handle(&Iq::try_from(el).unwrap(), &own, std::iter::empty()).unwrap();
        (Element::from(reply), fx)
    }

    #[test]
    fn block_push_becomes_an_event() {
        let (reply, fx) = push(
            "<iq xmlns='jabber:client' type='set' id='b1' to='alice@localhost/desk'>\
               <block xmlns='urn:xmpp:blocking'><item jid='spam@localhost'/><item jid='junk.example'/></block></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(fx.events[0].kind, XmppEventKind::Blocked);
        assert_eq!(fx.events[0].items, ["spam@localhost", "junk.example"]);
    }

    #[test]
    fn unblock_all_push_has_no_items() {
        let (reply, fx) = push(
            "<iq xmlns='jabber:client' type='set' id='u1' from='alice@localhost'><unblock xmlns='urn:xmpp:blocking'/></iq>",
        );
        assert_eq!(reply.attr("type"), Some("result"));
        assert_eq!(fx.events[0].kind, XmppEventKind::Unblocked);
        assert!(fx.events[0].items.is_empty());
    }

    #[test]
    fn pushes_from_others_are_refused() {
        let (reply, fx) = push(
            "<iq xmlns='jabber:client' type='set' id='b2' from='mallory@localhost/x'>\
               <block xmlns='urn:xmpp:blocking'><item jid='bob@localhost'/></block></iq>",
        );
        assert_eq!(reply.attr("type"), Some("error"));
        assert!(fx.events.is_empty());
    }

    #[test]
    fn requests_and_results() {
        assert!(blocklist_request().is("blocklist", ns::BLOCKING));
        let result: Element = "<blocklist xmlns='urn:xmpp:blocking'><item jid='a@localhost'/><item jid='b@localhost/r'/></blocklist>"
            .parse()
            .unwrap();
        assert_eq!(parse_blocklist(Some(result)).unwrap(), ["a@localhost", "b@localhost/r"]);
        assert!(parse_blocklist(None).unwrap().is_empty());
        let block = change_request(true, vec![Jid::new("a@localhost").unwrap()]);
        assert!(block.is("block", ns::BLOCKING));
        assert_eq!(block.children().next().unwrap().attr("jid"), Some("a@localhost"));
        assert!(change_request(false, vec![]).is("unblock", ns::BLOCKING));
    }
}
