//! Message features that refer to an earlier message, in their plain XMPP
//! forms: corrections (XEP-0308), retractions (XEP-0424), replies
//! (XEP-0461) and reactions (XEP-0444). In encrypted chats the same
//! information travels inside the Skylar envelope instead; these forms are
//! the development path and what other XMPP clients understand.
//!
//! Ids: Skylar sends every message with its id as the XEP-0359 origin id,
//! so the id of the original message is the one to refer to in 1:1 chats.

use tokio_xmpp::jid::Jid;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::ns;

use crate::message::{origin_id, outgoing_chat};
use crate::payload::HINTS;

/// XEP-0424 v0.4 namespace.
pub(crate) const RETRACT: &str = "urn:xmpp:message-retract:1";
/// XEP-0461 namespace.
pub(crate) const REPLY: &str = "urn:xmpp:reply:0";
/// XEP-0428 fallback indication.
pub(crate) const FALLBACK: &str = "urn:xmpp:fallback:0";

/// Largest number of reactions accepted in one message.
pub(crate) const MAX_REACTIONS: usize = 32;

/// Body shown by clients that do not understand retractions (XEP-0424 §4).
const RETRACT_FALLBACK: &str =
    "This person attempted to retract a previous message, but it's unsupported by your client.";

fn attr(name: &str) -> tokio_xmpp::minidom::rxml::NcName {
    name.try_into().expect("valid XML name")
}

/// A correction of message `replaces`: a normal chat message (receipt
/// request, markable, origin id) with `<replace/>`.
pub(crate) fn correction(id: String, to: Jid, replaces: &str, body: String) -> Message {
    let mut m = outgoing_chat(id, to, body);
    m.payloads.push(
        Element::builder("replace", ns::MESSAGE_CORRECT)
            .attr(attr("id"), replaces)
            .build(),
    );
    m
}

/// A reply to message `reply_to` by `author` (its sender, when known).
/// Sent without a fallback quote; receivers that do not know XEP-0461 see
/// the plain body.
pub(crate) fn reply(id: String, to: Jid, body: String, reply_to: &str, author: Option<&Jid>) -> Message {
    let mut m = outgoing_chat(id, to, body);
    let mut b = Element::builder("reply", REPLY).attr(attr("id"), reply_to);
    if let Some(author) = author {
        b = b.attr(attr("to"), author.to_string());
    }
    m.payloads.push(b.build());
    m
}

fn bare_chat(id: String, to: Jid) -> Message {
    let mut m = Message::new_with_type(MessageType::Chat, Some(to));
    m.id = Some(Id(id.clone()));
    m.payloads.push(origin_id(&id));
    m
}

/// A retraction of message `target`, with the fallback body and a store
/// hint so offline devices and the archive get it.
pub(crate) fn retraction(id: String, to: Jid, target: &str) -> Message {
    let mut m = bare_chat(id, to).with_body(Lang(String::new()), RETRACT_FALLBACK.to_owned());
    m.payloads.push(Element::builder("retract", RETRACT).attr(attr("id"), target).build());
    m.payloads.push(
        Element::builder("fallback", FALLBACK)
            .attr(attr("for"), RETRACT)
            .build(),
    );
    m.payloads.push(Element::builder("store", HINTS).build());
    m
}

/// Checks and normalises reactions: non-empty, short, unique, at most
/// [`MAX_REACTIONS`].
pub(crate) fn check_reactions(emojis: &[String]) -> Result<Vec<String>, String> {
    if emojis.len() > MAX_REACTIONS {
        return Err(format!("at most {MAX_REACTIONS} reactions"));
    }
    let mut out: Vec<String> = Vec::new();
    for e in emojis {
        let e = e.trim();
        if e.is_empty() || e.chars().count() > 16 {
            return Err(format!("not a reaction: {e:?}"));
        }
        if !out.iter().any(|o| o == e) {
            out.push(e.to_owned());
        }
    }
    Ok(out)
}

/// Our full set of reactions to message `target` (empty removes them).
pub(crate) fn reaction(id: String, to: Jid, target: &str, emojis: &[String]) -> Message {
    let mut m = bare_chat(id, to);
    let mut b = Element::builder("reactions", ns::REACTIONS).attr(attr("id"), target);
    for e in emojis {
        b = b.append(Element::builder("reaction", ns::REACTIONS).append(e.as_str()).build());
    }
    m.payloads.push(b.build());
    m.payloads.push(Element::builder("store", HINTS).build());
    m
}

/// What an incoming message does to an earlier one.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Edit {
    None,
    Correction { replaces: String },
    Retraction { target: String },
    Reaction { target: String, emojis: Vec<String> },
    Reply { to_id: String, author: Option<String> },
}

pub(crate) fn parse(m: &Message) -> Edit {
    let find = |name: &str, ns: &str| m.payloads.iter().find(|p| p.is(name, ns));
    if let Some(r) = find("retract", RETRACT).and_then(|r| r.attr("id")) {
        return Edit::Retraction { target: r.to_owned() };
    }
    if let Some(r) = find("reactions", ns::REACTIONS) {
        if let Some(target) = r.attr("id") {
            let emojis: Vec<String> = r
                .children()
                .filter(|c| c.is("reaction", ns::REACTIONS))
                .map(|c| c.text().trim().to_owned())
                .filter(|e| !e.is_empty())
                .take(MAX_REACTIONS)
                .collect();
            return Edit::Reaction {
                target: target.to_owned(),
                emojis: check_reactions(&emojis).unwrap_or_default(),
            };
        }
    }
    if let Some(r) = find("replace", ns::MESSAGE_CORRECT).and_then(|r| r.attr("id")) {
        return Edit::Correction { replaces: r.to_owned() };
    }
    if let Some(r) = find("reply", REPLY) {
        if let Some(id) = r.attr("id") {
            return Edit::Reply {
                to_id: id.to_owned(),
                author: r.attr("to").map(str::to_owned),
            };
        }
    }
    Edit::None
}

/// The body without its XEP-0461 fallback quote (XEP-0428 ranges count
/// Unicode code points).
pub(crate) fn strip_reply_fallback(m: &Message, body: &str) -> String {
    let Some(fallback) = m
        .payloads
        .iter()
        .find(|p| p.is("fallback", FALLBACK) && p.attr("for") == Some(REPLY))
    else {
        return body.to_owned();
    };
    let chars: Vec<char> = body.chars().collect();
    let mut keep = vec![true; chars.len()];
    for range in fallback.children().filter(|c| c.is("body", FALLBACK)) {
        let start = range.attr("start").and_then(|s| s.parse::<usize>().ok()).unwrap_or(0);
        let end = range
            .attr("end")
            .and_then(|s| s.parse::<usize>().ok())
            .unwrap_or(chars.len())
            .min(chars.len());
        for k in keep.iter_mut().take(end).skip(start) {
            *k = false;
        }
    }
    chars
        .iter()
        .zip(keep)
        .filter_map(|(c, k)| k.then_some(*c))
        .collect::<String>()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn jid(s: &str) -> Jid {
        Jid::new(s).unwrap()
    }

    fn msg(xml: &str) -> Message {
        Message::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    #[test]
    fn correction_round_trips() {
        let m = correction("c1".into(), jid("bob@localhost"), "m1", "fixed".into());
        assert_eq!(m.bodies[&Lang(String::new())], "fixed");
        assert_eq!(parse(&m), Edit::Correction { replaces: "m1".into() });
        assert!(m.payloads.iter().any(|p| p.is("origin-id", ns::SID)));
    }

    #[test]
    fn retraction_round_trips_with_fallback_and_store_hint() {
        let m = retraction("r1".into(), jid("bob@localhost"), "m1");
        assert_eq!(parse(&m), Edit::Retraction { target: "m1".into() });
        assert!(m.payloads.iter().any(|p| p.is("fallback", FALLBACK) && p.attr("for") == Some(RETRACT)));
        assert!(m.payloads.iter().any(|p| p.is("store", HINTS)));
        assert!(!m.bodies.is_empty(), "fallback body for old clients");
    }

    #[test]
    fn reactions_round_trip_and_are_checked() {
        let emojis = check_reactions(&["👍".into(), " ❤️ ".into(), "👍".into()]).unwrap();
        assert_eq!(emojis, ["👍", "❤️"]);
        let m = reaction("x1".into(), jid("bob@localhost"), "m1", &emojis);
        assert_eq!(
            parse(&m),
            Edit::Reaction {
                target: "m1".into(),
                emojis: emojis.clone()
            }
        );
        let none = reaction("x2".into(), jid("bob@localhost"), "m1", &[]);
        assert_eq!(
            parse(&none),
            Edit::Reaction {
                target: "m1".into(),
                emojis: vec![]
            }
        );
        assert!(check_reactions(&["".into()]).is_err());
        assert!(check_reactions(&vec!["a".to_string(); MAX_REACTIONS + 1]).is_err());
    }

    #[test]
    fn reply_round_trips() {
        let m = reply("y1".into(), jid("bob@localhost"), "sure".into(), "m1", Some(&jid("bob@localhost/phone")));
        assert_eq!(
            parse(&m),
            Edit::Reply {
                to_id: "m1".into(),
                author: Some("bob@localhost/phone".into())
            }
        );
    }

    #[test]
    fn reply_fallback_quote_is_stripped() {
        // A quote of 40 code points (the emoji is one).
        let m = msg(
            "<message xmlns='jabber:client' from='bob@localhost/p' type='chat' id='y2'>\
               <body>&gt; Anna wrote:\n&gt; We should bake a cake 🎂\nGreat idea!</body>\
               <reply xmlns='urn:xmpp:reply:0' to='anna@localhost/laptop' id='m0'/>\
               <fallback xmlns='urn:xmpp:fallback:0' for='urn:xmpp:reply:0'><body start='0' end='40'/></fallback>\
             </message>",
        );
        let body = m.bodies[&Lang(String::new())].clone();
        assert_eq!(strip_reply_fallback(&m, &body), "Great idea!");
        let plain = msg("<message xmlns='jabber:client' type='chat'><body>hello</body></message>");
        assert_eq!(strip_reply_fallback(&plain, "hello"), "hello");
    }

    #[test]
    fn foreign_fixtures_parse() {
        let c = msg(
            "<message xmlns='jabber:client' type='chat' id='good'><body>But soft, what light</body>\
               <replace id='bad1' xmlns='urn:xmpp:message-correct:0'/></message>",
        );
        assert_eq!(parse(&c), Edit::Correction { replaces: "bad1".into() });
        let r = msg(
            "<message xmlns='jabber:client' type='chat' id='rx'>\
               <reactions id='744f6e18' xmlns='urn:xmpp:reactions:0'><reaction>🐢</reaction><reaction>👋</reaction></reactions>\
               <store xmlns='urn:xmpp:hints'/></message>",
        );
        assert_eq!(
            parse(&r),
            Edit::Reaction {
                target: "744f6e18".into(),
                emojis: vec!["🐢".into(), "👋".into()]
            }
        );
        let x = msg(
            "<message xmlns='jabber:client' type='chat' id='retract-message-1'>\
               <retract id='origin-id-1' xmlns='urn:xmpp:message-retract:1'/>\
               <fallback xmlns='urn:xmpp:fallback:0' for='urn:xmpp:message-retract:1'/>\
               <body>This person attempted to retract a previous message, but it's unsupported by your client.</body>\
             </message>",
        );
        assert_eq!(parse(&x), Edit::Retraction { target: "origin-id-1".into() });
    }
}
