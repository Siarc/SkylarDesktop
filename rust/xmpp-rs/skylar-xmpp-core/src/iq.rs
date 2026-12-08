//! Outgoing IQ requests: ids, pending replies, timeouts and typed errors.
//!
//! tokio-xmpp's own tracker lives in its private `Client` layer and has no
//! timeouts, so the core keeps its own: every request gets a fresh id, a
//! deadline and a channel for the reply. Replies are matched on id *and*
//! sender, so another entity cannot answer a request it never received.

use std::collections::HashMap;
use std::fmt;
use std::time::{Duration, Instant};

use tokio::sync::oneshot;
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::iq::Iq;
use tokio_xmpp::parsers::stanza_error::StanzaError;

/// Default time to wait for a reply.
pub const DEFAULT_IQ_TIMEOUT: Duration = Duration::from_secs(15);

/// `get` reads, `set` changes (RFC 6120 §8.2.3).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IqKind {
    Get,
    Set,
}

/// Why an IQ request did not produce a result.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum IqError {
    /// No reply arrived within the timeout.
    Timeout,
    /// The other side replied with `<error/>`: `error_type` is `cancel`,
    /// `continue`, `modify`, `auth` or `wait`; `condition` the RFC 6120
    /// condition, e.g. `service-unavailable`.
    Stanza {
        error_type: String,
        condition: String,
        text: Option<String>,
    },
    /// The session closed before a reply arrived.
    Closed,
    /// The request could not be built (bad JID or payload).
    Invalid(String),
    /// The reply arrived but is not what the request asked for.
    BadReply(String),
}

impl fmt::Display for IqError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            IqError::Timeout => f.write_str("no reply in time"),
            IqError::Stanza {
                error_type,
                condition,
                text,
            } => {
                write!(f, "{condition} ({error_type})")?;
                if let Some(text) = text {
                    write!(f, ": {text}")?;
                }
                Ok(())
            }
            IqError::Closed => f.write_str("session is closed"),
            IqError::Invalid(why) => write!(f, "invalid request: {why}"),
            IqError::BadReply(why) => write!(f, "unexpected reply: {why}"),
        }
    }
}

impl std::error::Error for IqError {}

/// Kebab-case name of an xso-derived value, e.g. `ServiceUnavailable` →
/// `service-unavailable`, taken from its XML form.
fn xml_name(el: &Element) -> String {
    el.name().to_owned()
}

impl From<&StanzaError> for IqError {
    fn from(e: &StanzaError) -> Self {
        let el = Element::from(e.clone());
        let error_type = el.attr("type").unwrap_or("cancel").to_owned();
        let condition = el
            .children()
            .find(|c| c.ns() == tokio_xmpp::parsers::ns::XMPP_STANZAS && c.name() != "text")
            .map(xml_name)
            .unwrap_or_else(|| "undefined-condition".into());
        let text = e.texts.values().next().cloned();
        IqError::Stanza {
            error_type,
            condition,
            text,
        }
    }
}

pub(crate) type IqResult = Result<Option<Element>, IqError>;

struct Pending {
    to: Option<Jid>,
    reply: oneshot::Sender<IqResult>,
    sent_at: Instant,
    deadline: Instant,
}

/// Who we are, to check that a reply really comes from where the request
/// went.
#[derive(Debug, Clone)]
pub(crate) struct Own {
    pub bare: BareJid,
    pub full: Option<Jid>,
}

impl Own {
    fn is_self_or_server(&self, from: &Jid) -> bool {
        from.to_bare() == self.bare
            || (from.node().is_none()
                && from.resource().is_none()
                && from.domain() == self.bare.domain())
    }
}

pub(crate) struct IqTracker {
    pending: HashMap<String, Pending>,
    counter: u64,
    prefix: String,
}

impl IqTracker {
    pub(crate) fn new() -> Self {
        let seed = crate::backoff::Jitter::from_clock().next_u64();
        Self {
            pending: HashMap::new(),
            counter: 0,
            prefix: format!("skiq-{:x}", seed & 0xffff_ffff),
        }
    }

    fn next_id(&mut self) -> String {
        self.counter += 1;
        format!("{}-{}", self.prefix, self.counter)
    }

    /// Builds the request stanza and starts tracking it.
    pub(crate) fn request(
        &mut self,
        to: Option<Jid>,
        kind: IqKind,
        payload: Element,
        timeout: Duration,
        now: Instant,
    ) -> (Iq, oneshot::Receiver<IqResult>) {
        let id = self.next_id();
        let (tx, rx) = oneshot::channel();
        self.pending.insert(
            id.clone(),
            Pending {
                to: to.clone(),
                reply: tx,
                sent_at: now,
                deadline: now + timeout,
            },
        );
        let iq = match kind {
            IqKind::Get => Iq::Get {
                from: None,
                to,
                id,
                payload,
            },
            IqKind::Set => Iq::Set {
                from: None,
                to,
                id,
                payload,
            },
        };
        (iq, rx)
    }

    fn sender_matches(expected: &Option<Jid>, from: &Option<Jid>, own: &Own) -> bool {
        match (expected, from) {
            // To our own account or the server: the reply may carry no
            // `from`, our JID, or the server's domain (RFC 6120 §10.3.3).
            (None, None) => true,
            (None, Some(from)) => own.is_self_or_server(from),
            (Some(to), None) => to.to_bare() == own.bare && to.resource().is_none(),
            (Some(to), Some(from)) => {
                to == from || (to.to_bare() == own.bare && to.resource().is_none() && own.is_self_or_server(from))
            }
        }
    }

    /// Delivers a `result` or `error` IQ to its request. Returns false when
    /// it answers nothing we asked (it is then ignored, never answered).
    pub(crate) fn handle_reply(&mut self, iq: Iq, own: &Own) -> bool {
        let (from, id) = (iq.from().cloned(), iq.id().to_owned());
        let Some(pending) = self.pending.get(&id) else {
            return false;
        };
        if !Self::sender_matches(&pending.to, &from, own) {
            log::warn!("ignoring IQ reply {id} from unexpected sender {from:?}");
            return false;
        }
        let pending = self.pending.remove(&id).expect("checked above");
        let result = match iq {
            Iq::Result { payload, .. } => Ok(payload),
            Iq::Error { error, .. } => Err(IqError::from(&error)),
            Iq::Get { .. } | Iq::Set { .. } => return false,
        };
        let _ = pending.reply.send(result);
        true
    }

    /// Fails every request whose deadline passed. Returns how many.
    pub(crate) fn expire(&mut self, now: Instant) -> usize {
        let expired: Vec<String> = self
            .pending
            .iter()
            .filter(|(_, p)| p.deadline <= now || p.reply.is_closed())
            .map(|(id, _)| id.clone())
            .collect();
        for id in &expired {
            if let Some(p) = self.pending.remove(id) {
                let _ = p.reply.send(Err(IqError::Timeout));
            }
        }
        expired.len()
    }

    /// When the oldest unanswered request was sent.
    pub(crate) fn oldest(&self) -> Option<Instant> {
        self.pending.values().map(|p| p.sent_at).min()
    }

    /// Pushes the age clock of every pending request to `now` (after a
    /// reconnect, so the time offline does not count as lag).
    pub(crate) fn restart_clocks(&mut self, now: Instant) {
        for p in self.pending.values_mut() {
            p.sent_at = p.sent_at.max(now);
        }
    }

    pub(crate) fn fail_all(&mut self, error: IqError) {
        for (_, p) in self.pending.drain() {
            let _ = p.reply.send(Err(error.clone()));
        }
    }

    #[cfg(test)]
    pub(crate) fn len(&self) -> usize {
        self.pending.len()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio_xmpp::parsers::ping::Ping;
    use tokio_xmpp::parsers::stanza_error::{DefinedCondition, ErrorType};

    fn own() -> Own {
        Own {
            bare: BareJid::new("alice@localhost").unwrap(),
            full: Some(Jid::new("alice@localhost/desk").unwrap()),
        }
    }

    fn jid(s: &str) -> Jid {
        Jid::new(s).unwrap()
    }

    fn ping() -> Element {
        Ping.into()
    }

    #[test]
    fn result_reaches_the_caller() {
        let mut t = IqTracker::new();
        let now = Instant::now();
        let (iq, mut rx) = t.request(Some(jid("localhost")), IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, now);
        let id = iq.id().to_owned();
        let el = Element::from(iq);
        assert_eq!(el.attr("type"), Some("get"));
        assert_eq!(el.attr("to"), Some("localhost"));

        let reply = Iq::Result {
            from: Some(jid("localhost")),
            to: None,
            id,
            payload: None,
        };
        assert!(t.handle_reply(reply, &own()));
        assert_eq!(rx.try_recv().unwrap(), Ok(None));
        assert_eq!(t.len(), 0);
    }

    #[test]
    fn ids_are_unique() {
        let mut t = IqTracker::new();
        let now = Instant::now();
        let (a, _ra) = t.request(None, IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, now);
        let (b, _rb) = t.request(None, IqKind::Set, ping(), DEFAULT_IQ_TIMEOUT, now);
        assert_ne!(a.id(), b.id());
        assert_eq!(Element::from(b).attr("type"), Some("set"));
    }

    #[test]
    fn error_reply_is_typed() {
        let mut t = IqTracker::new();
        let (iq, mut rx) = t.request(Some(jid("bob@localhost/phone")), IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, Instant::now());
        let reply = Iq::Error {
            from: Some(jid("bob@localhost/phone")),
            to: None,
            id: iq.id().to_owned(),
            error: StanzaError::new(ErrorType::Cancel, DefinedCondition::ServiceUnavailable, "en", "nope"),
            payload: None,
        };
        assert!(t.handle_reply(reply, &own()));
        assert_eq!(
            rx.try_recv().unwrap(),
            Err(IqError::Stanza {
                error_type: "cancel".into(),
                condition: "service-unavailable".into(),
                text: Some("nope".into()),
            })
        );
    }

    #[test]
    fn reply_from_someone_else_is_ignored() {
        let mut t = IqTracker::new();
        let (iq, mut rx) = t.request(Some(jid("bob@localhost/phone")), IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, Instant::now());
        let spoofed = Iq::Result {
            from: Some(jid("mallory@localhost/x")),
            to: None,
            id: iq.id().to_owned(),
            payload: None,
        };
        assert!(!t.handle_reply(spoofed, &own()));
        assert!(rx.try_recv().is_err(), "still pending");
        assert_eq!(t.len(), 1);
    }

    #[test]
    fn replies_to_account_requests_may_omit_from() {
        let mut t = IqTracker::new();
        let now = Instant::now();
        for from in [None, Some(jid("alice@localhost")), Some(jid("localhost"))] {
            let (iq, mut rx) = t.request(None, IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, now);
            let reply = Iq::Result {
                from,
                to: None,
                id: iq.id().to_owned(),
                payload: None,
            };
            assert!(t.handle_reply(reply, &own()));
            assert!(rx.try_recv().unwrap().is_ok());
        }
        let (iq, _rx) = t.request(None, IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, now);
        let foreign = Iq::Result {
            from: Some(jid("evil.example")),
            to: None,
            id: iq.id().to_owned(),
            payload: None,
        };
        assert!(!t.handle_reply(foreign, &own()));
    }

    #[test]
    fn unknown_ids_are_ignored() {
        let mut t = IqTracker::new();
        let stray = Iq::Result {
            from: None,
            to: None,
            id: "nobody-asked".into(),
            payload: None,
        };
        assert!(!t.handle_reply(stray, &own()));
    }

    #[test]
    fn requests_time_out() {
        let mut t = IqTracker::new();
        let now = Instant::now();
        let (_a, mut short) = t.request(None, IqKind::Get, ping(), Duration::from_secs(1), now);
        let (_b, mut long) = t.request(None, IqKind::Get, ping(), Duration::from_secs(15), now);
        assert_eq!(t.oldest(), Some(now));
        assert_eq!(t.expire(now + Duration::from_millis(500)), 0);
        assert_eq!(t.expire(now + Duration::from_secs(2)), 1);
        assert_eq!(short.try_recv().unwrap(), Err(IqError::Timeout));
        assert!(long.try_recv().is_err());
        t.fail_all(IqError::Closed);
        assert_eq!(long.try_recv().unwrap(), Err(IqError::Closed));
    }

    #[test]
    fn abandoned_requests_are_dropped() {
        let mut t = IqTracker::new();
        let (_iq, rx) = t.request(None, IqKind::Get, ping(), DEFAULT_IQ_TIMEOUT, Instant::now());
        drop(rx);
        assert_eq!(t.expire(Instant::now()), 1);
    }

    #[test]
    fn error_display_is_readable() {
        let e = IqError::Stanza {
            error_type: "cancel".into(),
            condition: "item-not-found".into(),
            text: None,
        };
        assert_eq!(e.to_string(), "item-not-found (cancel)");
        assert_eq!(IqError::Timeout.to_string(), "no reply in time");
    }
}
