//! Message archive (XEP-0313) with RSM paging (XEP-0059).
//!
//! A query is an IQ set with a fresh `queryid`; the server first sends each
//! archived message wrapped in `<result queryid=… id=…>` inside a
//! `<message/>`, then the IQ result with `<fin/>` (page bounds, whether the
//! end was reached). The worker collects the results for the query (only
//! from the archive it asked: our own account unless an archive JID is
//! given) and returns them with the page, as the same events live messages
//! produce, marked with their archive id (`stanza_id`), time and direction.

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::mam::{Fin, Result_};
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::parsers::ns;

use crate::XmppEvent;

/// Page size when the query asks for 0.
pub const DEFAULT_PAGE: u32 = 50;
/// Largest page asked for.
pub const MAX_PAGE: u32 = 250;

/// Which part of an archive to fetch.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MamQuery {
    /// Only messages with this contact (bare JID); `None` for everything.
    pub with: Option<String>,
    /// Only messages from this time on (Unix milliseconds).
    pub start_ms: Option<u64>,
    /// Only messages up to this time (Unix milliseconds).
    pub end_ms: Option<u64>,
    /// Page forward: messages after this archive id (`stanza_id`). Use the
    /// last id seen to catch up.
    pub after: Option<String>,
    /// Page backward: messages before this archive id. `Some("")` asks for
    /// the last page (the newest messages).
    pub before: Option<String>,
    /// Page size; 0 means [`DEFAULT_PAGE`], at most [`MAX_PAGE`].
    pub max: u32,
}

/// One page of archive results.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MamPage {
    pub query_id: String,
    /// No more pages in the direction asked.
    pub complete: bool,
    /// Archive id of the first and last message of the page: pass `last`
    /// as `after` for the next page forward, `first` as `before` for the
    /// next page backward.
    pub first: Option<String>,
    pub last: Option<String>,
    /// Total number of messages matching the query, if the server says.
    pub count: Option<u32>,
    /// The messages, oldest first, as events (`Message`, `Payload`,
    /// `Correction`, ...), each with `stanza_id` (archive id),
    /// `timestamp_ms` and `outgoing`.
    pub messages: Vec<XmppEvent>,
}

/// XEP-0082 UTC date-time for Unix milliseconds.
pub(crate) fn format_time(ms: u64) -> String {
    let secs = ms / 1000;
    let (days, rem) = ((secs / 86_400) as i64, secs % 86_400);
    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{:03}Z",
        rem / 3600,
        rem % 3600 / 60,
        rem % 60,
        ms % 1000
    )
}

fn text_el(name: &str, ns: &str, text: &str) -> Element {
    Element::builder(name, ns).append(text).build()
}

fn field(var: &str, value: &str) -> Element {
    let mut b = Element::builder("field", ns::DATA_FORMS).attr("var".try_into().expect("valid XML name"), var);
    if var == "FORM_TYPE" {
        b = b.attr("type".try_into().expect("valid XML name"), "hidden");
    }
    b.append(text_el("value", ns::DATA_FORMS, value)).build()
}

/// The `<query/>` for `q`.
pub(crate) fn query_element(query_id: &str, q: &MamQuery) -> Result<Element, String> {
    if q.after.is_some() && q.before.is_some() {
        return Err("a query pages either after or before an id, not both".into());
    }
    let mut form = Element::builder("x", ns::DATA_FORMS)
        .attr("type".try_into().expect("valid XML name"), "submit")
        .build();
    form.append_child(field("FORM_TYPE", ns::MAM));
    if let Some(with) = q.with.as_deref() {
        let jid = Jid::new(with).map_err(|e| format!("invalid JID {with}: {e}"))?;
        form.append_child(field("with", &jid.to_string()));
    }
    if let Some(start) = q.start_ms {
        form.append_child(field("start", &format_time(start)));
    }
    if let Some(end) = q.end_ms {
        form.append_child(field("end", &format_time(end)));
    }
    let max = match q.max {
        0 => DEFAULT_PAGE,
        n => n.min(MAX_PAGE),
    };
    let mut set = Element::builder("set", ns::RSM).build();
    set.append_child(text_el("max", ns::RSM, &max.to_string()));
    if let Some(after) = q.after.as_deref() {
        set.append_child(text_el("after", ns::RSM, after));
    }
    if let Some(before) = q.before.as_deref() {
        set.append_child(text_el("before", ns::RSM, before));
    }
    Ok(Element::builder("query", ns::MAM)
        .attr("queryid".try_into().expect("valid XML name"), query_id)
        .append(form)
        .append(set)
        .build())
}

/// Fills `page` from the IQ result's `<fin/>`.
pub(crate) fn apply_fin(page: &mut MamPage, el: Option<Element>) -> Result<(), String> {
    let el = el.ok_or("archive query result without <fin/>")?;
    let fin = Fin::try_from(el).map_err(|e| format!("bad <fin/>: {e}"))?;
    page.complete = fin.complete;
    page.first = fin.set.first.map(|f| f.item);
    page.last = fin.set.last;
    page.count = fin.set.count.map(|c| c as u32);
    Ok(())
}

/// An archived message pulled out of its `<result/>` wrapper.
pub(crate) struct Archived {
    pub query_id: Option<String>,
    /// The archive's id for it.
    pub id: String,
    pub stamp_ms: Option<u64>,
    pub message: Message,
}

/// The archive result in `m`, if it is one.
pub(crate) fn unwrap_result(m: &Message) -> Option<Archived> {
    let wrapper = m.payloads.iter().find(|p| p.is("result", ns::MAM))?;
    match Result_::try_from(wrapper.clone()) {
        Ok(r) => Some(Archived {
            query_id: r.queryid.map(|q| q.0),
            id: r.id,
            stamp_ms: r
                .forwarded
                .delay
                .as_ref()
                .map(|d| d.stamp.0.timestamp_millis().max(0) as u64),
            message: r.forwarded.message,
        }),
        Err(e) => {
            log::warn!("bad archive result: {e}");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn formats_xep0082_times() {
        assert_eq!(format_time(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(format_time(1_796_724_000_123), "2026-12-08T10:00:00.123Z");
        assert_eq!(format_time(951_782_400_000), "2000-02-29T00:00:00.000Z");
    }

    #[test]
    fn builds_a_query_with_form_and_rsm() {
        let q = MamQuery {
            with: Some("bob@localhost".into()),
            start_ms: Some(0),
            after: Some("A1".into()),
            max: 10,
            ..Default::default()
        };
        let el = query_element("q1", &q).unwrap();
        assert!(el.is("query", ns::MAM));
        assert_eq!(el.attr("queryid"), Some("q1"));
        let form = el.get_child("x", ns::DATA_FORMS).unwrap();
        let vars: Vec<_> = form.children().filter_map(|f| f.attr("var")).collect();
        assert_eq!(vars, ["FORM_TYPE", "with", "start"]);
        let set = el.get_child("set", ns::RSM).unwrap();
        assert_eq!(set.get_child("max", ns::RSM).unwrap().text(), "10");
        assert_eq!(set.get_child("after", ns::RSM).unwrap().text(), "A1");
        // Parses back with xmpp-parsers.
        let parsed = tokio_xmpp::parsers::mam::Query::try_from(el).unwrap();
        assert_eq!(parsed.set.unwrap().after.as_deref(), Some("A1"));

        let last = query_element(
            "q2",
            &MamQuery {
                before: Some(String::new()),
                ..Default::default()
            },
        )
        .unwrap();
        let set = last.get_child("set", ns::RSM).unwrap();
        assert_eq!(set.get_child("before", ns::RSM).unwrap().text(), "");
        assert_eq!(set.get_child("max", ns::RSM).unwrap().text(), "50");

        let both = MamQuery {
            after: Some("a".into()),
            before: Some("b".into()),
            ..Default::default()
        };
        assert!(query_element("q3", &both).is_err());
        let big = MamQuery {
            max: 100_000,
            ..Default::default()
        };
        let el = query_element("q4", &big).unwrap();
        assert_eq!(el.get_child("set", ns::RSM).unwrap().get_child("max", ns::RSM).unwrap().text(), "250");
    }

    #[test]
    fn reads_fin() {
        let mut page = MamPage::default();
        let fin: Element = "<fin xmlns='urn:xmpp:mam:2' complete='true'>\
            <set xmlns='http://jabber.org/protocol/rsm'><first index='0'>A1</first><last>A9</last><count>9</count></set></fin>"
            .parse()
            .unwrap();
        apply_fin(&mut page, Some(fin)).unwrap();
        assert!(page.complete);
        assert_eq!(page.first.as_deref(), Some("A1"));
        assert_eq!(page.last.as_deref(), Some("A9"));
        assert_eq!(page.count, Some(9));
        let empty: Element = "<fin xmlns='urn:xmpp:mam:2'><set xmlns='http://jabber.org/protocol/rsm'><count>0</count></set></fin>"
            .parse()
            .unwrap();
        let mut page = MamPage::default();
        apply_fin(&mut page, Some(empty)).unwrap();
        assert!(!page.complete && page.first.is_none());
        assert!(apply_fin(&mut page, None).is_err());
    }

    #[test]
    fn unwraps_a_result() {
        let m: Element = "<message xmlns='jabber:client' to='alice@localhost/desk'>\
            <result xmlns='urn:xmpp:mam:2' queryid='q1' id='A5'>\
              <forwarded xmlns='urn:xmpp:forward:0'>\
                <delay xmlns='urn:xmpp:delay' stamp='2026-12-08T10:00:00Z'/>\
                <message xmlns='jabber:client' from='bob@localhost/phone' to='alice@localhost' type='chat' id='m1'><body>old</body></message>\
              </forwarded></result></message>"
            .parse()
            .unwrap();
        let a = unwrap_result(&Message::try_from(m).unwrap()).unwrap();
        assert_eq!(a.query_id.as_deref(), Some("q1"));
        assert_eq!(a.id, "A5");
        assert_eq!(a.stamp_ms, Some(1_796_724_000_000));
        assert_eq!(a.message.id.unwrap().0, "m1");
    }
}
