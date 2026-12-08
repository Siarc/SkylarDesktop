//! Outgoing messages the server has not acknowledged yet (XEP-0198).
//!
//! tokio-xmpp re-sends unacked stanzas when a stream is *resumed*. When
//! resumption fails and a fresh session starts, it silently drops them. The
//! outbox closes that gap: every chat message (and every custom payload sent
//! with `outbox: true`) stays here until the server acks it, and after a fresh
//! session, or a restart from a restored outbox, it is sent again with the
//! same id. Receivers drop the copy by id (see `message::Dedup`).

use std::time::Instant;

use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::message::Message;
use tokio_xmpp::stanzastream::{StanzaStage, StanzaToken};

/// Give up on a message after this many sends.
pub(crate) const MAX_ATTEMPTS: u32 = 10;

/// One unacknowledged outgoing message, in a form the app can store and hand
/// back after a restart (`XmppSession::restore_outbox`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OutboxEntry {
    /// The message id; a re-send keeps it.
    pub id: String,
    /// Recipient JID.
    pub to: String,
    /// The complete `<message/>` stanza as XML, exactly as it is re-sent.
    pub stanza: String,
    /// When it was first queued, in Unix milliseconds.
    pub created_ms: u64,
    /// How many times it has been sent.
    pub attempts: u32,
}

impl OutboxEntry {
    pub(crate) fn new(id: String, message: &Message, now_ms: u64) -> Self {
        Self {
            id,
            to: message.to.as_ref().map(ToString::to_string).unwrap_or_default(),
            stanza: String::from(&Element::from(message.clone())),
            created_ms: now_ms,
            attempts: 1,
        }
    }

    /// Parses the stored stanza back into a message, checking that it is
    /// what it claims to be (same id and recipient).
    pub(crate) fn message(&self) -> Result<Message, String> {
        let el: Element = self.stanza.parse().map_err(|e| format!("bad outbox stanza: {e}"))?;
        let m = Message::try_from(el).map_err(|e| format!("bad outbox stanza: {e}"))?;
        if m.id.as_ref().map(|i| i.0.as_str()) != Some(self.id.as_str()) {
            return Err("outbox stanza id does not match its entry".into());
        }
        if m.to.as_ref().map(ToString::to_string).unwrap_or_default() != self.to {
            return Err("outbox stanza recipient does not match its entry".into());
        }
        Ok(m)
    }
}

/// Where a sent stanza is, as far as the stream knows.
pub(crate) trait Progress {
    fn stage(&self) -> StanzaStage;
}

impl Progress for StanzaToken {
    fn stage(&self) -> StanzaStage {
        StanzaStage::from(&self.state())
    }
}

struct Tracked<T> {
    entry: OutboxEntry,
    /// None for entries restored from a previous run (never sent by us).
    token: Option<T>,
    /// When it was last written while online; for the "acks lag" signal.
    sent_at: Option<Instant>,
}

pub(crate) struct Outbox<T: Progress = StanzaToken> {
    entries: Vec<Tracked<T>>,
}

impl<T: Progress> Default for Outbox<T> {
    fn default() -> Self {
        Self { entries: Vec::new() }
    }
}

/// What a fresh session should do with the outbox.
pub(crate) struct Resend {
    pub send: Vec<(String, Message)>,
    /// Entries dropped: too many attempts, or a stored stanza that no longer
    /// parses. The app should mark them failed.
    pub give_up: Vec<String>,
}

impl<T: Progress> Outbox<T> {
    #[cfg(test)]
    pub(crate) fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub(crate) fn contains(&self, id: &str) -> bool {
        self.entries.iter().any(|t| t.entry.id == id)
    }

    /// Adds entries from a previous run; ids already present are skipped.
    /// Returns how many were added.
    pub(crate) fn restore(&mut self, entries: Vec<OutboxEntry>) -> usize {
        let mut added = 0;
        for entry in entries {
            if !self.contains(&entry.id) {
                self.entries.push(Tracked {
                    entry,
                    token: None,
                    sent_at: None,
                });
                added += 1;
            }
        }
        added
    }

    pub(crate) fn add(&mut self, entry: OutboxEntry, token: Option<T>, sent_at: Option<Instant>) {
        self.entries.retain(|t| t.entry.id != entry.id);
        self.entries.push(Tracked { entry, token, sent_at });
    }

    /// The server acked `id`. True when it was in the outbox.
    pub(crate) fn acked(&mut self, id: &str) -> bool {
        let before = self.entries.len();
        self.entries.retain(|t| t.entry.id != id);
        before != self.entries.len()
    }

    pub(crate) fn snapshot(&self) -> Vec<OutboxEntry> {
        self.entries.iter().map(|t| t.entry.clone()).collect()
    }

    /// Picks the entries to send again on a fresh (not resumed) session.
    ///
    /// An entry whose stanza is still queued locally (never written to a
    /// stream) goes out on the new stream by itself, so it is skipped. One
    /// that was written but not acked, failed, or was restored from disk is
    /// sent again. If a stanza was written to the new stream just before
    /// this runs, it goes out twice; receivers drop the copy by id.
    pub(crate) fn take_resend(&mut self, restored_only: bool) -> Resend {
        let mut send = Vec::new();
        let mut give_up = Vec::new();
        self.entries.retain_mut(|t| {
            let stage = t.token.as_ref().map(Progress::stage);
            match stage {
                Some(StanzaStage::Queued) => return true,
                Some(StanzaStage::Acked) => return false,
                // Only entries restored from disk (never sent this run).
                Some(_) if restored_only => return true,
                _ => {}
            }
            if t.entry.attempts >= MAX_ATTEMPTS {
                give_up.push(t.entry.id.clone());
                return false;
            }
            match t.entry.message() {
                Ok(m) => {
                    t.entry.attempts += 1;
                    t.token = None;
                    t.sent_at = None;
                    send.push((t.entry.id.clone(), m));
                    true
                }
                Err(e) => {
                    log::warn!("dropping outbox entry {}: {e}", t.entry.id);
                    give_up.push(t.entry.id.clone());
                    false
                }
            }
        });
        Resend { send, give_up }
    }

    /// Attaches the token of a (re-)send.
    pub(crate) fn sent(&mut self, id: &str, token: T, now: Option<Instant>) {
        if let Some(t) = self.entries.iter_mut().find(|t| t.entry.id == id) {
            t.token = Some(token);
            t.sent_at = now;
        }
    }

    /// When the oldest message written while online was sent, if it is
    /// still unacked.
    pub(crate) fn oldest_unacked(&self) -> Option<Instant> {
        self.entries
            .iter()
            .filter(|t| matches!(t.token.as_ref().map(Progress::stage), Some(StanzaStage::Sent)))
            .filter_map(|t| t.sent_at)
            .min()
    }

    /// Restarts the lag clock of entries written before a reconnect (the
    /// stream resent them; time offline is not lag).
    pub(crate) fn restart_clocks(&mut self, now: Instant) {
        for t in &mut self.entries {
            if let Some(at) = t.sent_at.as_mut() {
                *at = (*at).max(now);
            } else if t.token.is_some() {
                t.sent_at = Some(now);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::rc::Rc;
    use tokio_xmpp::jid::Jid;

    #[derive(Clone)]
    struct FakeToken(Rc<Cell<StanzaStage>>);

    impl Progress for FakeToken {
        fn stage(&self) -> StanzaStage {
            self.0.get()
        }
    }

    fn token(stage: StanzaStage) -> FakeToken {
        FakeToken(Rc::new(Cell::new(stage)))
    }

    fn entry(id: &str) -> OutboxEntry {
        let m = crate::message::outgoing_chat(id.into(), Jid::new("bob@localhost").unwrap(), format!("text {id}"));
        OutboxEntry::new(id.into(), &m, 1_700_000_000_000)
    }

    #[test]
    fn entry_round_trips_through_xml() {
        let e = entry("m1");
        assert_eq!(e.to, "bob@localhost");
        assert!(e.stanza.contains("text m1"));
        let m = e.message().unwrap();
        assert_eq!(m.id.unwrap().0, "m1");
        assert_eq!(m.bodies.values().next().map(|b| b.as_str()), Some("text m1"));
    }

    #[test]
    fn tampered_entries_are_rejected() {
        let mut e = entry("m1");
        e.id = "other".into();
        assert!(e.message().is_err());
        let mut e = entry("m1");
        e.to = "mallory@localhost".into();
        assert!(e.message().is_err());
        let mut e = entry("m1");
        e.stanza = "<garbage".into();
        assert!(e.message().is_err());
    }

    #[test]
    fn acked_messages_leave_the_outbox() {
        let mut o = Outbox::<FakeToken>::default();
        o.add(entry("m1"), Some(token(StanzaStage::Sent)), None);
        o.add(entry("m2"), Some(token(StanzaStage::Sent)), None);
        assert!(o.acked("m1"));
        assert!(!o.acked("m1"), "second ack is a no-op");
        assert_eq!(o.snapshot().iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), ["m2"]);
    }

    #[test]
    fn fresh_session_resends_written_but_unacked_messages() {
        let mut o = Outbox::<FakeToken>::default();
        let sent = token(StanzaStage::Sent);
        o.add(entry("written"), Some(sent.clone()), None);
        o.add(entry("queued"), Some(token(StanzaStage::Queued)), None);
        o.add(entry("failed"), Some(token(StanzaStage::Failed)), None);
        o.add(entry("dropped"), Some(token(StanzaStage::Dropped)), None);
        o.add(entry("acked"), Some(token(StanzaStage::Acked)), None);

        let r = o.take_resend(false);
        let ids: Vec<_> = r.send.iter().map(|(id, _)| id.as_str()).collect();
        assert_eq!(ids, ["written", "failed", "dropped"]);
        assert!(r.give_up.is_empty());
        // The queued one stays, the acked one is gone; resent ones count up.
        let snap = o.snapshot();
        assert_eq!(snap.iter().map(|e| e.id.as_str()).collect::<Vec<_>>(), ["written", "queued", "failed", "dropped"]);
        assert_eq!(snap[0].attempts, 2);
        assert_eq!(snap[1].attempts, 1);
        // The re-sent stanza keeps its id.
        assert_eq!(r.send[0].1.id.as_ref().unwrap().0, "written");

        // Until the re-send gets a token, a second fresh session sends again.
        let r = o.take_resend(false);
        assert_eq!(r.send.len(), 3);
    }

    #[test]
    fn restored_entries_are_sent_on_the_first_session() {
        let mut o = Outbox::<FakeToken>::default();
        assert_eq!(o.restore(vec![entry("a"), entry("b")]), 2);
        assert_eq!(o.restore(vec![entry("a")]), 0, "dedup by id");
        o.add(entry("live"), Some(token(StanzaStage::Sent)), None);
        let r = o.take_resend(true);
        assert_eq!(r.send.iter().map(|(id, _)| id.as_str()).collect::<Vec<_>>(), ["a", "b"]);
        o.acked("live");
        let r = o.take_resend(false);
        assert_eq!(r.send.len(), 2);
        o.sent("a", token(StanzaStage::Queued), None);
        o.sent("b", token(StanzaStage::Queued), None);
        assert!(o.take_resend(false).send.is_empty());
    }

    #[test]
    fn gives_up_after_max_attempts() {
        let mut o = Outbox::<FakeToken>::default();
        let mut e = entry("m1");
        e.attempts = MAX_ATTEMPTS;
        o.restore(vec![e]);
        let r = o.take_resend(false);
        assert!(r.send.is_empty());
        assert_eq!(r.give_up, ["m1"]);
        assert!(o.is_empty());
    }

    #[test]
    fn broken_restored_entries_are_given_up() {
        let mut o = Outbox::<FakeToken>::default();
        let mut e = entry("m1");
        e.stanza = "<message".into();
        o.restore(vec![e]);
        assert_eq!(o.take_resend(false).give_up, ["m1"]);
    }

    #[test]
    fn lag_clock_counts_only_written_messages() {
        let mut o = Outbox::<FakeToken>::default();
        let t0 = Instant::now();
        let later = t0 + std::time::Duration::from_secs(5);
        o.add(entry("queued"), Some(token(StanzaStage::Queued)), Some(t0));
        assert_eq!(o.oldest_unacked(), None);
        let t = token(StanzaStage::Sent);
        o.add(entry("sent"), Some(t.clone()), Some(t0));
        assert_eq!(o.oldest_unacked(), Some(t0));
        o.restart_clocks(later);
        assert_eq!(o.oldest_unacked(), Some(later));
        t.0.set(StanzaStage::Acked);
        assert_eq!(o.oldest_unacked(), None);
    }
}
