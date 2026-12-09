//! The public session handle: turns calls into commands for the worker.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use anyhow::{anyhow, Context};
use tokio::sync::{mpsc, oneshot};
use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::chatstates::ChatState;
use tokio_xmpp::parsers::presence::Type as PresenceType;

use crate::iq::{IqError, IqKind};
use crate::outbox::OutboxEntry;
use crate::payload::{check_namespace, parse_payload, PayloadOptions};
use crate::worker::{run, Command, Shared};
use crate::{
    Bookmark, DiscoInfo, DiscoItem, JoinedRoom, LastActivity, MamPage, MamQuery, Occupant, PresenceShow,
    RoomConfig, RoomMember, RosterItem, UploadService, UploadSlot, VCard, XmppConfig, XmppEvent,
};

/// One signed-in XMPP connection. Runs on the crate's own tokio runtime, so
/// callers need no runtime of their own.
pub struct XmppSession {
    tx: mpsc::UnboundedSender<Command>,
    domain: String,
    shared: Arc<Shared>,
    pending: Mutex<Option<(XmppConfig, mpsc::UnboundedReceiver<Command>)>>,
    /// The upload service once found.
    upload: Mutex<Option<UploadService>>,
    /// The group chat service once found.
    muc_service: Mutex<Option<String>>,
}

fn parse_jid(jid: &str) -> anyhow::Result<Jid> {
    Jid::new(jid).with_context(|| format!("invalid JID: {jid}"))
}

fn parse_chat_state(state: &str) -> anyhow::Result<ChatState> {
    Ok(match state {
        "composing" => ChatState::Composing,
        "paused" => ChatState::Paused,
        "active" => ChatState::Active,
        "inactive" => ChatState::Inactive,
        "gone" => ChatState::Gone,
        other => return Err(anyhow!("unknown chat state: {other}")),
    })
}

/// Unique, stable message ids: time plus a process-wide counter. A message
/// keeps its id through every re-send from the outbox.
fn new_message_id() -> String {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or_default();
    format!("sk-{nanos:x}-{:x}", COUNTER.fetch_add(1, Ordering::Relaxed))
}

fn runtime() -> &'static tokio::runtime::Runtime {
    static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("skylar-xmpp")
            .enable_all()
            .build()
            .expect("failed to start the XMPP runtime")
    })
}

impl XmppSession {
    /// Creates the session without connecting; `start` connects.
    pub fn new(config: XmppConfig) -> XmppSession {
        let (tx, rx) = mpsc::unbounded_channel();
        let domain = config.jid.rsplit_once('@').map(|(_, d)| d).unwrap_or(&config.jid);
        let domain = domain.split('/').next().unwrap_or_default().to_owned();
        XmppSession {
            tx,
            domain,
            shared: Arc::new(Shared::default()),
            pending: Mutex::new(Some((config, rx))),
            upload: Mutex::new(None),
            muc_service: Mutex::new(None),
        }
    }

    /// Starts connecting and calls `on_event` for every session event, from
    /// a runtime thread. Call once.
    pub fn start(&self, on_event: impl Fn(XmppEvent) + Send + Sync + 'static) -> anyhow::Result<()> {
        let (config, rx) = self
            .pending
            .lock()
            .map_err(|_| anyhow!("session state poisoned"))?
            .take()
            .ok_or_else(|| anyhow!("start() was already called on this session"))?;
        runtime().spawn(run(config, rx, self.shared.clone(), on_event));
        Ok(())
    }

    /// Tests only: sends a prebuilt message as is (to probe how the server
    /// treats stanzas our API never builds, e.g. a forged sender claim).
    #[cfg(test)]
    pub(crate) fn send_raw_message(&self, message: tokio_xmpp::parsers::message::Message) -> anyhow::Result<String> {
        let id = new_message_id();
        self.send(Command::Outgoing {
            id: id.clone(),
            message,
            outbox: false,
        })?;
        Ok(id)
    }

    fn send(&self, command: Command) -> anyhow::Result<()> {
        self.tx.send(command).map_err(|_| anyhow!("session is closed"))
    }

    /// Sends a plain (unencrypted) chat message and returns its id. Dev and
    /// testing only until the Skylar envelope exists. Progress arrives as
    /// `Acked`, `Delivered` and `Displayed` events carrying this id. The
    /// message stays in the outbox until the server acks it.
    pub fn send_message(&self, to: &str, body: &str) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let id = new_message_id();
        self.send(Command::Send {
            id: id.clone(),
            to,
            body: body.to_owned(),
        })?;
        Ok(id)
    }

    /// Sends a custom payload: `xml` is one element in the app's own
    /// namespace (e.g. `<env xmlns="urn:skylar:e2ee">…</env>`), carried in a
    /// chat message to a bare or full JID, body-less unless `options` give a
    /// fallback body. Returns the message id.
    /// Fails before sending if the XML is malformed, has no namespace, uses
    /// a namespace the core manages (receipts, markers, `jabber:client`, …)
    /// or exceeds [`crate::MAX_PAYLOAD_BYTES`]. The receiver gets a `Payload`
    /// event if it registered the namespace.
    pub fn send_payload(&self, to: &str, xml: &str, options: PayloadOptions) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let payload = parse_payload(xml).map_err(|e| anyhow!(e))?;
        options.check().map_err(|e| anyhow!(e))?;
        let id = new_message_id();
        self.send(Command::Payload {
            id: id.clone(),
            to,
            payload,
            options,
        })?;
        Ok(id)
    }

    /// Delivers message payloads in namespace `ns` as `Payload` events from
    /// now on. Namespaces needed from the very start of a session (offline
    /// messages arrive right after sign-in) belong in
    /// `XmppConfig::payload_namespaces`.
    pub fn register_payload_namespace(&self, ns: &str) -> anyhow::Result<()> {
        check_namespace(ns).map_err(|e| anyhow!(e))?;
        self.send(Command::RegisterPayload(ns.to_owned()))
    }

    pub fn unregister_payload_namespace(&self, ns: &str) -> anyhow::Result<()> {
        self.send(Command::UnregisterPayload(ns.to_owned()))
    }

    /// Sends a call signal and returns its message id. `payload` is opaque
    /// to this crate (the app's JSON today) and arrives unchanged as the
    /// `text` of a `CallSignal` event. Carried as a custom payload in
    /// `urn:skylar:call:0`; not kept in the outbox (a late ring is useless).
    /// Plain text until the Skylar envelope exists, so it must not carry
    /// secrets.
    pub fn send_call_signal(&self, to: &str, payload: &str) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let id = new_message_id();
        self.send(Command::CallSignal {
            id: id.clone(),
            to,
            payload: payload.to_owned(),
        })?;
        Ok(id)
    }

    /// Typing notification (XEP-0085). `state`: composing, paused, active,
    /// inactive or gone.
    pub fn send_chat_state(&self, to: &str, state: &str) -> anyhow::Result<()> {
        let to = parse_jid(to)?;
        let state = parse_chat_state(state)?;
        self.send(Command::ChatState { to, state })
    }

    /// Read marker (XEP-0333): tells `to` that message `id` and everything
    /// before it was displayed.
    pub fn send_displayed(&self, to: &str, id: &str) -> anyhow::Result<()> {
        let to = parse_jid(to)?;
        self.send(Command::Displayed {
            to,
            id: id.to_owned(),
        })
    }

    /// Sends an IQ request and waits for the reply: `Ok(Some(xml))` for a
    /// result with a payload, `Ok(None)` for an empty result, or a typed
    /// [`IqError`] (error reply, timeout, closed session). `to: None`
    /// addresses our own account. `timeout: None` uses the session default
    /// (`XmppConfig::iq_timeout_secs`, 15 s).
    pub async fn send_iq(
        &self,
        to: Option<&str>,
        kind: IqKind,
        payload_xml: &str,
        timeout: Option<Duration>,
    ) -> Result<Option<String>, IqError> {
        let to = to
            .map(|t| Jid::new(t).map_err(|e| IqError::Invalid(format!("invalid JID {t}: {e}"))))
            .transpose()?;
        let payload = payload_xml
            .trim()
            .parse()
            .map_err(|e| IqError::Invalid(format!("payload is not well-formed XML: {e}")))?;
        let (reply, response) = oneshot::channel();
        self.tx
            .send(Command::Iq {
                to,
                kind,
                payload,
                timeout,
                reply,
            })
            .map_err(|_| IqError::Closed)?;
        let element = response.await.map_err(|_| IqError::Closed)??;
        Ok(element.map(|e| String::from(&e)))
    }

    /// XEP-0199 ping to the server. Returns the round trip in milliseconds.
    pub async fn ping(&self) -> Result<u64, IqError> {
        let started = Instant::now();
        let domain = (!self.domain.is_empty()).then_some(self.domain.as_str());
        self.send_iq(domain, IqKind::Get, "<ping xmlns='urn:xmpp:ping'/>", None)
            .await?;
        Ok(started.elapsed().as_millis() as u64)
    }

    /// Call when the OS reports a network change. Offline (waiting to
    /// retry): tries at once, skipping the backoff. Online: checks the link
    /// with a short ping (5 s) and, if it does not answer, drops it and
    /// reconnects at once; XEP-0198 resumes the session, so nothing is
    /// lost.
    pub fn reconnect_now(&self) -> anyhow::Result<()> {
        self.send(Command::ReconnectNow { force: false })
    }

    /// Tests only: drops the link at once, without the probe
    /// [`XmppSession::reconnect_now`] makes first.
    #[cfg(test)]
    pub(crate) fn force_reconnect(&self) -> anyhow::Result<()> {
        self.send(Command::ReconnectNow { force: true })
    }

    /// Unacked outgoing messages, to persist and hand back to
    /// [`XmppSession::restore_outbox`] after a restart. Changes are
    /// announced with `OutboxChanged` events.
    pub fn outbox(&self) -> Vec<OutboxEntry> {
        self.shared
            .outbox
            .lock()
            .map(|o| o.clone())
            .unwrap_or_default()
    }

    /// Hands back unacked messages from a previous run. Call before `start`
    /// (they are sent after the first sign-in) or later (sent at once when
    /// online). Entries already in the outbox (same id) are skipped.
    pub fn restore_outbox(&self, entries: Vec<OutboxEntry>) -> anyhow::Result<()> {
        if entries.is_empty() {
            return Ok(());
        }
        self.send(Command::RestoreOutbox(entries))
    }

    // --- IQ plumbing ---------------------------------------------------------

    /// An IQ request with a built payload.
    async fn request(&self, to: Option<Jid>, kind: IqKind, payload: Element) -> Result<Option<Element>, IqError> {
        let (reply, response) = oneshot::channel();
        self.tx
            .send(Command::Iq {
                to,
                kind,
                payload,
                timeout: None,
                reply,
            })
            .map_err(|_| IqError::Closed)?;
        response.await.map_err(|_| IqError::Closed)?
    }

    fn iq_jid(jid: &str) -> Result<Jid, IqError> {
        Jid::new(jid).map_err(|e| IqError::Invalid(format!("invalid JID {jid}: {e}")))
    }

    fn iq_bare(jid: &str) -> Result<BareJid, IqError> {
        BareJid::new(jid).map_err(|e| IqError::Invalid(format!("invalid bare JID {jid}: {e}")))
    }

    fn server(&self) -> Option<Jid> {
        Jid::new(&self.domain).ok()
    }

    // --- Roster and subscriptions (RFC 6121) ---------------------------------

    /// The roster as last fetched and updated by pushes (fetched after every
    /// fresh sign-in; `RosterLoaded` says when).
    pub fn roster(&self) -> Vec<RosterItem> {
        self.shared
            .roster
            .lock()
            .map(|r| r.items.values().cloned().collect())
            .unwrap_or_default()
    }

    /// Adds `jid` to the roster or updates its name and groups. The change
    /// arrives as a `RosterItem` event (roster push) on every device.
    /// Seeing each other's presence also needs `subscribe`.
    pub async fn set_roster_item(&self, jid: &str, name: Option<&str>, groups: &[String]) -> Result<(), IqError> {
        let jid = Self::iq_bare(jid)?;
        self.request(None, IqKind::Set, crate::roster::set_request(&jid, name, groups))
            .await
            .map(|_| ())
    }

    /// Removes `jid` from the roster, cancelling both subscriptions.
    pub async fn remove_roster_item(&self, jid: &str) -> Result<(), IqError> {
        let jid = Self::iq_bare(jid)?;
        self.request(None, IqKind::Set, crate::roster::remove_request(&jid))
            .await
            .map(|_| ())
    }

    fn subscription(&self, jid: &str, kind: PresenceType) -> anyhow::Result<()> {
        let to = BareJid::new(jid).with_context(|| format!("invalid bare JID: {jid}"))?;
        self.send(Command::Subscription { to, kind })
    }

    /// Asks to see `jid`'s presence (adds them to the roster with a pending
    /// request). Their answer arrives as `Subscribed` or `Unsubscribed`.
    pub fn subscribe(&self, jid: &str) -> anyhow::Result<()> {
        self.subscription(jid, PresenceType::Subscribe)
    }

    /// Stops seeing `jid`'s presence.
    pub fn unsubscribe(&self, jid: &str) -> anyhow::Result<()> {
        self.subscription(jid, PresenceType::Unsubscribe)
    }

    /// Lets `jid` see our presence: the answer to a `SubscriptionRequest`,
    /// or a pre-approval before they ask.
    pub fn approve_subscription(&self, jid: &str) -> anyhow::Result<()> {
        self.subscription(jid, PresenceType::Subscribed)
    }

    /// Refuses a `SubscriptionRequest`, or stops `jid` seeing our presence.
    pub fn deny_subscription(&self, jid: &str) -> anyhow::Result<()> {
        self.subscription(jid, PresenceType::Unsubscribed)
    }

    // --- Presence -------------------------------------------------------------

    /// Our presence for every contact: `show`, an optional status message
    /// and the priority (-128..127; negative: never gets messages sent to
    /// our bare JID). Kept for later sessions.
    pub fn set_presence(&self, show: PresenceShow, status: Option<&str>, priority: i32) -> anyhow::Result<()> {
        if status.is_some_and(|s| s.len() > 1024) {
            return Err(anyhow!("the status message is too long"));
        }
        self.send(Command::SetPresence {
            show,
            status: status.map(str::to_owned),
            priority: priority.clamp(i8::MIN as i32, i8::MAX as i32) as i8,
        })
    }

    /// XEP-0352: tell the server whether the app is in use. While inactive
    /// the server may hold back presence updates and other unimportant
    /// traffic. Kept for later sessions.
    pub fn set_client_active(&self, active: bool) -> anyhow::Result<()> {
        self.send(Command::ClientState(active))
    }

    /// XEP-0012 last activity: for a contact's bare JID, how long ago they
    /// went offline (the server answers); for a full JID, the device's idle
    /// time (if that client answers).
    pub async fn last_activity(&self, jid: &str) -> Result<LastActivity, IqError> {
        let to = Self::iq_jid(jid)?;
        let reply = self
            .request(Some(to), IqKind::Get, crate::presence::last_request())
            .await?;
        crate::presence::parse_last(reply).map_err(IqError::BadReply)
    }

    // --- Profiles and avatars (XEP-0054, XEP-0153) ----------------------------

    /// The vCard of `jid` (bare), or ours with `None`. A missing vCard is an
    /// empty one.
    pub async fn get_vcard(&self, jid: Option<&str>) -> Result<VCard, IqError> {
        let to = jid.map(Self::iq_bare).transpose()?.map(Jid::from);
        match self.request(to, IqKind::Get, crate::vcard::request()).await {
            Ok(reply) => crate::vcard::parse(reply.as_ref()).map_err(IqError::BadReply),
            Err(IqError::Stanza { condition, .. }) if condition == "item-not-found" => Ok(VCard::default()),
            Err(e) => Err(e),
        }
    }

    /// Updates our name, nickname and photo; other vCard fields are kept.
    /// Contacts learn about a new photo through the avatar hash in our
    /// presence (`AvatarChanged` on their side).
    pub async fn set_vcard(&self, card: VCard) -> Result<(), IqError> {
        let current = match self.request(None, IqKind::Get, crate::vcard::request()).await {
            Ok(reply) => reply,
            Err(IqError::Stanza { condition, .. }) if condition == "item-not-found" => None,
            Err(e) => return Err(e),
        };
        let updated = crate::vcard::updated(current.as_ref(), &card).map_err(IqError::Invalid)?;
        self.request(None, IqKind::Set, updated).await?;
        let hash = card
            .photo
            .as_deref()
            .filter(|p| !p.is_empty())
            .map(crate::vcard::photo_hash)
            .unwrap_or_default();
        let _ = self.send(Command::AvatarHash(hash));
        Ok(())
    }

    // --- Blocking (XEP-0191) ---------------------------------------------------

    pub async fn blocklist(&self) -> Result<Vec<String>, IqError> {
        let reply = self.request(None, IqKind::Get, crate::blocking::blocklist_request()).await?;
        crate::blocking::parse_blocklist(reply).map_err(IqError::BadReply)
    }

    /// Blocks `jids` (bare or full JIDs, or domains). Every device gets a
    /// `Blocked` event.
    pub async fn block(&self, jids: &[String]) -> Result<(), IqError> {
        if jids.is_empty() {
            return Err(IqError::Invalid("nothing to block".into()));
        }
        let jids = jids.iter().map(|j| Self::iq_jid(j)).collect::<Result<Vec<_>, _>>()?;
        // Servers need not tell a blocked contact we went away (ejabberd
        // does not), so say it ourselves while presence can still reach them.
        self.directed_presence(&jids, false);
        self.request(None, IqKind::Set, crate::blocking::change_request(true, jids))
            .await
            .map(|_| ())
    }

    /// Directed presence to the contacts among `jids` (those with a local
    /// part; domains are skipped).
    fn directed_presence(&self, jids: &[Jid], available: bool) {
        for jid in jids.iter().filter(|j| j.node().is_some()) {
            let _ = self.send(Command::DirectedPresence { to: jid.to_bare(), available });
        }
    }

    /// Unblocks `jids`; an empty list unblocks everyone.
    pub async fn unblock(&self, jids: &[String]) -> Result<(), IqError> {
        let jids = jids.iter().map(|j| Self::iq_jid(j)).collect::<Result<Vec<_>, _>>()?;
        self.request(None, IqKind::Set, crate::blocking::change_request(false, jids.clone()))
            .await?;
        // Let unblocked contacts see our presence again without waiting for
        // our next change. An empty list (everyone) re-sends it to all.
        if jids.is_empty() {
            let _ = self.send(Command::RefreshPresence);
        } else {
            self.directed_presence(&jids, true);
        }
        Ok(())
    }

    // --- Archive (XEP-0313, XEP-0059) ------------------------------------------

    /// One page of our message archive. Results come back in the page (not
    /// as live events), oldest first.
    pub async fn mam_query(&self, query: MamQuery) -> Result<MamPage, IqError> {
        self.mam_query_in(None, query).await
    }

    /// One page of an archive: ours (`archive: None`) or a room's.
    async fn mam_query_in(&self, archive: Option<Jid>, query: MamQuery) -> Result<MamPage, IqError> {
        let query_id = new_message_id();
        let el = crate::mam::query_element(&query_id, &query).map_err(IqError::Invalid)?;
        let (reply, response) = oneshot::channel();
        self.tx
            .send(Command::Mam {
                archive,
                query_id,
                query: el,
                reply,
            })
            .map_err(|_| IqError::Closed)?;
        response.await.map_err(|_| IqError::Closed)?
    }

    /// Catch-up after a fresh session: every archived message after
    /// `after_id` (the last `stanza_id` the app stored), page by page, up to
    /// `limit` messages (0: 1,000). Without `after_id`, the newest `limit`
    /// messages. `complete` is false when the limit cut it short; call
    /// again from `last`.
    pub async fn catch_up(&self, after_id: Option<&str>, limit: u32) -> Result<MamPage, IqError> {
        self.catch_up_in(None, after_id, limit).await
    }

    async fn catch_up_in(&self, archive: Option<Jid>, after_id: Option<&str>, limit: u32) -> Result<MamPage, IqError> {
        let limit = if limit == 0 { 1000 } else { limit };
        let Some(after) = after_id else {
            return self
                .mam_query_in(archive, MamQuery {
                    before: Some(String::new()),
                    max: limit.min(crate::mam::MAX_PAGE),
                    ..MamQuery::default()
                })
                .await;
        };
        let mut all = MamPage {
            last: Some(after.to_owned()),
            ..MamPage::default()
        };
        loop {
            let left = limit.saturating_sub(all.messages.len() as u32);
            if left == 0 {
                return Ok(all);
            }
            let page = self
                .mam_query_in(archive.clone(), MamQuery {
                    after: all.last.clone(),
                    max: left.min(crate::mam::MAX_PAGE),
                    ..MamQuery::default()
                })
                .await?;
            all.query_id = page.query_id;
            all.count = page.count;
            all.first = all.first.or(page.first);
            if page.last.is_some() {
                all.last = page.last;
            }
            let got = page.messages.len();
            all.messages.extend(page.messages);
            all.complete = page.complete;
            if page.complete || got == 0 {
                all.complete = true;
                return Ok(all);
            }
        }
    }

    // --- Corrections, retractions, replies, reactions --------------------------

    fn send_built(&self, id: String, message: tokio_xmpp::parsers::message::Message, outbox: bool) -> anyhow::Result<String> {
        self.send(Command::Outgoing {
            id: id.clone(),
            message,
            outbox,
        })?;
        Ok(id)
    }

    /// XEP-0308: replaces the text of our message `replaces` (its id) with
    /// `body`. Returns the correction's own id.
    pub fn send_correction(&self, to: &str, replaces: &str, body: &str) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::edits::correction(id, to, replaces, body.to_owned()), true)
    }

    /// XEP-0424: retracts our message `target` (its id).
    pub fn send_retraction(&self, to: &str, target: &str) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::edits::retraction(id, to, target), true)
    }

    /// XEP-0461: a message replying to `reply_to` (its id), written by
    /// `reply_to_jid` when known.
    pub fn send_reply(&self, to: &str, body: &str, reply_to: &str, reply_to_jid: Option<&str>) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let author = reply_to_jid.map(parse_jid).transpose()?;
        let id = new_message_id();
        self.send_built(
            id.clone(),
            crate::edits::reply(id, to, body.to_owned(), reply_to, author.as_ref()),
            true,
        )
    }

    /// XEP-0444: our complete set of reactions to message `target` (an
    /// empty list removes them).
    pub fn send_reaction(&self, to: &str, target: &str, emojis: &[String]) -> anyhow::Result<String> {
        let to = parse_jid(to)?;
        let emojis = crate::edits::check_reactions(emojis).map_err(|e| anyhow!(e))?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::edits::reaction(id, to, target, &emojis), true)
    }

    // --- Service discovery (XEP-0030) and upload (XEP-0363) ---------------------

    /// What `jid` (our server with `None`) is and supports.
    pub async fn disco_info(&self, jid: Option<&str>, node: Option<&str>) -> Result<DiscoInfo, IqError> {
        let to = match jid {
            Some(j) => Some(Self::iq_jid(j)?),
            None => self.server(),
        };
        let reply = self.request(to, IqKind::Get, crate::disco::info_request(node)).await?;
        crate::disco::parse_info(reply).map_err(IqError::BadReply)
    }

    /// The items (services, rooms, nodes) of `jid` (our server with `None`).
    pub async fn disco_items(&self, jid: Option<&str>, node: Option<&str>) -> Result<Vec<DiscoItem>, IqError> {
        let to = match jid {
            Some(j) => Some(Self::iq_jid(j)?),
            None => self.server(),
        };
        let reply = self.request(to, IqKind::Get, crate::disco::items_request(node)).await?;
        crate::disco::parse_items(reply).map_err(IqError::BadReply)
    }

    /// The server's HTTP upload service, found through disco and then kept
    /// for the session. `None` if the server has none.
    pub async fn upload_service(&self) -> Result<Option<UploadService>, IqError> {
        if let Some(found) = self.upload.lock().ok().and_then(|u| u.clone()) {
            return Ok(Some(found));
        }
        // The server itself may offer it, or one of its items.
        let server = self.disco_info(None, None).await?;
        let mut found = crate::upload::service_from(&self.domain, &server);
        if found.is_none() {
            for item in self.disco_items(None, None).await? {
                if item.node.is_some() {
                    continue;
                }
                match self.disco_info(Some(&item.jid), None).await {
                    Ok(info) => {
                        if let Some(s) = crate::upload::service_from(&item.jid, &info) {
                            found = Some(s);
                            break;
                        }
                    }
                    Err(e) => log::info!("disco#info of {} failed: {e}", item.jid),
                }
            }
        }
        if let (Some(s), Ok(mut cache)) = (&found, self.upload.lock()) {
            *cache = Some(s.clone());
        }
        Ok(found)
    }

    /// Requests an upload slot for a file of `size` bytes. Upload the
    /// (already encrypted) file with an HTTP PUT to `put_url` with the
    /// slot's headers, then share `get_url`.
    pub async fn request_upload_slot(
        &self,
        filename: &str,
        size: u64,
        content_type: Option<&str>,
    ) -> Result<UploadSlot, IqError> {
        let service = self
            .upload_service()
            .await?
            .ok_or_else(|| IqError::Invalid("the server offers no HTTP upload".into()))?;
        crate::upload::check_request(filename, size, &service).map_err(IqError::Invalid)?;
        let to = Self::iq_jid(&service.jid)?;
        let reply = self
            .request(Some(to), IqKind::Get, crate::upload::slot_request(filename, size, content_type))
            .await?;
        crate::upload::parse_slot(reply).map_err(IqError::BadReply)
    }

    // --- Group chats (XEP-0045, XEP-0249) ----------------------------------------

    fn room_jid(room: &str) -> Result<BareJid, IqError> {
        let jid = Self::iq_bare(room)?;
        if jid.node().is_none() {
            return Err(IqError::Invalid(format!("not a room JID: {room}")));
        }
        Ok(jid)
    }

    /// The server's group chat service (e.g. `conference.example.com`),
    /// found through disco and then kept for the session. `None` if the
    /// server has none.
    pub async fn muc_service(&self) -> Result<Option<String>, IqError> {
        if let Some(found) = self.muc_service.lock().ok().and_then(|s| s.clone()) {
            return Ok(Some(found));
        }
        let mut found = None;
        for item in self.disco_items(None, None).await? {
            if item.node.is_some() {
                continue;
            }
            match self.disco_info(Some(&item.jid), None).await {
                Ok(info) => {
                    let is_muc = info.features.iter().any(|f| f == crate::muc::MUC)
                        && info.identities.iter().any(|i| i.category == "conference");
                    if is_muc {
                        found = Some(item.jid.clone());
                        break;
                    }
                }
                Err(e) => log::info!("disco#info of {} failed: {e}", item.jid),
            }
        }
        if let (Some(s), Ok(mut cache)) = (&found, self.muc_service.lock()) {
            *cache = Some(s.clone());
        }
        Ok(found)
    }

    /// Joins `room` as `nick` and waits for the room to confirm (our
    /// self-presence). No history is sent on join: fetch it with
    /// `room_mam_query` / `room_catch_up`. The room is remembered and
    /// joined again automatically after every fresh session (`RoomJoined`
    /// each time) until `leave_room`, a kick or ban, or the room's end.
    /// Joining a room we are already in with the same nick returns at once.
    /// Errors: `IqError::Stanza` with the room's condition (`conflict`:
    /// nick taken, `registration-required`: members only, `forbidden`:
    /// banned...), `Timeout`, `Closed`.
    pub async fn join_room(&self, room: &str, nick: &str, password: Option<&str>) -> Result<JoinedRoom, IqError> {
        let room = Self::room_jid(room)?;
        crate::muc::join_presence(&room, nick, None).map_err(IqError::Invalid)?;
        let (reply, response) = oneshot::channel();
        self.tx
            .send(Command::Join {
                room,
                nick: nick.to_owned(),
                password: password.map(str::to_owned),
                reply: Some(reply),
            })
            .map_err(|_| IqError::Closed)?;
        response.await.map_err(|_| IqError::Closed)?
    }

    /// Leaves `room`; it is no longer rejoined. `RoomLeft` (`left`) follows.
    pub fn leave_room(&self, room: &str) -> anyhow::Result<()> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        self.send(Command::Leave { room })
    }

    /// Changes our nick in `room`: `Occupant` events with status 303, or
    /// `RoomJoinFailed` (`conflict`) when the nick is taken.
    pub fn change_room_nick(&self, room: &str, nick: &str) -> anyhow::Result<()> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        crate::muc::nick_presence(&room, nick).map_err(|e| anyhow!(e))?;
        self.send(Command::ChangeNick {
            room,
            nick: nick.to_owned(),
        })
    }

    /// The rooms we are in or joining.
    pub fn joined_rooms(&self) -> Vec<JoinedRoom> {
        crate::muc::lock(&self.shared).rooms()
    }

    /// Who is in `room` right now (ourselves included), as last reported.
    pub fn room_occupants(&self, room: &str) -> Vec<Occupant> {
        match BareJid::new(room) {
            Ok(room) => crate::muc::lock(&self.shared).occupants(&room),
            Err(_) => Vec::new(),
        }
    }

    /// Creates `room` and joins it as `nick`, then configures it: with
    /// `config` empty, the server's defaults (an instant room), otherwise
    /// those settings (see [`RoomConfig::skylar_group`]). Fails with
    /// `conflict` (and leaves again) if the room already exists.
    pub async fn create_room(&self, room: &str, nick: &str, config: RoomConfig) -> Result<JoinedRoom, IqError> {
        let room_bare = Self::room_jid(room)?.to_string();
        let was_joined = self.joined_rooms().iter().any(|r| r.room == room_bare);
        let joined = self.join_room(room, nick, None).await?;
        if !joined.created {
            // Leave only a room this call entered; never drop out of a room
            // we were already in.
            if !was_joined {
                let _ = self.leave_room(room);
            }
            return Err(IqError::Stanza {
                error_type: "cancel".into(),
                condition: "conflict".into(),
                text: Some("the room already exists".into()),
            });
        }
        let to = Some(Jid::from(Self::room_jid(room)?));
        if crate::muc::config_is_empty(&config) {
            self.request(to, IqKind::Set, crate::muc::instant_room_request()).await?;
        } else {
            let form = self.request(to.clone(), IqKind::Get, crate::muc::owner_query()).await?;
            self.request(to, IqKind::Set, crate::muc::config_submit(form.as_ref(), &config))
                .await?;
        }
        Ok(joined)
    }

    /// The settings of `room` (owners only).
    pub async fn room_config(&self, room: &str) -> Result<RoomConfig, IqError> {
        let to = Some(Jid::from(Self::room_jid(room)?));
        let form = self.request(to, IqKind::Get, crate::muc::owner_query()).await?;
        crate::muc::parse_config(form).map_err(IqError::BadReply)
    }

    /// Changes the settings of `room` that `config` sets (owners only).
    pub async fn set_room_config(&self, room: &str, config: RoomConfig) -> Result<(), IqError> {
        let to = Some(Jid::from(Self::room_jid(room)?));
        let form = self.request(to.clone(), IqKind::Get, crate::muc::owner_query()).await?;
        self.request(to, IqKind::Set, crate::muc::config_submit(form.as_ref(), &config))
            .await
            .map(|_| ())
    }

    /// Destroys `room` (owners only): every occupant gets `RoomLeft`
    /// (`destroyed`), and the room's archive and settings are gone.
    pub async fn destroy_room(&self, room: &str, reason: Option<&str>) -> Result<(), IqError> {
        let to = Some(Jid::from(Self::room_jid(room)?));
        self.request(to, IqKind::Set, crate::muc::destroy_request(reason))
            .await
            .map(|_| ())
    }

    /// Everyone with `affiliation` (`owner`, `admin`, `member`, `outcast`)
    /// in `room` (muc#admin). Who may ask depends on the room: owners and
    /// admins always; members in members-only rooms on most servers.
    pub async fn room_affiliations(&self, room: &str, affiliation: &str) -> Result<Vec<RoomMember>, IqError> {
        crate::muc::check_affiliation(affiliation).map_err(IqError::Invalid)?;
        let to = Some(Jid::from(Self::room_jid(room)?));
        let reply = self
            .request(to, IqKind::Get, crate::muc::affiliation_list_request(affiliation))
            .await?;
        crate::muc::parse_affiliation_list(reply).map_err(IqError::BadReply)
    }

    /// Owners, admins and members of `room` (a group's member list).
    pub async fn room_members(&self, room: &str) -> Result<Vec<RoomMember>, IqError> {
        let mut all = Vec::new();
        for affiliation in ["owner", "admin", "member"] {
            all.extend(self.room_affiliations(room, affiliation).await?);
        }
        Ok(all)
    }

    /// Sets the affiliation of `jid` (bare) in `room`: `member` adds a
    /// member, `none` removes one (kicking them from a members-only room),
    /// `admin`/`owner` promote, `outcast` bans.
    pub async fn set_room_affiliation(
        &self,
        room: &str,
        jid: &str,
        affiliation: &str,
        reason: Option<&str>,
    ) -> Result<(), IqError> {
        crate::muc::check_affiliation(affiliation).map_err(IqError::Invalid)?;
        let to = Some(Jid::from(Self::room_jid(room)?));
        let jid = Self::iq_bare(jid)?;
        self.request(to, IqKind::Set, crate::muc::set_affiliation_request(&jid, affiliation, reason))
            .await
            .map(|_| ())
    }

    /// Sets the role of the occupant `nick` in `room` (`none` kicks them).
    pub async fn set_room_role(&self, room: &str, nick: &str, role: &str, reason: Option<&str>) -> Result<(), IqError> {
        crate::muc::check_role(role).map_err(IqError::Invalid)?;
        let to = Some(Jid::from(Self::room_jid(room)?));
        self.request(to, IqKind::Set, crate::muc::set_role_request(nick, role, reason))
            .await
            .map(|_| ())
    }

    /// Sets the subject of `room` (`RoomSubject` for everyone in it).
    pub fn set_room_subject(&self, room: &str, subject: &str) -> anyhow::Result<String> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::muc::subject_message(id, &room, subject), true)
    }

    /// Invites `jid` (bare) to `room` through the room (XEP-0045 §7.8.2).
    /// In a members-only room only owners and admins (or everyone, if the
    /// room allows invites) may invite; add the member first with
    /// `set_room_affiliation` so they can join.
    pub fn invite_to_room(&self, room: &str, jid: &str, reason: Option<&str>) -> anyhow::Result<String> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        let invitee = BareJid::new(jid).with_context(|| format!("invalid bare JID: {jid}"))?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::muc::mediated_invite(id, &room, &invitee, reason), false)
    }

    /// Invites `to` (bare) to `room` directly (XEP-0249): the invitation
    /// goes to them, not through the room, and is stored if offline.
    pub fn send_direct_invite(&self, to: &str, room: &str, reason: Option<&str>) -> anyhow::Result<String> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        let to = BareJid::new(to).with_context(|| format!("invalid bare JID: {to}"))?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::muc::direct_invite(id, &to, &room, reason), true)
    }

    /// Declines a mediated invitation to `room` from `inviter`.
    pub fn decline_room_invite(&self, room: &str, inviter: &str, reason: Option<&str>) -> anyhow::Result<()> {
        let room = Self::room_jid(room).map_err(|e| anyhow!(e))?;
        let inviter = BareJid::new(inviter).with_context(|| format!("invalid bare JID: {inviter}"))?;
        let id = new_message_id();
        self.send_built(id.clone(), crate::muc::decline(id, &room, &inviter, reason), false)
            .map(|_| ())
    }

    /// One page of `room`'s archive (XEP-0313 on the room's JID), oldest
    /// first, as group message events (`groupchat`, `nick`, `real_jid`
    /// when the room gives it, `outgoing` for ours).
    pub async fn room_mam_query(&self, room: &str, query: MamQuery) -> Result<MamPage, IqError> {
        let room = Self::room_jid(room)?;
        self.mam_query_in(Some(Jid::from(room)), query).await
    }

    /// Catch-up of `room` after a rejoin: like `catch_up`, on the room's
    /// archive.
    pub async fn room_catch_up(&self, room: &str, after_id: Option<&str>, limit: u32) -> Result<MamPage, IqError> {
        let room = Self::room_jid(room)?;
        self.catch_up_in(Some(Jid::from(room)), after_id, limit).await
    }

    // --- Bookmarks (XEP-0402) ----------------------------------------------------

    /// Our room bookmarks (none yet: an empty list).
    pub async fn bookmarks(&self) -> Result<Vec<Bookmark>, IqError> {
        match self.request(None, IqKind::Get, crate::bookmarks::items_request()).await {
            Ok(reply) => crate::bookmarks::parse_items(reply).map_err(IqError::BadReply),
            Err(IqError::Stanza { condition, .. }) if condition == "item-not-found" => Ok(Vec::new()),
            Err(e) => Err(e),
        }
    }

    /// Adds or replaces the bookmark of `bookmark.jid`. Our other devices
    /// get a `Bookmark` event.
    pub async fn set_bookmark(&self, bookmark: Bookmark) -> Result<(), IqError> {
        let room = Self::room_jid(&bookmark.jid)?;
        self.request(None, IqKind::Set, crate::bookmarks::publish_request(&room, &bookmark))
            .await
            .map(|_| ())
    }

    /// Removes the bookmark of `room` (`BookmarkRemoved` on our devices).
    pub async fn remove_bookmark(&self, room: &str) -> Result<(), IqError> {
        let room = Self::room_jid(room)?;
        match self.request(None, IqKind::Set, crate::bookmarks::retract_request(&room)).await {
            Ok(_) => Ok(()),
            Err(IqError::Stanza { condition, .. }) if condition == "item-not-found" => Ok(()),
            Err(e) => Err(e),
        }
    }

    /// Sends unavailable presence, closes the stream and ends the session.
    pub fn close(&self) {
        let _ = self.tx.send(Command::Close);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn config(port: u16) -> XmppConfig {
        XmppConfig {
            jid: "alice@localhost".into(),
            host: "127.0.0.1".into(),
            port,
            allow_plaintext: true,
            connect_timeout_secs: 1,
            ..XmppConfig::default()
        }
    }

    #[test]
    fn message_ids_are_unique() {
        let a = new_message_id();
        let b = new_message_id();
        assert_ne!(a, b);
        assert!(a.starts_with("sk-"));
    }

    #[test]
    fn rejects_bad_input_before_queueing() {
        let session = XmppSession::new(config(5222));
        assert!(session.send_chat_state("bob@localhost", "dancing").is_err());
        assert!(session.send_message("not a jid@@", "hi").is_err());
        assert!(session.send_chat_state("bob@localhost", "composing").is_ok());
        assert!(session.send_payload("bob@localhost", "<x/>", PayloadOptions::default()).is_err());
        assert!(session
            .send_payload("bob@localhost", "<body xmlns='jabber:client'/>", PayloadOptions::default())
            .is_err());
        assert!(session
            .send_payload("bob@localhost/phone", "<x xmlns='urn:test'/>", PayloadOptions::default())
            .is_ok());
        let empty_body = PayloadOptions {
            fallback_body: Some(" ".into()),
            ..PayloadOptions::default()
        };
        assert!(session.send_payload("bob@localhost", "<x xmlns='urn:test'/>", empty_body).is_err());
        assert!(session.register_payload_namespace("urn:xmpp:receipts").is_err());
        assert!(session.register_payload_namespace("urn:skylar:e2ee").is_ok());
    }

    #[test]
    fn rejects_bad_input_for_the_new_features() {
        let session = XmppSession::new(config(5222));
        assert!(session.subscribe("bob@localhost/phone").is_err(), "subscriptions use bare JIDs");
        assert!(session.subscribe("bob@localhost").is_ok());
        assert!(session.set_presence(PresenceShow::Away, Some(&"x".repeat(2000)), 0).is_err());
        assert!(session.set_presence(PresenceShow::Away, Some("lunch"), 500).is_ok());
        assert!(session.send_correction("not a jid@@", "id", "fixed").is_err());
        assert!(session.send_reply("bob@localhost", "yes", "id", Some("@@")).is_err());
        assert!(session.send_reaction("bob@localhost", "id", &["".into()]).is_err());
        assert!(session
            .send_reaction("bob@localhost", "id", &vec!["x".to_string(); 40])
            .is_err());
        assert!(session.send_reaction("bob@localhost", "id", &[]).is_ok());
        runtime().block_on(async {
            assert!(matches!(session.block(&[]).await, Err(IqError::Invalid(_))));
            assert!(matches!(session.block(&["@@".into()]).await, Err(IqError::Invalid(_))));
            assert!(matches!(
                session.set_roster_item("@@", None, &[]).await,
                Err(IqError::Invalid(_))
            ));
            assert!(matches!(session.get_vcard(Some("@@")).await, Err(IqError::Invalid(_))));
        });
    }

    #[test]
    fn rejects_bad_room_input() {
        let session = XmppSession::new(config(5222));
        assert!(session.leave_room("conference.localhost").is_err(), "a service, not a room");
        assert!(session.leave_room("team@conference.localhost").is_ok());
        assert!(session.change_room_nick("team@conference.localhost", "").is_err());
        assert!(session.invite_to_room("team@conference.localhost", "@@", None).is_err());
        assert!(session.send_direct_invite("bob@localhost", "nope", None).is_err());
        assert!(session.set_room_subject("team@conference.localhost", "Plans").is_ok());
        runtime().block_on(async {
            assert!(matches!(session.join_room("@@", "alice", None).await, Err(IqError::Invalid(_))));
            assert!(matches!(
                session.join_room("team@conference.localhost", "", None).await,
                Err(IqError::Invalid(_))
            ));
            assert!(matches!(
                session.room_affiliations("team@conference.localhost", "king").await,
                Err(IqError::Invalid(_))
            ));
            assert!(matches!(
                session.set_room_role("team@conference.localhost", "bob", "member", None).await,
                Err(IqError::Invalid(_))
            ));
        });
        assert!(session.joined_rooms().is_empty());
        assert!(session.room_occupants("team@conference.localhost").is_empty());
    }

    #[test]
    fn domain_is_taken_from_the_account() {
        assert_eq!(XmppSession::new(config(1)).domain, "localhost");
    }

    #[test]
    fn start_twice_fails() {
        let session = XmppSession::new(config(1));
        session.start(|_| {}).unwrap();
        assert!(session.start(|_| {}).is_err());
        session.close();
    }

    #[test]
    fn outbox_is_empty_at_first() {
        let session = XmppSession::new(config(1));
        assert!(session.outbox().is_empty());
        assert!(session.restore_outbox(vec![]).is_ok());
    }

    #[test]
    fn iq_after_close_fails_with_closed() {
        let session = XmppSession::new(config(1));
        session.start(|_| {}).unwrap();
        session.close();
        let result = runtime().block_on(async {
            tokio::time::sleep(Duration::from_millis(200)).await;
            session.send_iq(None, IqKind::Get, "<ping xmlns='urn:xmpp:ping'/>", None).await
        });
        assert_eq!(result, Err(IqError::Closed));
        let bad = runtime().block_on(session.send_iq(None, IqKind::Get, "<<", None));
        assert!(matches!(bad, Err(IqError::Invalid(_))));
    }
}
